-- ytdl_fail_notice.lua
-- Turn a yt-dlp load failure into a readable message instead of mpv exiting.
--
-- What happens next depends on what else there is to play:
--   * more in the playlist: mpv goes on to it by itself, and only the message
--     is ours. The queue stays as it is.
--   * nothing more, but a video was left in the middle for the one that
--     failed: that video comes back where it was, and the rest of the queue
--     with it.
--   * neither: mpv ends as it always does.
--
-- Main case it exists for: YouTube "post-live" VODs (a finished livestream that
-- YouTube still serves as thousands of ~2 s DASH chunks). yt-dlp -J then emits
-- hundreds of MB of fragment URLs, mpv's subprocess capture stops at 64 MiB,
-- the JSON is truncated and ytdl_hook reports "failed to parse JSON data".

local mp  = require 'mp'
local msg = require 'mp.msg'

package.path = mp.command_native({ "expand-path", "~~/script-modules/?.lua" })
               .. ";" .. package.path
local spawn = require 'spawn'
local video = require 'video'

-- mpv's subprocess capture_size default; a stdout of exactly this size means
-- yt-dlp's output was cut off, not that yt-dlp failed.
local CAPTURE_SIZE = 67108864

local POST_LIVE_MSG =
    "Can't play: long live-stream recording\n" ..
    "\n" ..
    "YouTube still serves this stream as thousands of small chunks, and\n" ..
    "yt-dlp's metadata for it is larger than mpv's 64 MiB limit.\n" ..
    "\n" ..
    "YouTube converts finished streams into normal videos by itself, so\n" ..
    "this usually starts working after a while. Until then, watch it in\n" ..
    "the browser."

-- The last file that loaded, unless it played to its end: path, position, and
-- the options that came with it and are gone once its entry is.
local good = nil
local playing = false     -- it is the file that is open right now
local saved_idle = nil
local restoring = false

mp.register_event("file-loaded", function()
    restoring = false
    playing = true
    local entry = mp.get_property_number("playlist-pos", -1)
    good = {
        path    = mp.get_property("path"),
        id      = mp.get_property_number("playlist/" .. entry .. "/id"),
        title   = mp.get_property("force-media-title"),
        channel = video.twitch_stream(),
    }
    -- The time of a live stream counts from where playback joined it, so a
    -- position in it means nothing the next time.
    good.live = good.channel ~= nil or video.is_live(video.answer())
    if saved_idle ~= nil then          -- failure handled, put idle back
        mp.set_property("idle", saved_idle)
        saved_idle = nil
    end
end)

-- Runs for a file that failed to load as well.
mp.add_hook("on_unload", 50, function()
    if playing and good then good.pos = mp.get_property_number("time-pos") end
    playing = false
end)

mp.register_event("end-file", function(e)
    if e.reason == "eof" then good = nil end
end)

local function more_to_play()
    local count = mp.get_property_number("playlist-count", 0)
    if count < 2 then return false end
    return mp.get_property("loop-playlist") ~= "no"
           or mp.get_property_number("playlist-pos", 0) < count - 1
end

-- The place of the good video in the playlist, nil when it is not in it any
-- more because the one that failed replaced it.
local function its_place()
    for i, entry in ipairs(mp.get_property_native("playlist") or {}) do
        if entry.id == good.id then return i - 1 end
    end
end

local function bring_back()
    local options = { ["force-media-title"] = good.title or "" }
    if good.channel then
        options["script-opts-append"] = "twitch_channel=" .. good.channel
    elseif good.pos and not good.live then
        options["start"] = string.format("%.3f", good.pos)
        -- restart-short-videos.lua leaves this start alone
        options["script-opts-append"] = "keep_start=yes"
    end
    msg.info("restoring " .. good.path .. " at " .. (options["start"] or "its live edge"))
    local place = its_place()
    if place then mp.commandv("playlist-remove", place) end
    mp.command_native({ name = "loadfile", url = good.path, options = options,
                        flags = place and "insert-at-play" or "replace",
                        index = place or 0 })
end

mp.add_hook("on_load_fail", 50, function()
    local url = mp.get_property("stream-open-filename", "")
    local r   = mp.get_property_native("user-data/mpv/ytdl/json-subprocess-result")

    local post_live = r and r.status == 0 and r.stdout and #r.stdout >= CAPTURE_SIZE
    local text
    if post_live then
        text = POST_LIVE_MSG
    elseif r and r.status ~= 0 then
        local first = (r.stderr or ""):match("^[^\n]*") or ""
        text = "Can't play: yt-dlp failed\n\n" .. (first ~= "" and first or url)
    else
        return   -- not a ytdl failure, leave mpv's normal handling alone
    end

    msg.error((text:gsub("\n", " ")))
    spawn.start({ "notify-send", "-a", "mpv", "-i", "mpv",
                  post_live and "mpv: live-stream recording not playable yet"
                            or "mpv: yt-dlp failed", text })

    if more_to_play() then
        mp.osd_message(text, 10)
        return
    end
    if not good or good.path == url or restoring then
        return   -- nothing to go back to, and the notification says why
    end

    -- mpv would quit now, so it is kept until the video is back.
    if saved_idle == nil then
        saved_idle = mp.get_property("idle")
    end
    mp.set_property_bool("idle", true)
    mp.osd_message(text, 10)
    restoring = true
    mp.add_timeout(0.3, bring_back)
end)
