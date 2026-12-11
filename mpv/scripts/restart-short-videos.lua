-- Short videos (music videos etc.) always start from the beginning instead of
-- resuming at the saved position (save-position-on-quit=yes). Resume stays
-- active for anything longer than the threshold.
--
-- A stream that is live right now saves no position at all. Its time counts
-- from where playback joined it, so a saved place means nothing the next
-- time, and one past the last minute or so that the stream holds stops
-- playback before it starts. mpv saves none for a stream it cannot seek, but
-- the cache makes a YouTube live stream seekable, so mpv would save one.
local utils = require 'mp.utils'

local THRESHOLD = 600 -- seconds; videos shorter than this never resume

-- yt-dlp's answer, which mpv's ytdl hook keeps in user-data, says whether the
-- stream is live. Its id must be in the path, or the answer is left over from
-- an earlier video.
local function is_live()
    local res = mp.get_property_native("user-data/mpv/ytdl/json-subprocess-result")
    if type(res) ~= "table" or res.status ~= 0 or type(res.stdout) ~= "string" then
        return false
    end
    local j = utils.parse_json(res.stdout)
    if type(j) ~= "table" or type(j.id) ~= "string"
       or not mp.get_property("path", ""):find(j.id, 1, true) then
        return false
    end
    return j.is_live == true or j.live_status == "is_live"
end

mp.register_event("file-loaded", function()
    if is_live() then
        mp.set_property("file-local-options/save-position-on-quit", "no")
        return
    end
    local dur = mp.get_property_number("duration")
    local pos = mp.get_property_number("time-pos")
    if dur and pos and dur < THRESHOLD and pos > 1 then
        mp.commandv("seek", "0", "absolute", "exact")
        mp.osd_message("Short video: starting from beginning")
    end
end)
