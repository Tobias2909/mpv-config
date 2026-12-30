-- sponsorblock.lua
-- SponsorBlock segments for YouTube videos, from https://sponsor.ajay.app.
--
-- Every segment of the categories in LABELS is published to
-- user-data/sponsorblock/segments, where the patched ModernZ draws it on the
-- seek bar, names it in the hover tooltip and offers its start and end as
-- right click snap points. Only the AUTO_SKIP categories are skipped on their
-- own. The rest are marked and left to the viewer.
--
-- b turns automatic skipping off for the current video. The next video starts
-- with it on again.
--
-- A stream that is live right now gets no segments at all, see below.
--
-- The server is asked by the first four hex digits of the video id's sha256,
-- the way the browser extension does it, so it never learns which video
-- plays. The answer covers every video sharing that prefix and is filtered
-- here.

local mp    = require 'mp'
local msg   = require 'mp.msg'
local utils = require 'mp.utils'

package.path = mp.command_native({ "expand-path", "~~/script-modules/?.lua" })
               .. ";" .. package.path
local spawn = require 'spawn'
local video = require 'video'

local API = "https://sponsor.ajay.app/api/skipSegments"

-- category id -> tooltip label
local LABELS = {
    sponsor     = "Sponsor",
    selfpromo   = "Self promotion",
    interaction = "Interaction reminder",
    intro       = "Intro",
    outro       = "Outro",
    preview     = "Preview / recap",
    filler      = "Filler",
}

local AUTO_SKIP = { sponsor = true, selfpromo = true, intro = true }

local segments = {}        -- sorted by start: { start, stop, category, label }
local skipping = true      -- reset to true on every new file
local job = nil            -- the request that is running
local requested = false    -- a request is running or done for this file
local seek_pending = false -- an automatic skip was issued and has not landed yet
local current_id = nil     -- the YouTube id of this file, if it has one
local live = nil           -- nil until the file has loaded, then true or false

local function publish()
    if #segments == 0 then
        mp.del_property("user-data/sponsorblock/segments")
    else
        mp.set_property_native("user-data/sponsorblock/segments", segments)
    end
end

local function parse(id, body)
    local json = utils.parse_json(body or "")
    if type(json) ~= "table" then return {} end   -- "Not Found" when no video matches
    local list = {}
    for _, v in ipairs(json) do
        if v.videoID == id then
            for _, s in ipairs(v.segments or {}) do
                local a, b = s.segment and s.segment[1], s.segment and s.segment[2]
                if LABELS[s.category] and a and b and b > a then
                    list[#list + 1] = { start = a, stop = b, category = s.category,
                                        label = LABELS[s.category] }
                end
            end
        end
    end
    table.sort(list, function(x, y) return x.start < y.start end)
    return list
end

local ANSWER = string.format("%s/mpv-sponsorblock-%d.json",
                             os.getenv("XDG_RUNTIME_DIR") or "/tmp", utils.getpid())

local function forget_request()
    if job then spawn.kill(job) end
    job = nil
    os.remove(ANSWER)
end

local function fetch(id)
    requested = true
    local cats = {}
    for c in pairs(LABELS) do cats[#cats + 1] = c end
    table.sort(cats)
    -- A server that is down for a moment is asked again. "Not Found" is an
    -- answer, not an error, so a video without segments is asked for once.
    -- curl writes the file itself, since only then does a new try replace what
    -- the one before it got.
    job = spawn.start({ "sh", "-c",
        'p=$(printf %s "$1" | sha256sum | cut -c1-4) && ' ..
        'exec curl -sL --max-time 10 --retry 2 --retry-delay 3 --retry-all-errors ' ..
        '-o "$5" -G --data-urlencode "$2" --data-urlencode "$3" "$4/$p"',
        "sh", id, "categories=" .. utils.format_json(cats),
        'actionTypes=["skip","mute"]', API, ANSWER },
    { done = function(status)
        job = nil
        local f = io.open(ANSWER, "r")
        local body = f and f:read("*a")
        if f then f:close() end
        os.remove(ANSWER)
        if live then return end
        if status ~= 0 then
            msg.warn("request failed for " .. id .. ": curl exit " .. status)
            return
        end
        segments = parse(id, body)
        msg.info(("%d segment(s) for %s"):format(#segments, id))
        publish()
    end })
end

-- A stream that is live right now counts its time from where playback joined
-- it, not from where the stream began, so no segment lines up with it. Worse,
-- a skip lands past the last minute or so that the stream holds, and playback
-- ends on the spot, so an intro marked from 0 s ends a live stream before
-- anything plays. So a live stream gets no segments.

local function auto_skip(_, pos)
    if not pos or live ~= false or not skipping or seek_pending
       or mp.get_property_bool("pause") then return end
    for i, s in ipairs(segments) do
        -- the 0.1 s margin keeps a landing just short of the end from skipping again
        if AUTO_SKIP[s.category] and pos >= s.start and pos < s.stop - 0.1 then
            -- skipped segments that follow within a second join this skip,
            -- so an intro straight into a sponsor costs one seek, not two
            local stop, names, seen = s.stop, { s.label:lower() }, { [s.category] = true }
            for j = i + 1, #segments do
                local n = segments[j]
                if AUTO_SKIP[n.category] and n.start <= stop + 1 and n.stop > stop then
                    stop = n.stop
                    if not seen[n.category] then
                        seen[n.category] = true
                        names[#names + 1] = n.label:lower()
                    end
                end
            end
            seek_pending = true
            mp.commandv("seek", stop + 0.01, "absolute+exact")
            mp.osd_message(("Skipped %s (%d s)"):format(table.concat(names, " and "),
                                                        math.floor(stop - pos + 0.5)))
            return
        end
    end
end

mp.register_event("start-file", function()
    forget_request()
    segments, skipping, requested, seek_pending = {}, true, false, false
    live = nil
    publish()
    current_id = video.youtube_id(mp.get_property("path"))
    if current_id then fetch(current_id) end
end)

mp.register_event("file-loaded", function()
    live = current_id ~= nil and video.is_live(video.answer())
    if live then
        msg.info("live stream, segments left out")
        segments = {}
        publish()
        return
    end
    -- a downloaded video carries its source URL in the PURL tag
    if requested then return end
    local id = video.youtube_id(mp.get_property("metadata/by-key/PURL"))
    if id then fetch(id) end
end)

mp.register_event("playback-restart", function() seek_pending = false end)
mp.observe_property("time-pos", "number", auto_skip)
mp.register_event("shutdown", forget_request)

mp.add_key_binding("b", "toggle", function()
    skipping = not skipping
    mp.osd_message(skipping and "SponsorBlock: auto skip on"
                             or "SponsorBlock: auto skip off for this video")
end)
