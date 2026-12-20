-- Even loudness
--
-- Videos are recorded at very different loudness. Measured over the first
-- five minutes of 47 YouTube videos: -31 to -5 LUFS, and the middle 80 % of
-- them still 16 dB apart, which on mpv's volume scale is 50 against 93. A
-- volume remembered per video leaves that work to the volume keys, and a
-- video not seen before starts at whatever level the one before it needed.
--
-- So there are two levels, kept apart:
--
--   * `volume` is ONE level for everything: how loud things should be right
--     now. It is kept between sessions and is all the volume keys and the
--     wheel change.
--   * `volume-gain` is set per video so that every recording plays at the
--     same loudness, `target` LUFS. It is one fixed gain per video, not a
--     compressor, so nothing about the sound changes but its level.
--
-- WHERE THE LOUDNESS COMES FROM, first answer wins:
--
--   1. Kept. Every result is stored per video, so a video opened again is
--      right from its first sound.
--   2. Measured ahead. For a recording with a sound stream of its own
--      (YouTube) or a local file, ffmpeg reads `seconds` of sound from the
--      starting position and measures it (EBU R128). yt-dlp has already run
--      for the video and mpv's ytdl hook leaves its answer in
--      user-data/mpv/ytdl/json-subprocess-result, so the stream's address
--      costs nothing more. Five minutes of a YouTube stream take 0.2 to 3 s,
--      often longer than the 0.2 to 1 s mpv needs to its first sound, and a
--      song 10 dB over the target was heard that loud until then. So the
--      loudness of what ffmpeg has read so far counts until it is done: up
--      to the first sound whatever is there (12 to 42 s of the recording in
--      16 starts), then once more at `quick` seconds. Only the full measure
--      is kept.
--   3. Measured while it plays. A live stream has nothing ahead to read, so
--      a meter in the audio filter chain (ffmpeg's ebur128) measures what is
--      played, and the gain follows once 10 s of sound are in, after that
--      only when the measure moves by 1 dB or more. A stream keeps its
--      channel's result for next time. The same meter covers whatever 1 and
--      2 have no answer for, and every added sound track (the views of POV
--      mode), each on its own.
--
-- THE QUEUE: while a video plays, the next YouTube entry of the playlist is
-- measured too, so it starts as a kept one. That takes a yt-dlp run of its
-- own, with the options mpv's hook uses (the login included, YouTube refuses
-- the sound stream without it) but never --mark-watched: a queued video that
-- is never reached must not land in the watch history.
--
-- The meter sits before mpv applies `volume` and `volume-gain`, so neither
-- changes what it reads (measured), and it leaves the sound as it is, 44.1
-- kHz stays 44.1 kHz. Until a video has an answer it plays with no
-- correction, which is right for a recording as loud as the target, and a
-- correction that arrives while sound plays glides there instead of jumping.
--
-- `volume` and `af` are both out of watch-later-options in mpv.conf: mpv
-- would otherwise store a volume per file, and the meter with every file.
-- Old watch_later files still carry a `volume=` line, which mpv applies
-- before on_load, so the level is set back there.
--
-- What was decided for each video goes to $XDG_STATE_HOME/mpv/loudness.log.

local mp      = require "mp"
local msg     = require "mp.msg"
local utils   = require "mp.utils"
local options = require "mp.options"

package.path = mp.command_native({ "expand-path", "~~/script-modules/?.lua" })
               .. ";" .. package.path
local spawn = require "spawn"

local o = {
    target  = -18,   -- LUFS every recording is brought to
    boost   = 12,    -- dB a quiet recording is raised at most
    cut     = 24,    -- dB a loud one is lowered at most
    seconds = 300,   -- sound measured ahead
    quick   = 30,    -- sound read for the one correction before the full answer
    queue   = true,  -- measure the next queued video while this one plays
}
options.read_options(o, "loudness")

local STATE = (os.getenv("XDG_STATE_HOME")
               or ((os.getenv("HOME") or ".") .. "/.local/state")) .. "/mpv"
local DIR         = STATE .. "/loudness"
local VOLUME_FILE = DIR .. "/volume"
local LOG_FILE    = STATE .. "/loudness.log"
-- Where the per video volume store keeps the level last listened at, read
-- while the one level has not been stored yet.
local OLD_VOLUME  = STATE .. "/volume-per-file/last-volume"
local TMP = string.format("%s/mpv-loudness-%d",
                          os.getenv("XDG_RUNTIME_DIR") or "/tmp", utils.getpid())

local LABEL = "loudmeter"
local METER = "@" .. LABEL .. ":lavfi=[ebur128=metadata=1:framelog=quiet]"

local RATE       = 0.2   -- s between meter reads, so a read is one 400 ms block half overlapped
local NEED       = 50    -- blocks of sound before the meter decides, 10 s
local NEED_KEPT  = 150   -- 30 s when a kept result already set the gain
local KEEP_LIVE  = 300   -- 60 s of sound before a measure while playing is kept
local AHEAD_WAIT = 20    -- s before a measurement ahead is given up
local ROUGH      = 3     -- s of sound read before the running answer counts at all
local LOOK_DELAY = 3     -- s of playing, or after a queue change, before the next entry is measured
local LOOK_WAIT  = 60    -- s before that is given up
local HOLD       = 1     -- s a local file's start waits at most for its measurement
local HOLD_FIRST = 0.5   -- s a stream's start waits at most for the running answer

------------------------------------------------------------------ files

local made_dir = false

local function write_file(path, text)
    local tmp = path .. ".tmp"
    -- Renamed over the old one so a reader never sees half a number.
    local f = io.open(tmp, "w")
    if not f and not made_dir then
        os.execute(string.format("mkdir -p %q", DIR))
        made_dir = true
        f = io.open(tmp, "w")
    end
    if not f then
        msg.warn("cannot write " .. tmp)
        return
    end
    f:write(text)
    f:close()
    os.rename(tmp, path)
end

local function read_line(path)
    local f = io.open(path, "r")
    if not f then return nil end
    local line = f:read("*l")
    f:close()
    return line
end

local function log(fmt, ...)
    local line = string.format(fmt, ...)
    msg.info(line)
    local f = io.open(LOG_FILE, "a")
    if f then
        f:write(os.date("%Y-%m-%d %H:%M:%S  "), line, "\n")
        f:close()
    end
end

do
    local info = utils.file_info(LOG_FILE)
    if info and info.size > 1024 * 1024 then os.rename(LOG_FILE, LOG_FILE .. ".old") end
end

------------------------------------------------------------------ identity

-- djb2 without bit ops, exact in Lua's doubles. A stored name always ends in
-- `_` and 8 hex digits and every `-` becomes `_`, so `volume` cannot be one.
local function key_file(k)
    local h = 5381
    for i = 1, #k do h = (h * 33 + k:byte(i)) % 4294967296 end
    local name = k:gsub("[^A-Za-z0-9]+", "_")
    if #name > 80 then name = name:sub(-80) end
    return string.format("%s/%s_%08x", DIR, name, h)
end

-- What counts as "the same video".
--   * YouTube -> the video id alone, so a video opened directly and out of a
--     `&list=` playlist or a mix is one video.
--   * Twitch -> the channel. The wrapper resolves a channel to a fresh HLS
--     playlist on every launch, which names the channel nowhere, so the
--     wrapper hands the name over: by a script message to a player that is
--     already running, by a script option to one it starts. An mpv started
--     by hand is still recognised by its `twitch.tv/<name>` title.
--   * everything else -> the path or URL as it is.
local twitch_login = nil
local twitch_next  = nil

mp.register_script_message("twitch-channel", function(login)
    twitch_next = (login ~= "" and login) or nil
end)

local function youtube_id(url)
    if url:match("youtube%.com/watch") then
        return url:match("[?&]v=([%w_%-]+)")
    elseif url:match("youtube%.com/live/") then
        return url:match("youtube%.com/live/([%w_%-]+)")
    elseif url:match("youtube%.com/embed/") then
        return url:match("youtube%.com/embed/([%w_%-]+)")
    end
    return url:match("^https?://youtu%.be/([%w_%-]+)")
end

local function identity()
    local path = mp.get_property("path") or ""
    if path == "" then return nil end

    local id = youtube_id(path)
    if id then return "yt:" .. id end

    local chan = twitch_login or mp.get_opt("twitch_channel")
    if not chan or chan == "" then
        chan = (mp.get_property("force-media-title") or "")
               :match("^twitch%.tv/([^%s/]+)")
    end
    -- A script option outlives the file it came with, so it only counts while
    -- the path really is a resolved stream.
    if chan and chan ~= "" and (path:match("%.m3u8") or path:match("ttvnw%.net")) then
        return "twitch:" .. chan:lower()
    end

    return path
end

-- A view of POV mode in the player on the other screen is an edl:// string
-- that is new every time, nothing to keep.
local function keepable(k)
    return k and not k:match("^edl://") and not k:match("^memory://")
end

local function load_kept(k)
    local line = keepable(k) and read_line(key_file(k))
    if not line then return nil end
    local lufs, how = line:match("^(%S+)%s*(%S*)")
    lufs = tonumber(lufs)
    if not lufs then return nil end
    return lufs, (how ~= "" and how or "ahead")
end

local function keep(k, lufs, how)
    if keepable(k) then write_file(key_file(k), string.format("%.2f %s\n", lufs, how)) end
end

------------------------------------------------------------------ volume

-- An explicit --volume wins and is left alone: the player POV mode starts on
-- the other screen gets its level that way and has it passed on while it
-- plays. `set-from-commandline` is what tells it apart from mpv.conf.
local own_volume = not mp.get_property_bool("option-info/volume/set-from-commandline")
local volume     = nil   -- the one level, as last set while a file played
local loaded     = false -- between file-loaded and end-file
local vol_timer  = nil

local function usable(v)
    if type(v) ~= "number" then return nil end
    local max = mp.get_property_number("volume-max") or 100
    if v > max then v = max end
    if v < 0 then v = 0 end
    return v
end

local function write_volume()
    if vol_timer then vol_timer:kill(); vol_timer = nil end
    if volume then write_file(VOLUME_FILE, string.format("%.6f\n", volume)) end
end

if own_volume then
    local v = usable(tonumber(read_line(VOLUME_FILE) or "")
                     or tonumber(read_line(OLD_VOLUME) or ""))
    if v then mp.set_property_number("volume", v) end
end
volume = mp.get_property_number("volume")

-- Only while a file plays: before that it is a watch_later file speaking.
-- One event arrives per wheel tick, so writes are coalesced.
mp.observe_property("volume", "number", function(_, v)
    if not own_volume or not loaded or type(v) ~= "number" then return end
    if volume and math.abs(v - volume) < 0.001 then return end
    volume = v
    if vol_timer then vol_timer:kill() end
    vol_timer = mp.add_timeout(1, write_volume)
end)

------------------------------------------------------------------ gain

local glide = nil

local function gain_for(lufs)
    local hi = math.min(o.boost, mp.get_property_number("volume-gain-max") or 12)
    local lo = math.max(-o.cut, mp.get_property_number("volume-gain-min") or -96)
    return math.max(lo, math.min(hi, o.target - lufs))
end

-- Straight to `g`, or along a line in dB over `secs` while sound plays.
local function set_gain(g, secs)
    if glide then glide:kill(); glide = nil end
    local from = mp.get_property_number("volume-gain") or 0
    if not secs or secs <= 0 or math.abs(g - from) < 0.05 then
        mp.set_property_number("volume-gain", g)
        return
    end
    local steps, i = math.max(1, math.floor(secs / 0.05 + 0.5)), 0
    local t
    t = mp.add_periodic_timer(0.05, function()
        i = i + 1
        mp.set_property_number("volume-gain", from + (g - from) * i / steps)
        if i >= steps then
            t:kill()
            if glide == t then glide = nil end
        end
    end)
    glide = t
end

------------------------------------------------------------------ per file

-- One state per sound: the file's own, and each added track by its id.
--   fixed     the gain came from 1 or 2 above, the meter leaves it alone
--   gain      the gain for this sound, nil while unknown
--   read      seconds of it measured when the gain was last set before the
--             first sound
--   held      how long the start waited for that, in seconds
--   kept      the gain came from a stored measure while playing
--   hist/n    meter blocks by 0.1 dB, and how many
local function new_state() return { hist = {}, n = 0 } end

local gen      = 0      -- counts files, so an answer for an earlier one is dropped
local key      = nil
local own      = new_state()
local tracks   = {}
local heard    = nil    -- state of the sound being played
local audible  = false
local job      = nil
local job_tmp  = nil
local job_wait = nil
local job_poll = nil    -- looks for the early answer while ffmpeg reads
local tried    = false  -- measuring ahead was started or ruled out for this file
local held     = nil    -- the on_preloaded hook, while the start waits for it
local job_file = false  -- the running measurement reads a local file

local function release()
    if held then
        local h = held
        held = nil
        own.held = own.held and mp.get_time() - own.held
        h:cont()
    end
end

local function stop_job()
    release()
    if job_wait then job_wait:kill(); job_wait = nil end
    if job_poll then job_poll:kill(); job_poll = nil end
    if job then spawn.kill(job); job = nil end
    if job_tmp then os.remove(job_tmp); job_tmp = nil end
end

-- POV mode's second player plays an edl:// string kilobytes long.
local function short(k)
    k = k or "?"
    return #k > 100 and (k:sub(1, 97) .. "...") or k
end

local function describe(lufs, g)
    return string.format("%.1f LUFS -> gain %+.1f dB, volume %.0f",
                         lufs, g, mp.get_property_number("volume") or -1)
end

-- Which sound plays now, and its state.
local function state_now()
    local id = mp.get_property_number("current-tracks/audio/id")
    if not id then return nil end
    if not mp.get_property_bool("current-tracks/audio/external") then return own end
    local s = tracks[id]
    if not s then
        s = new_state()
        tracks[id] = s
    end
    return s
end

-- A sound with no gain yet starts at the file's own, a view of the same
-- session being the best guess, and keeps the current one otherwise.
local function follow_track()
    local s = state_now()
    if not s or s == heard then return end
    heard = s
    local g = s.gain or own.gain
    if g then set_gain(g, 0) end
end

local function apply(s, lufs, secs)
    s.gain = gain_for(lufs)
    if s == heard or (heard == nil and s == own) then
        set_gain(s.gain, audible and (secs or 1) or 0)
    end
end

local function decide(s, lufs, how, secs)
    apply(s, lufs, secs)
    log("%s  %s%s  %s", short(key), how, audible and ", sound already on" or "",
        describe(lufs, s.gain))
end

------------------------------------------------------------------ measuring ahead

-- The address of the video's own sound stream when yt-dlp gave one, else nil.
local function stream_of_sound()
    local res = mp.get_property_native("user-data/mpv/ytdl/json-subprocess-result")
    if type(res) ~= "table" or res.status ~= 0 or type(res.stdout) ~= "string" then
        return nil
    end
    local j = utils.parse_json(res.stdout)
    if type(j) ~= "table" or (j._type and j._type ~= "video") then return nil end
    if j.is_live or j.live_status == "is_live" or j.live_status == "is_upcoming" then
        return nil
    end
    local function plain(f)
        return type(f) == "table" and type(f.url) == "string"
               and (f.protocol == "https" or f.protocol == "http")
               and f.vcodec == "none" and f.acodec and f.acodec ~= "none"
    end
    for _, f in ipairs(j.requested_formats or {}) do
        if plain(f) then return f.url end
    end
    if plain(j) then return j.url end
    return nil
end

-- A local file is read ahead too, unless it is so big that five minutes of
-- it are mostly picture.
local function local_file()
    local path = mp.get_property("path") or ""
    if path == "" or path:match("^%a[%w+.-]*://") then return nil end
    if not path:match("^/") then
        path = utils.join_path(mp.get_property("working-directory") or "", path)
    end
    local info = utils.file_info(path)
    if not info or not info.is_file or info.size > 2 * 1024 ^ 3 then return nil end
    return path
end

local function start_position()
    local s = mp.get_property("start") or ""
    return tonumber(s:match("^%+?(%d+%.?%d*)$") or "") or 0
end

-- ffmpeg on `src` from `pos`, what it prints going to `tmp`.
-- done(lufs, status) gets nil when there is no usable answer.
local function run_meter(src, pos, tmp, done)
    local args = {
        "ffmpeg", "-nostdin", "-hide_banner", "-nostats", "-loglevel", "info",
        "-ss", string.format("%.3f", pos), "-t", tostring(o.seconds), "-i", src,
        "-vn", "-sn", "-dn", "-af", "ebur128=framelog=info", "-f", "null", "-",
    }
    local started = spawn.start(args, { stderr = tmp, done = function(status)
        local f = io.open(tmp, "r")
        local text = f and f:read("*a") or ""
        if f then f:close() end
        os.remove(tmp)
        local lufs = tonumber(text:match("Integrated loudness:%s*I:%s*(%-?[%d%.]+) LUFS") or "")
        -- -70 is the gate itself: nothing but silence, or nothing read at all
        if status ~= 0 or (lufs and lufs <= -69.9) then lufs = nil end
        done(lufs, status)
    end })
    -- the file is there even when ffmpeg is not
    if not started then os.remove(tmp) end
    return started
end

-- The running answer: seconds read so far and their loudness. ffmpeg prints a
-- line of about 160 bytes for every 0.1 s of sound.
local function so_far(tmp)
    local f = io.open(tmp, "r")
    if not f then return nil end
    local size = f:seek("end") or 0
    f:seek("set", math.max(0, size - 1000))
    local text = f:read("*a") or ""
    f:close()
    local t, lufs
    for a, b in text:gmatch(" t:%s*([%d%.]+)[^\n]- I:%s*(%-?[%d%.]+) LUFS") do t, lufs = a, b end
    return tonumber(t or ""), tonumber(lufs or "")
end

local look_soon   -- defined with the queue below

local function measure_ahead()
    if tried then return end
    local file = nil
    local src = stream_of_sound()
    if not src then
        file = local_file()
        src = file
    end
    if not src then return end
    tried = true
    job_file = file ~= nil
    local my_gen, pos = gen, start_position()
    local tmp = string.format("%s-%d.txt", TMP, my_gen)
    local t0 = mp.get_time()
    job_tmp = tmp
    job = run_meter(src, pos, tmp, function(lufs, status)
        job = nil
        if job_wait then job_wait:kill(); job_wait = nil end
        if job_poll then job_poll:kill(); job_poll = nil end
        if job_tmp == tmp then job_tmp = nil end
        if my_gen ~= gen then return end
        -- the gain is set before this returns, so a held start begins with it
        mp.add_timeout(0, release)
        look_soon()
        if not lufs then
            log("%s  no answer ahead (exit %d), measuring while it plays", short(key), status)
            return
        end
        own.fixed = true
        own.kept = false
        keep(key, lufs, "ahead")
        decide(own, lufs, string.format("ahead from %.0f s, took %.1f s", pos, mp.get_time() - t0))
    end)
    if not job then
        job_tmp = nil
        log("%s  ffmpeg did not start, measuring while it plays", short(key))
        return
    end
    job_wait = mp.add_timeout(AHEAD_WAIT, function()
        job_wait = nil
        stop_job()
        look_soon()
        log("%s  no answer ahead in %d s, measuring while it plays", short(key), AHEAD_WAIT)
    end)
    -- a local file is read in 0.1 s and its start waits for the full answer
    if file then return end
    job_poll = mp.add_periodic_timer(0.05, function()
        local t, lufs = so_far(tmp)
        if not t or not lufs or t < ROUGH or lufs <= -69.9 then return end
        if t < o.quick then
            -- nobody hears it move yet, or the sound was faster than the answer
            if not audible or not own.gain then
                own.read = t
                apply(own, lufs, 0.2)
                mp.add_timeout(0, release)
            end
            return
        end
        job_poll:kill()
        job_poll = nil
        if not audible then own.read = t end
        decide(own, lufs, string.format("first %.0f s, took %.1f s", t, mp.get_time() - t0), 0.2)
        mp.add_timeout(0, release)
    end)
end

------------------------------------------------------------------ the queue

local look       = nil   -- the entry being measured: key, tmp, job (ffmpeg), wait
local look_timer = nil
local looked     = {}    -- entries done or given up, so none is asked for twice

-- yt-dlp is left to finish on its own and its answer ignored: it works on a
-- copy of the browser's cookies, and killed in the middle it would leave that
-- copy in /tmp. Its output file is gone from the directory either way.
local function stop_look()
    if look_timer then look_timer:kill(); look_timer = nil end
    local l = look
    if not l then return end
    look = nil
    looked[l.key] = nil
    if l.wait then l.wait:kill() end
    if l.job then spawn.kill(l.job) end
    os.remove(l.tmp)
end

local function next_in_queue()
    local pos   = mp.get_property_number("playlist-pos") or -1
    local count = mp.get_property_number("playlist-count") or 0
    if pos < 0 then return nil end
    local n = pos + 1
    if n >= count then
        if mp.get_property("loop-playlist") == "no" then return nil end
        n = 0
    end
    if n == pos then return nil end
    local id = youtube_id(mp.get_property("playlist/" .. n .. "/filename") or "")
    return id and "yt:" .. id, id
end

local function look_args(id)
    -- native, the plain string comes with quotes around it
    local ytdl = mp.get_property_native("user-data/mpv/ytdl/path")
    if type(ytdl) ~= "string" or ytdl == "" then ytdl = "yt-dlp" end
    local args = { ytdl, "--no-warnings" }
    for param, arg in pairs(mp.get_property_native("options/ytdl-raw-options") or {}) do
        args[#args + 1] = "--" .. param
        if arg ~= "" or param == "proxy" then args[#args + 1] = arg end
    end
    -- the later one of two opposite options counts
    for _, a in ipairs({ "--no-mark-watched", "--no-playlist", "--format", "ba",
                         "--print", "%(live_status)s %(protocol)s %(url)s",
                         "--", "https://www.youtube.com/watch?v=" .. id }) do
        args[#args + 1] = a
    end
    return args
end

local function look_ahead()
    look_timer = nil
    if not o.queue or look or not loaded or not audible then return end
    if job then look_soon() return end   -- the video that plays goes first
    local k, id = next_in_queue()
    if not k or k == key or looked[k] or load_kept(k) then return end
    looked[k] = true

    local l = { key = k, tmp = string.format("%s-next-%s.txt", TMP, id) }
    local t0 = mp.get_time()
    local function finish(lufs, why)
        look = nil
        if l.wait then l.wait:kill() end
        os.remove(l.tmp)
        if lufs then
            keep(k, lufs, "ahead")
            log("%s  next in the queue, took %.1f s  %.1f LUFS, gain %+.1f dB when it starts",
                k, mp.get_time() - t0, lufs, gain_for(lufs))
        else
            log("%s  next in the queue, not measured: %s", k, why)
        end
        look_soon()   -- the queue may have changed meanwhile
    end

    local started = spawn.start(look_args(id), { stdout = l.tmp, done = function(status)
        if look ~= l then return end
        local live, protocol, url = (read_line(l.tmp) or ""):match("^(%S+) (%S+) (%S+)$")
        if status ~= 0 or not url then
            finish(nil, "yt-dlp exit " .. status)
        elseif live == "is_live" or live == "is_upcoming" then
            finish(nil, "a live stream")
        elseif protocol ~= "https" and protocol ~= "http" then
            finish(nil, "no plain sound stream")
        else
            l.job = run_meter(url, 0, l.tmp, function(lufs, st)
                l.job = nil
                if look == l then finish(lufs, "ffmpeg exit " .. st) end
            end)
            if not l.job then finish(nil, "ffmpeg did not start") end
        end
    end })
    if not started then
        os.remove(l.tmp)
        log("%s  next in the queue, not measured: yt-dlp did not start", k)
        return
    end
    look = l
    l.wait = mp.add_timeout(LOOK_WAIT, function()
        stop_look()
        looked[k] = true
        log("%s  next in the queue, not measured: no answer in %d s", k, LOOK_WAIT)
    end)
end

-- Every seek, every answer and every change of the queue ends up here, so the
-- last one in a row is the one that counts.
look_soon = function()
    if look_timer then look_timer:kill() end
    look_timer = mp.add_timeout(LOOK_DELAY, look_ahead)
end

------------------------------------------------------------------ the meter

local function ensure_meter()
    for _, f in ipairs(mp.get_property_native("af") or {}) do
        if f.label == LABEL then return end
    end
    mp.commandv("af", "add", METER)
end

-- Gated loudness over the blocks so far (BS.1770): blocks under -70 were
-- never counted, then everything more than 10 LU under their mean is left
-- out as well.
local function integrated(hist)
    local sum, n = 0, 0
    for b, c in pairs(hist) do
        sum = sum + c * 10 ^ (b / 100)
        n = n + c
    end
    if n == 0 then return nil end
    local gate = (10 * math.log10(sum / n) - 10) * 10
    sum, n = 0, 0
    for b, c in pairs(hist) do
        if b >= gate then
            sum = sum + c * 10 ^ (b / 100)
            n = n + c
        end
    end
    if n == 0 then return nil end
    return 10 * math.log10(sum / n)
end

local last_pts = nil

local function sample()
    if not key then return end
    follow_track()
    local s = heard
    if not s or s.fixed then return end
    if mp.get_property_bool("core-idle") then return end
    local pts = mp.get_property_number("audio-pts")
    if not pts or pts == last_pts then return end
    last_pts = pts
    local m = mp.get_property_native("af-metadata/" .. LABEL)
    local v = m and tonumber(m["lavfi.r128.M"])
    if not v or v < -70 then return end
    local b = math.floor(v * 10 + 0.5)
    s.hist[b] = (s.hist[b] or 0) + 1
    s.n = s.n + 1
    if s.n < (s.kept and NEED_KEPT or NEED) or s.n % 5 ~= 0 then return end
    local lufs = integrated(s.hist)
    if not lufs then return end
    s.lufs = lufs
    local g = gain_for(lufs)
    if s.measured and math.abs(g - s.gain) < 1 then return end
    local first = not s.measured
    s.measured = true
    s.gain = g
    set_gain(g, first and 2 or 3)
    log("%s  %s  %s", short(key), s == own and "playing" or "playing, added track",
        describe(lufs, g))
end

local meter_timer = mp.add_periodic_timer(RATE, sample)
meter_timer:kill()

------------------------------------------------------------------ events

mp.register_event("start-file", function()
    gen = gen + 1
    stop_job()
    key, own, tracks, heard = nil, new_state(), {}, nil
    audible, tried, loaded, last_pts = false, false, false, nil
end)

-- After the ytdl hook (10 and 20), so its answer is there, and after a
-- watch_later file was applied, so its volume can be set back.
mp.add_hook("on_load", 30, function()
    if own_volume and volume then
        local cur = mp.get_property_number("volume")
        if cur and math.abs(cur - volume) > 0.01 then
            mp.set_property_number("volume", usable(volume) or cur)
        end
    end
    ensure_meter()

    twitch_login, twitch_next = twitch_next, nil
    key = identity()
    stop_look()
    if not key then return end

    local lufs, how = load_kept(key)
    if lufs then
        own.gain = gain_for(lufs)
        if how == "live" then own.kept = true else own.fixed = true end
        set_gain(own.gain, 0)
        log("%s  kept (%s)  %s", short(key), how, describe(lufs, own.gain))
        return
    end
    set_gain(0, 0)
    measure_ahead()
end)

-- The last moment before the first sound. A URL mpv first tried to open
-- itself reaches yt-dlp only through on_load_fail, so its answer can come
-- after on_load and the measurement starts here.
--
-- A local file waits here for its answer, at most HOLD: it starts playing
-- 0.01 s after this, before the 0.1 s its measurement takes. A stream waits
-- for the running answer only, at most HOLD_FIRST. Mostly that is here
-- already; without the wait 3 of 8 starts beat it by about 0.1 s and began 8
-- to 12 dB too loud. The full answer comes 1 to 3 s later, too long to wait.
mp.add_hook("on_preloaded", 30, function(hook)
    if key and not own.fixed and not own.kept then measure_ahead() end
    if not job or (own.gain and not job_file) then return end
    hook:defer()
    held = hook
    own.held = mp.get_time()
    local my_gen = gen
    mp.add_timeout(job_file and HOLD or HOLD_FIRST, function()
        if gen == my_gen then release() end
    end)
end)

mp.register_event("file-loaded", function()
    loaded = true
    meter_timer:resume()
end)

mp.register_event("playback-restart", function()
    -- what a video still being measured started with
    if not audible and job and not job_file then
        log("%s  first sound after %.0f s read, waited %.2f s, gain %+.1f dB", short(key),
            own.read or 0, own.held or 0, mp.get_property_number("volume-gain") or 0)
    end
    audible = true
    look_soon()
end)

mp.observe_property("playlist", "none", function()
    if audible then look_soon() end
end)

mp.observe_property("aid", "native", function()
    if key then follow_track() end
end)

local function file_ends()
    loaded = false
    meter_timer:kill()
    stop_job()
    if key and own.measured and not own.fixed and own.n >= KEEP_LIVE then
        keep(key, own.lufs, "live")
    end
    key = nil
end

mp.register_event("end-file", file_ends)
mp.register_event("shutdown", function()
    file_ends()
    stop_look()
    -- only a change still waiting: a player that does not own the level has none
    if vol_timer then write_volume() end
end)

ensure_meter()
