-- per_video.lua
-- Small values remembered per video, for scripts that bring a video back the
-- way it was left.
--
--   local per_video = require "per_video"
--   local store = per_video.store("chat")
--   store.set(per_video.key(), "off")
--   store.get(per_video.key())          -- "off", or nil
--
-- mpv's own watch_later cannot do this: it is written only when the player
-- quits in the middle of a video, and deleted once the video is resumed. A
-- video that plays to its end or is skipped leaves nothing behind.
--
-- Each value is one line in a file of its own, in
-- $XDG_STATE_HOME/mpv/per-video/<store>/. A key of nil is never stored, so a
-- caller need not check.

local mp    = require "mp"
local msg   = require "mp.msg"
local utils = require "mp.utils"
local spawn = require "spawn"

local M = {}

local DIR = (os.getenv("XDG_STATE_HOME")
             or ((os.getenv("HOME") or ".") .. "/.local/state")) .. "/mpv/per-video"

-- What counts as "the same video", while one is loaded.
--   * YouTube -> the video id, so a video opened directly and out of a
--     playlist or a mix is one video.
--   * a local file -> its full path.
--   * any other address -> as it is.
--   * nil for what is new every time: a resolved Twitch stream, the edl:// of
--     POV mode's second player, standard input.
function M.key()
    local p = mp.get_property("path") or ""
    local id
    if p:match("youtube%.com/watch") then
        id = p:match("[?&]v=([%w_%-]+)")
    elseif p:match("youtube%.com/live/") then
        id = p:match("youtube%.com/live/([%w_%-]+)")
    elseif p:match("youtube%.com/embed/") then
        id = p:match("youtube%.com/embed/([%w_%-]+)")
    else
        id = p:match("^https?://youtu%.be/([%w_%-]+)")
    end
    if id then return "yt:" .. id end
    if p == "" or p == "-" or p:match("^edl:") or p:match("^memory:") or p:match("^fd") then
        return nil
    end
    if p:match("^%a[%w+.-]*://") then
        if p:match("%.m3u8") or p:match("ttvnw%.net") or p:match("twitch%.tv/") then return nil end
        return p
    end
    return utils.join_path(mp.get_property("working-directory") or "", p)
end

-- djb2 without bit ops, exact in Lua's doubles, as in loudness.lua.
local function file_name(key)
    local h = 5381
    for i = 1, #key do h = (h * 33 + key:byte(i)) % 4294967296 end
    local name = key:gsub("[^A-Za-z0-9]+", "_")
    if #name > 80 then name = name:sub(-80) end
    return string.format("%s_%08x", name, h)
end

function M.store(name)
    local dir = DIR .. "/" .. name
    local s = {}

    function s.get(key)
        local f = key and io.open(dir .. "/" .. file_name(key), "r")
        if not f then return nil end
        local line = f:read("*l")
        f:close()
        return line
    end

    function s.set(key, line)
        if not key or s.get(key) == line then return end
        local path = dir .. "/" .. file_name(key)
        local f = io.open(path .. ".tmp", "w")
        if not f then
            spawn.wait({ "mkdir", "-p", dir })
            f = io.open(path .. ".tmp", "w")
        end
        if not f then
            msg.warn("cannot write " .. path)
            return
        end
        f:write(line, "\n")
        f:close()
        -- renamed over the old one, so a reader never sees half a line
        os.rename(path .. ".tmp", path)
    end

    return s
end

return M
