-- broken_video.lua
-- Gets the picture back when damaged data ends a video early.
--
-- A server can deliver a block of a video with wrong bytes in it, and it
-- then delivers the same wrong bytes every time. When the block covers the
-- header of an mp4 fragment, ffmpeg reads a nonsense size from it, seeks
-- past the end of the file and reports the end of the video. The sound is a
-- file of its own and plays on, so the picture stands still while
-- everything else works. mpv keeps what it has as "cached up to the end",
-- so every later seek forward is answered from there and stands still too.
--
-- This notices that the playing position went past the last picture data
-- long before the video is over. It drops the cache and seeks behind the
-- damaged piece in one command: dropping alone would end the file, and a
-- seek alone would be answered from the cache. The landing place is the
-- start of the next fragment, so only the damaged piece is lost. When it is
-- still damaged there, the next try goes further.
--
-- The decoder is started anew at the same time. The damaged data makes it
-- give up hardware decoding for the rest of the file, and it can only be
-- started anew while it gets no packets, or it fails on the first one that
-- is not a keyframe. vid=no and back would work as well, but closes the
-- window in between.
--
-- When the length of the video track is not known, as with YouTube, a video
-- that really is shorter than its sound looks the same. All tries then fail,
-- playback goes back to where it was and that place is left alone.
--
-- Each case is written to broken-video.log in mpv's state directory.
--
-- Measured against the server that sends a YouTube video with damaged blocks,
-- two of them in 80 s, two runs: noticed 0.7 to 0.9 s after the picture
-- ended, playing on 0.8 s later for the first and 1.4 and 3.1 s later for the
-- second. 5.9 and 10.0 s of picture were lost and hardware decoding was back
-- both times.

local POLL = 0.25           -- seconds between two looks
local BEHIND = 0.4          -- position this far past the last picture data
local LOOKS = 2             -- looks in a row that have to see it
local NO_DATA = 3           -- seconds without any picture data after a seek
local MIN_LEFT = 5          -- leave it alone this close to the video's end
local JUMPED = 3            -- a seek this far past the last data went there on purpose
local STEPS = { 6.5, 12, 18, 26, 36, 50 } -- seconds past the damage to try
local SETTLE = 1.5          -- seconds after a try before it counts as failed
local RESTART_WAIT = 30     -- seconds to wait for playback after a try
local MAX_GIVEN_UP = 2      -- per file, then it is left alone

local timer, case
local last_pos, behind, restarted_at = nil, 0, nil
local given_up, hopeless = 0, nil
local good_decoder -- hwdec-current when the file started

-- The timestamp of the last picture data there is, and whether mpv told.
local function video_end()
    local state = mp.get_property_native("demuxer-cache-state")
    if not state then return nil, false end
    for _, stream in ipairs(state["ts-per-stream"] or {}) do
        if stream.type == "video" then return stream["cache-end"], true end
    end
    return nil, true
end

-- The video track, when it could be one that ended too early.
local function watched_track()
    if mp.get_property_native("pause") or mp.get_property_native("paused-for-cache")
        or mp.get_property_native("seeking") or mp.get_property_native("eof-reached") then
        return nil
    end
    -- several views in one picture have their own demuxers
    if (mp.get_property("lavfi-complex") or "") ~= "" then return nil end
    local track = mp.get_property_native("current-tracks/video")
    if not track or track.image or track.albumart or track.external then return nil end
    if not mp.get_property_native("current-tracks/audio") then return nil end
    return track
end

local function track_end(track)
    return track["demux-duration"] or mp.get_property_number("duration")
end

-- The servers the file comes from, without the rest of their addresses.
local function hosts()
    local seen, list = {}, {}
    for host in (mp.get_property("stream-open-filename") or ""):gmatch("https?://([^/:]+)") do
        if not seen[host] then
            seen[host] = true
            list[#list + 1] = host
        end
    end
    return #list > 0 and table.concat(list, ",") or "-"
end

local function log(line)
    mp.msg.info(line)
    local path = mp.command_native({ "expand-path", "~~state/broken-video.log" })
    if not path:match("^/") then return end -- no state directory with --no-config
    local f, err = io.open(path, "a")
    if not f then
        mp.msg.warn("log not written: " .. tostring(err))
        return
    end
    f:write(os.date("%Y-%m-%d %H:%M:%S "), line, "\n")
    f:close()
end

local function report(result)
    log(("%s | picture ended %.2f, noticed %.2f | tries %s | hwdec %s -> %s | %s | %s | %s"):format(
        result, case.ended, case.noticed, table.concat(case.tries, ", "),
        case.hwdec, mp.get_property("hwdec-current", "-"), hosts(),
        mp.get_property("path", "-"):sub(1, 200), mp.get_property("media-title", "-")))
end

local function close_case()
    case = nil
    last_pos, behind = nil, 0
end

local function give_up()
    report("gave up")
    given_up, hopeless = given_up + 1, { ended = case.ended, at = case.noticed }
    mp.osd_message("The video data ends here, could not get past it", 5)
    local back = case.noticed
    close_case()
    mp.commandv("seek", back, "absolute+exact")
end

-- Everything in one command, see above. Setting hwdec away and back is what
-- starts the decoder anew.
local function seek_fresh(target, mode)
    case.asked, case.restarted, case.own_seek = mp.get_time(), nil, true
    local hwdec = mp.get_property("hwdec", "no")
    local decoder = hwdec == "no" and ""
        or ('no-osd set hwdec no; no-osd set hwdec "%s"; '):format(hwdec)
    mp.command(("%sno-osd drop-buffers; no-osd seek %.3f absolute+%s"):format(
        decoder, target, mode))
end

local function try()
    local n = #case.tries + 1
    local target, mode
    if case.jumped and n == 1 then
        -- the picture is only missing because of the cache, so go where the
        -- seek wanted to go
        target, mode = case.from, "exact"
    else
        local step = STEPS[case.jumped and n - 1 or n]
        if not step or case.from + step > case.stop - 1 then return give_up() end
        target, mode = case.from + step, "keyframes"
    end
    case.tries[n] = ("%.2f"):format(target)
    seek_fresh(target, mode)
end

local function open_case(pos, ended, stop, jumped)
    case = {
        ended = ended, noticed = pos, stop = stop, jumped = jumped,
        from = jumped and pos or ended, tries = {},
        hwdec = mp.get_property("hwdec-current", "-"),
    }
    mp.msg.info(("picture data ended at %.2f, position %.2f"):format(ended, pos))
    try()
end

local function look_at_case()
    local now = mp.get_time()
    if not case.restarted then
        if now - case.asked > RESTART_WAIT then
            report("no playback after the seek")
            close_case()
        end
        return
    end
    if not watched_track() then
        case.restarted = now
        return
    end
    local pos = mp.get_property_number("time-pos")
    if not pos or now - case.restarted < 0.4 then return end
    local ended = video_end()
    if ended and ended > pos + 0.1 then
        if good_decoder and good_decoder ~= "no" and not case.again
            and mp.get_property("hwdec", "no") ~= "no"
            and mp.get_property("hwdec-current") ~= good_decoder then
            -- the way here went through damaged data, so start the decoder
            -- once more at the good keyframe
            case.again = true
            return seek_fresh(case.continued + 0.05, "keyframes")
        end
        local lost = case.continued - case.ended
        if case.jumped then
            report(("restarted at %.2f"):format(case.continued))
            mp.osd_message("Damaged video data, picture restarted", 3)
        else
            report(("skipped %.1f s"):format(lost))
            mp.osd_message(("Damaged video data, skipped %.0f s"):format(math.max(lost, 1)), 3)
        end
        close_case()
    elseif now - case.restarted > SETTLE then
        try()
    end
end

local function look()
    if case then return look_at_case() end
    local track = watched_track()
    local pos = track and mp.get_property_number("time-pos")
    local before = last_pos
    last_pos = pos
    -- only while the position moves, so sound is really playing
    if not pos or not before or pos <= before then
        behind = 0
        return
    end
    local ended, known = video_end()
    if known and not ended and restarted_at and pos > restarted_at + NO_DATA then
        ended = restarted_at
    end
    local stop = track_end(track)
    if not ended or not stop or pos <= ended + BEHIND or stop - ended < MIN_LEFT
        or stop - pos < MIN_LEFT or given_up >= MAX_GIVEN_UP then
        behind = 0
        return
    end
    -- a seek went here, over the damage
    local jumped = restarted_at ~= nil and restarted_at > ended + JUMPED
    if hopeless and math.abs(ended - hopeless.ended) < 1
        and (not jumped or math.abs(restarted_at - hopeless.at) < 1) then
        return
    end
    behind = behind + 1
    if behind >= LOOKS then open_case(pos, ended, stop, jumped) end
end

mp.register_event("seek", function()
    behind, last_pos = 0, nil
    if not case then return end
    if case.own_seek then
        case.own_seek = false
    else
        report("another seek came in between")
        close_case()
    end
end)

mp.register_event("playback-restart", function()
    local pos = mp.get_property_number("time-pos")
    restarted_at = pos
    good_decoder = good_decoder or mp.get_property("hwdec-current")
    if not case or case.restarted then return end
    if pos and pos < case.from - 0.5 then
        -- nothing usable at the target, ffmpeg went back to before the damage
        return try()
    end
    case.restarted, case.continued = mp.get_time(), pos or case.from
end)

local function stop()
    if timer then timer:kill() end
    case, restarted_at = nil, nil
    given_up, hopeless = 0, nil
    good_decoder = nil
    last_pos, behind = nil, 0
end

mp.register_event("file-loaded", function()
    stop()
    if not mp.get_property_native("demuxer-via-network") then return end
    if timer then timer:resume() else timer = mp.add_periodic_timer(POLL, look) end
end)

mp.register_event("end-file", stop)
