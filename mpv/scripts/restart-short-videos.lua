-- Short videos (music videos etc.) always start from the beginning instead of
-- resuming at the saved position (save-position-on-quit=yes). Resume stays
-- active for anything longer than the threshold.
--
-- A stream that is live right now saves no position at all. Its time counts
-- from where playback joined it, so a saved place means nothing the next
-- time, and one past the last minute or so that the stream holds stops
-- playback before it starts. mpv saves none for a stream it cannot seek, but
-- the cache makes a YouTube live stream seekable, so mpv would save one.
package.path = mp.command_native({ "expand-path", "~~/script-modules/?.lua" })
               .. ";" .. package.path
local video = require 'video'

local THRESHOLD = 600 -- seconds; videos shorter than this never resume

mp.register_event("file-loaded", function()
    if video.is_live(video.answer()) then
        mp.set_property("file-local-options/save-position-on-quit", "no")
        return
    end
    -- ytdl_fail_notice.lua puts a video back where it was a moment ago
    if mp.get_opt("keep_start") == "yes" then return end
    local dur = mp.get_property_number("duration")
    local pos = mp.get_property_number("time-pos")
    if dur and pos and dur < THRESHOLD and pos > 1 then
        mp.commandv("seek", "0", "absolute", "exact")
        mp.osd_message("Short video: starting from beginning")
    end
end)
