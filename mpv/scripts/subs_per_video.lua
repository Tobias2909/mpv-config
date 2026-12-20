-- Subtitles per video
--
-- A video opens with its subtitles the way it was left: off, hidden, or on the
-- track that was picked. mpv forgets such a choice with the session, and its
-- resume files hold one only for a video that was quit in the middle.
--
-- WHAT IS REMEMBERED, written when a video is left:
--   * everything changed by hand while it played: the track (j, the subtitle
--     menu) and the visibility (v), each on its own, so the same key that
--     turned subtitles off turns them on again;
--   * subtitles that were off all along because the video before was left that
--     way. A video seen without subtitles comes back without them.
-- A video that played with what mpv picked by itself leaves nothing, so it
-- still follows a choice made for the session.
--
-- A remembered state is set for its own file only (file-local-options), it
-- does not reach the next one. A track is remembered by language and title,
-- as its number depends on the order yt-dlp lists them in.
--
-- `sid` and `sub-visibility` are out of watch-later-options in mpv.conf, so
-- there is one owner. Resume files written before that still carry them, and
-- mpv applies them before on_load and keeps them for every later file. Here
-- they count for their own video alone. Only "off" is remembered from them,
-- and only for a video that has subtitles: of 47 resume files that said off,
-- 41 belonged to videos without any, the value had come from a video before.
--
-- The English track of translate_subs.lua is not a choice made for a video:
-- it is left out, and so is what its removal does to the track.

local mp    = require "mp"
local msg   = require "mp.msg"
local utils = require "mp.utils"

package.path = mp.command_native({ "expand-path", "~~/script-modules/?.lua" })
               .. ";" .. package.path
local per_video = require "per_video"
local store     = per_video.store("subtitles")

local TRACK, VISIBLE = "sid", "sub-visibility"
local SHOWN = mp.get_property(VISIBLE)     -- what mpv.conf says

-- carry   what the next file starts with, as mpv would have it
-- found   the value expected at the next on_load; any other one there comes
--         from a resume file
-- start   the value the current file started with
-- own     the current file has a value of its own, gone when it ends
-- before  what comes back then
local opt = {}
for _, name in ipairs({ TRACK, VISIBLE }) do
    local v = mp.get_property("options/" .. name)
    opt[name] = { carry = v, found = v }
end

local key  = nil
local kept = {}     -- remembered for this video: track ("no" or {lang, title}), visible

local function set_own(name, value)
    local o = opt[name]
    if not o.own then o.before = mp.get_property("options/" .. name) end
    o.own = true
    mp.set_property("file-local-options/" .. name, value)
end

local function read_kept()
    local t = utils.parse_json(store.get(key) or "")
    return type(t) == "table" and t or {}
end

local function write_kept()
    store.set(key, (utils.format_json(kept)))
end

-- Before the ytdl hook (10), which sets a track number back to auto: what is
-- there now and was not left there comes from a resume file.
mp.add_hook("on_load", 5, function()
    for name, o in pairs(opt) do
        local v = mp.get_property("options/" .. name)
        o.own = false
        if v ~= o.carry then mp.set_property("options/" .. name, o.carry) end
        if v ~= o.found then set_own(name, v) end
    end
end)

mp.add_hook("on_load", 30, function()
    key  = per_video.key()
    kept = read_kept()
    if kept.track == "no" then set_own(TRACK, "no") end
    if kept.visible ~= nil then set_own(VISIBLE, kept.visible and "yes" or "no") end
end)

local function sub_tracks()
    local subs = {}
    for _, t in ipairs(mp.get_property_native("track-list") or {}) do
        local file = t["external-filename"] or ""
        if t.type == "sub" and not file:find("/translate-subs/", 1, true) then
            subs[#subs + 1] = t
        end
    end
    return subs
end

-- The tracks are known here and none is selected yet.
mp.add_hook("on_preloaded", 30, function()
    local want = kept.track
    if type(want) ~= "table" then return end
    local same_lang
    for _, t in ipairs(sub_tracks()) do
        if t.lang == want.lang then
            if t.title == want.title then
                set_own(TRACK, tostring(t.id))
                return
            end
            same_lang = same_lang or t.id
        end
    end
    if same_lang then set_own(TRACK, tostring(same_lang)) end
end)

mp.register_event("file-loaded", function()
    for name, o in pairs(opt) do o.start = mp.get_property("options/" .. name) end
end)

-- Runs before the file is closed, also when the player quits, and the player
-- waits for it, so the tracks are still there.
mp.add_hook("on_unload", 30, function()
    local subs = sub_tracks()
    for name, o in pairs(opt) do
        local v = mp.get_property("options/" .. name)
        local by_hand = o.start ~= nil and v ~= o.start
        if name == TRACK then
            if v == "no" then
                if by_hand or kept.track == nil then kept.track = "no" end
            elseif by_hand and v ~= "auto" then
                local picked = nil
                for _, t in ipairs(subs) do
                    if tostring(t.id) == v then picked = { lang = t.lang, title = t.title } end
                end
                if picked then kept.track = picked else by_hand = false end
            else
                -- auto again is what removing the translation leaves behind
                by_hand = false
            end
        elseif by_hand or (kept.visible == nil and v ~= SHOWN) then
            kept.visible = v == "yes"
        end
        -- A track number means nothing in another file, so one picked in a file
        -- with a state of its own ends there. Off and hidden go on.
        o.found = o.own and o.before or v
        o.carry = o.found
        if by_hand and (name == VISIBLE or v == "no") then o.carry = v end
        if not o.own and o.start == "no" and v == "auto" then o.carry = "no" end
        o.start = nil
    end
    -- without subtitles there was nothing to decide
    if key and #subs > 0 and next(kept) then
        write_kept()
        msg.verbose("left with " .. (utils.format_json(kept) or "?"))
    end
end)
