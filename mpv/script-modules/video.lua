-- video.lua
-- What is playing, for every script that has to know.
--
--   local video = require "video"
--   video.youtube_id(url)       -- the 11 characters, or nil
--   video.twitch_channel(url)   -- the login of a channel page, or nil
--   video.twitch_stream()       -- the login when a resolved stream plays, or nil
--   video.answer()              -- yt-dlp's answer for this file, or nil
--   video.is_live(answer)       -- true for a stream that is on right now

local mp    = require "mp"
local utils = require "mp.utils"

local M = {}

local YOUTUBE_PAGES = { live = true, shorts = true, embed = true, v = true }
-- Player pages without a video in their address. Both words are as long as an
-- id is.
local NO_VIDEO = { live_stream = true, videoseries = true }

local function under(host, name)
    return host == name or host:sub(-#name - 1) == "." .. name
end

function M.youtube_id(url)
    if type(url) ~= "string" then return nil end
    local id = url:match("^ytdl://([%w_%-]+)$")
    if not id then
        local host, rest = url:gsub("^ytdl://", ""):gsub("^https?://", "")
                              :match("^([%w.%-]+)/(.*)$")
        if not host then return nil end
        host = host:lower()
        if under(host, "youtu.be") then
            id = rest:match("^([%w_%-]+)")
        elseif under(host, "youtube.com") or under(host, "youtube-nocookie.com") then
            local page, last = rest:match("^(%w+)/([%w_%-]+)")
            if rest:match("^watch") then
                id = rest:match("[?&]v=([%w_%-]+)")
            elseif YOUTUBE_PAGES[page] and not NO_VIDEO[last] then
                id = last
            end
        end
    end
    return id and #id == 11 and id or nil
end

-- The first part of a Twitch address is the channel, but not everywhere, and
-- a recording or a clip has no live chat although it may name one. The
-- handoff in bin/ sorts them the same way.
local NOT_A_CHANNEL = { videos = true, directory = true }
local NOT_LIVE      = { clip = true, v = true, video = true }

function M.twitch_channel(url)
    local host, rest = (url or ""):match("^https?://([%w.%-]+)/(.*)$")
    if host ~= "twitch.tv" and host ~= "www.twitch.tv" and host ~= "m.twitch.tv" then
        return nil
    end
    local login, page = rest:match("^([%w_]+)/?([%w_]*)")
    if not login or NOT_A_CHANNEL[login] or NOT_LIVE[page] then return nil end
    return login:lower()
end

-- Twitch arrives as a resolved HLS playlist, which names the channel nowhere,
-- so the handoff names it in a script option that belongs to that one file.
-- An mpv started by hand on such a playlist is known by a title shaped like
-- the channel's address.
function M.twitch_stream()
    local path = mp.get_property("path") or ""
    if not path:match("%.m3u8") and not path:match("ttvnw%.net") then return nil end
    local login = mp.get_opt("twitch_channel")
    if not login or login == "" then
        login = M.twitch_channel("https://" .. mp.get_property("force-media-title", ""))
    end
    return login and login:lower()
end

-- mpv's ytdl hook runs yt-dlp to open the file and keeps what it said in
-- user-data until the file ends, so nothing has to be looked up again. It is
-- there from on_load priority 11 on, or after on_load_fail for an address mpv
-- first tried to open by itself. Parsing takes about 1 ms.
function M.answer()
    local res = mp.get_property_native("user-data/mpv/ytdl/json-subprocess-result")
    if type(res) ~= "table" or res.status ~= 0 or type(res.stdout) ~= "string" then
        return nil
    end
    local j = utils.parse_json(res.stdout)
    if type(j) ~= "table" or (j._type and j._type ~= "video") then return nil end
    local id = M.youtube_id(mp.get_property("path"))
    if id and j.id ~= id then return nil end
    return j
end

function M.is_live(j)
    return j ~= nil and (j.is_live == true or j.live_status == "is_live")
end

return M
