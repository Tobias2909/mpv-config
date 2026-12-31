-- English subtitles for Japanese YouTube videos
--
-- WHAT IT DOES. On a YouTube video whose original speech is Japanese, one key
-- starts a background worker that fetches the original audio track, transcribes
-- it, translates it and writes a growing SRT which is added as a normal
-- subtitle track. The worker runs far ahead of playback, so subtitles are
-- simply there when their moment arrives.
--
-- OFF BY DEFAULT, deliberately. Nothing is downloaded, no model is loaded and
-- no GPU work happens until the key is pressed. The only thing that runs by
-- itself is the language probe, and that only reads what yt-dlp said about the
-- video when mpv opened it.
--
-- THREE STEPS. The first press starts, the second one stops the work and leaves
-- the finished lines on screen, the third one takes them away. One key does
-- this for the video and the chat, another one for the video alone, see press().
--
-- WHY A NATIVE SUBTITLE TRACK RATHER THAN AN OSD OVERLAY. The chat overlay's
-- "beside" mode shrinks the video with video-margin-ratio-right. Subtitles
-- drawn by mpv live in the video rectangle and follow that shrink for free,
-- and mpv's own sub-use-margins then places them in the black bar rather than
-- on top of the picture. An overlay would have to track the margin itself.
-- The two features share no state; this one only ever reads.
--
-- WHY RELOADS ARE RARE AND TIMED. Re-reading the file blanks the displayed cue
-- briefly. Measured: at two reloads a second, 0,83% of samples were blank
-- while a cue was due, every episode under one frame at 60 Hz; at one reload
-- per five seconds, 3 samples in 4282. Deferring each reload into a gap
-- between cues measured zero. Since the worker is minutes ahead there is no
-- reason to reload often, so it does both -- rarely, and in a gap.

local mp      = require "mp"
local msg     = require "mp.msg"
local utils   = require "mp.utils"
local options = require "mp.options"

package.path = mp.command_native({ "expand-path", "~~/script-modules/?.lua" })
               .. ";" .. package.path
local spawn = require "spawn"
local video = require "video"

local o = {
    -- run the language probe on every youtube file
    probe = true,
    -- announce on screen when a video is eligible
    announce = true,

    -- what to do with speech that was already in english
    -- "suppress" drops those cues, "off" keeps everything
    filter_english = "suppress",
    -- share of latin letters above which a line counts as english
    latin_threshold = 0.5,
    -- lines shorter than this are never judged
    min_chars = 3,

    asr_model = "large-v3",
    mt_model = "entai2965/sugoi-v4-ja-en-ctranslate2",
    device = "cuda",
    beam_size = 5,

    -- a gap this far ahead of the playhead counts as urgent and is
    -- transcribed at full speed; everything else is filled in the background
    lookahead = 180,
    -- what the worker does once the window in front of the playhead is
    -- covered. "whole" carries on and transcribes the entire video, on to its
    -- end first and then the part before the playhead, so
    -- seeking is instant afterwards, at the cost of the gpu being busy for
    -- several minutes. "ahead" stops there and idles, keeping the gpu nearly
    -- free, at the cost of a short wait when seeking somewhere unvisited.
    fill = "whole",
    -- drop cached audio untouched for this many days; 0 keeps it for ever
    audio_cache_days = 7,
    -- seconds of audio per transcription pass
    chunk = 120,
    -- never hand the recogniser less audio than this. The gap left to fill is
    -- whatever playback has just uncovered, a second or two, or what seeking
    -- left. A clip that short is where it invents closing lines, and where it
    -- recognises the same speech again and again with other boundaries
    min_clip = 120,
    -- Already covered audio handed to the recogniser before the gap, as a
    -- running start, so no sentence is cut at a cold clip boundary.
    clip_back = 15,
    -- Voice activity detection. Off on purpose: the detector removes what it
    -- judges to be non-speech before the recogniser sees it, so anything it
    -- misjudges produces no subtitle at all. Against a human track, 7% of the
    -- speech in a noisy video went missing with it on against 3% with it off, in
    -- stretches of up to 24 seconds. It costs throughput, which is spare.
    vad = false,
    -- keep total cached audio under this many megabytes, oldest dropped
    -- first; 0 disables. Cues are never dropped, they cost gpu time to rebuild
    audio_cache_mb = 2000,
    -- group recogniser segments into whole clauses before translating, so the
    -- translator sees a sentence with its predicate rather than a fragment
    merge = true,
    -- silence between words that ends a group
    merge_gap = 0.4,
    -- show a translated clause on the timings of the speech it came from,
    -- rather than as one cue lasting the whole clause
    split_cues = true,
    -- a cue is never displayed longer than this, and never shorter than the
    -- minimum unless the next cue starts sooner
    max_cue = 7,
    min_cue = 1,
    -- translate a partial batch after this long, so the first subtitle after a
    -- seek does not wait for a full batch of clauses
    emit_after = 2.5,
    -- japanese term to english replacements applied before translation, tab
    -- separated. Empty uses the file next to this config if there is one
    glossary = "",
    -- share of the wall clock the background fill may use, so the video
    -- shaders keep the gpu they need
    duty = 0.8,
    -- restart transcription this far before the playback position after a seek
    rewind = 5,
    -- translate the video title as well and show that instead of the japanese
    -- one, in the on screen controls and in the window title
    translate_title = true,

    -- never reload the subtitle file more often than this
    reload_interval = 20,
    -- how long to wait for a gap between cues before reloading anyway
    reload_defer_max = 5,
    -- how often to publish the playback position and look for new cues
    poll = 1.0,
    -- treat the video as watched through when the playhead got this close to
    -- the end. The cached audio is then dropped, since it is only needed again
    -- for a stretch that was skipped and refetching costs seconds
    watched_slack = 60,
}
options.read_options(o, "translate_subs")

local STATE_DIR = (os.getenv("XDG_STATE_HOME")
                   or ((os.getenv("HOME") or ".") .. "/.local/state"))
                  .. "/mpv/translate-subs"

local WORKER_ERR = string.format("%s/mpv-translate-%d.err",
                                 os.getenv("XDG_RUNTIME_DIR") or "/tmp", utils.getpid())

local eligible   = nil   -- probe result for the current file
local job        = nil   -- running worker, see start()
local timer      = nil

local function read_file(path)
    local f = io.open(path, "r")
    if not f then return nil end
    local s = f:read("*a")
    f:close()
    return s
end

--------------------------------------------------------------------- probe

-- Is the ORIGINAL speech Japanese?
--
-- The `language` field is not trustworthy: a Japanese video on an English
-- branded channel reports `en-US`. What YouTube does tell reliably is which
-- language its own speech recognition ran in, which yt-dlp gives as the single
-- `<lang>-orig` key of automatic_captions. That key was right on a video whose
-- `language` was wrong, and Whisper's own audio check agreed with it.
local function japanese(j)
    local function main_part(lang) return lang:match("^[^-]*") end
    for name in pairs(j.automatic_captions or {}) do
        local lang = name:match("^(.*)%-orig$")
        if lang then return main_part(lang) == "ja", "automatic_captions:" .. name end
    end
    for name in pairs(j.subtitles or {}) do
        if main_part(name) == "ja" then return true, "subtitles:" .. name end
    end
    local lang = type(j.language) == "string" and j.language or "none"
    return main_part(lang) == "ja", "language:" .. lang
end

local function probe_file()
    eligible = nil
    if not o.probe or not video.youtube_id(mp.get_property("path")) then return end
    local j = video.answer()
    if not j then return end
    local why
    eligible, why = japanese(j)
    msg.info("language probe: japanese=" .. tostring(eligible) .. " (" .. why .. ")")
    if eligible and o.announce then
        mp.osd_message("Japanese detected. Press the translate key for English subtitles.", 4)
    end
end

------------------------------------------------------------------- worker

local function our_sid()
    if not job then return nil end
    for _, t in ipairs(mp.get_property_native("track-list") or {}) do
        if t.type == "sub" and t["external-filename"] == job.srt then
            return t.id
        end
    end
    return nil
end

-- Whether the chat goes along with what happens here, which the last key pressed
-- decides.
local with_chat = true

-- Publish progress so other scripts can show it without either side knowing
-- anything about the other. The key cheat sheet reads this, and the chat overlay
-- follows it while `chat` is true; nothing writes back.
local function publish()
    if not job then
        mp.set_property_native("user-data/translate_subs",
                               { state = "off", chat = with_chat })
        return
    end
    local pct = 0
    if (job.duration or 0) > 0 then
        pct = math.floor(100 * (job.covered or 0) / job.duration + 0.5)
    end
    mp.set_property_native("user-data/translate_subs", {
        state = job.state or "starting",
        chat = with_chat,
        download_pct = job.download_pct or 0,
        covered = job.covered or 0,
        duration = job.duration or 0,
        cues = job.cues or 0,
        pct = pct,
        -- Seconds of subtitles in front of the playhead. The number a viewer
        -- actually wants: a percentage of the whole video says nothing about
        -- whether the next minute is covered.
        ahead = job.ahead or 0,
        position = job.last_pos or 0,
        title = job.title or "",
        title_en = job.title_en or "",
    })
end

-- SHOWING THE TRANSLATED TITLE. force-media-title is what the on screen
-- controls and the window title read, so overriding it puts the english title
-- everywhere the japanese one was, with no second widget to place.
--
-- Two things can produce that english title: this script's own worker, and
-- the chat translator, which has the same model loaded and translates the
-- title too when it runs on its own. This script owns the property either
-- way, so there is exactly one writer; the chat side only publishes a string
-- and never touches the video. The subtitle worker wins when both have one,
-- which costs nothing, since both translate the same line with the same model.
--
-- The option is set for this file alone, so mpv puts back what was there when the
-- file ends. Set for good, the title of one video would stay on the next, since
-- mpv's ytdl hook names a video only while the option is empty.
--
-- Switched off in the middle of a file, the title it had before is written over
-- it: mpv keeps showing the last forced one when the option is merely emptied.
--
-- `open` is true from file-loaded until the file is closed. Outside of that
-- nothing is set: the title still known then is the one of the file before.
local title = { open = false, applied = false, shown = nil, original = nil }

local function force_title(text)
    mp.set_property("file-local-options/force-media-title", text)
end

-- The english title to show right now, or nil when there is none.
local function want_title()
    if not o.translate_title then return nil end
    if job and type(job.title_en) == "string" and job.title_en ~= "" then
        return job.title_en
    end
    local c = mp.get_property_native("user-data/chat_translate")
    if type(c) == "table" and type(c.title_en) == "string" and c.title_en ~= "" then
        return c.title_en
    end
    return nil
end

local function refresh_title()
    if not title.open then return end
    local en = want_title()
    if en then
        if not title.applied then
            title.original = mp.get_property("media-title") or ""
            title.applied = true
            mp.osd_message("Title: " .. en, 4)
        end
        if title.shown ~= en then
            force_title(en)
            title.shown = en
        end
    elseif title.applied then
        force_title(title.original or "")
        title.applied, title.shown = false, nil
    end
end

local function stop(quiet)
    if timer then timer:kill() timer = nil end
    if job then
        if job.handle then spawn.kill(job.handle) end
        os.remove(WORKER_ERR)

        -- Drop the cached audio once the video has been watched through. This
        -- has to happen here rather than in the worker: the worker is aborted
        -- rather than asked to stop, so no shutdown code of its own is
        -- guaranteed to run, and the position file it would have read is
        -- removed immediately below. At end-file the position property is
        -- already gone, which is why the last polled value is kept.
        local pos = mp.get_property_number("time-pos") or job.last_pos or 0
        local dur = mp.get_property_number("duration") or job.duration or 0
        if dur > 0 and pos >= dur - o.watched_slack then
            if os.remove(job.srt .. ".audio") then
                msg.info("watched to the end, dropped the cached audio")
            end
        end
        os.remove(job.pos)
        local sid = our_sid()
        if sid then mp.commandv("sub-remove", sid) end
        job = nil
        if not quiet then mp.osd_message("Translation off", 2) end
        -- After job is cleared, so the chat translator's title takes over if
        -- that is still running, and the original comes back if it is not.
        refresh_title()
    end
    publish()
end

-- Pick up the cues the worker has written.
local function take_lines()
    local info = utils.file_info(job.srt)
    if not info or info.size == 0 then return end

    if not job.added then
        mp.commandv("sub-add", job.srt, "select", "Japanese to English", "eng")
        job.added = true
        job.size = info.size
        job.last_reload = mp.get_time()
        mp.osd_message("English subtitles on", 2)
        return
    end

    if info.size == job.size then return end     -- nothing new on disk

    -- Only touch OUR track. If a different subtitle track is selected,
    -- sub-reload would reload that one instead.
    local sid = our_sid()
    if not sid or mp.get_property_number("sid") ~= sid then return end

    local now = mp.get_time()
    if now - job.last_reload < o.reload_interval then return end

    -- Reload in a gap between cues; a reload blanks the displayed cue for a
    -- few milliseconds and this makes that unobservable. Do not wait forever.
    local showing = (mp.get_property("sub-text") or "") ~= ""
    job.waiting = job.waiting or now
    if showing and (now - job.waiting) < o.reload_defer_max then return end

    mp.commandv("sub-reload")
    job.size = info.size
    job.last_reload = now
    job.waiting = nil
end

-- End the work and leave the finished lines on screen. False when there are
-- none yet.
local function halt()
    if job.handle then spawn.kill(job.handle) end
    os.remove(WORKER_ERR)
    os.remove(job.pos)
    take_lines()
    if not job.added then return false end
    -- What was written since the last reload comes in without the usual wait.
    job.state, job.last_reload = "stopped", -math.huge
    publish()
    return true
end

-- Publish the playback position for the worker, and pick up new cues. Goes on
-- once the work is stopped: stop() wants the last position, and lines written
-- while another subtitle track was selected are still to be loaded.
local function poll()
    if not job then return end

    local pos = mp.get_property_number("time-pos")
    if pos then job.last_pos = pos end
    if job.state == "stopped" then
        take_lines()
        return
    end
    if pos then
        local f = io.open(job.pos .. ".tmp", "w")
        if f then
            f:write(string.format("%.3f", pos))
            f:close()
            os.rename(job.pos .. ".tmp", job.pos)
        end
    end

    -- status is advisory only; the subtitle file is the real output
    local raw = read_file(job.srt .. ".status")
    if raw then
        local ok, st = pcall(utils.parse_json, raw)
        if ok and type(st) == "table" then
            if st.state == "failed" and not job.reported then
                job.reported = true
                msg.error("translate worker failed: " .. tostring(st.error))
                local kept = halt()
                if not kept then stop(true) end
                mp.osd_message("Translation failed: " .. tostring(st.error) ..
                               (kept and "\nThe finished lines stay." or ""), 6)
                return
            end
            job.cues = tonumber(st.cues) or job.cues
            job.state = st.state or job.state
            job.covered = tonumber(st.covered) or job.covered
            job.duration = tonumber(st.duration) or job.duration
            job.download_pct = tonumber(st.download_pct) or job.download_pct
            job.ahead = tonumber(st.ahead) or job.ahead
            job.title = st.title or job.title
            if type(st.title_en) == "string" and st.title_en ~= "" then
                job.title_en = st.title_en
                refresh_title()
            end
        end
    end

    publish()

    take_lines()
end

local function start()
    local url = mp.get_property("path")
    local id  = video.youtube_id(url)
    if not id then
        mp.osd_message("Translation works on YouTube videos only", 3)
        return
    end

    spawn.wait({ "mkdir", "-p", STATE_DIR })

    -- The id alone, so the same video opened directly and out of a playlist
    -- share one set of files.
    local slug = ("yt:" .. id):gsub("[^%w]", "_")
    job = {
        srt = STATE_DIR .. "/" .. slug .. ".srt",
        pos = STATE_DIR .. "/" .. slug .. ".pos",
        added = false, size = -1, cues = 0, state = "starting",
        covered = 0, duration = 0, download_pct = 0,
        last_reload = 0,
    }

    -- Seed the position immediately so the worker starts near the playback
    -- point rather than at the beginning of a long video.
    local pos = mp.get_property_number("time-pos") or 0
    local f = io.open(job.pos, "w")
    if f then f:write(string.format("%.3f", pos)) f:close() end

    -- The status of the run before. If that one failed, poll() would take it
    -- for this one's until the worker writes its own.
    os.remove(job.srt .. ".status")

    local args = { spawn.helper("mpv-translate-source"), url,
                   "--out", job.srt,
                   "--pos-file", job.pos,
                   "--parent-pid", tostring(utils.getpid()),
                   "--asr-model", o.asr_model,
                   "--mt-model", o.mt_model,
                   "--device", o.device,
                   "--beam-size", tostring(o.beam_size),
                   "--lookahead", tostring(o.lookahead),
                   "--rewind", tostring(o.rewind),
                   "--chunk", tostring(o.chunk),
                   "--min-clip", tostring(o.min_clip),
                   "--clip-back", tostring(o.clip_back),
                   "--vad", o.vad and "1" or "0",
                   "--audio-cache-mb", tostring(o.audio_cache_mb),
                   "--merge", o.merge and "1" or "0",
                   "--merge-gap", tostring(o.merge_gap),
                   "--split-cues", o.split_cues and "1" or "0",
                   "--max-cue", tostring(o.max_cue),
                   "--min-cue", tostring(o.min_cue),
                   "--emit-after", tostring(o.emit_after),
                   "--fill", tostring(o.fill),
                   "--audio-cache-days", tostring(o.audio_cache_days),
                   "--duty", tostring(o.duty),
                   "--translate-title", o.translate_title and "1" or "0",
                   "--min-chars", tostring(o.min_chars) }
    if o.glossary ~= "" then
        table.insert(args, "--glossary")
        table.insert(args, o.glossary)
    end
    table.insert(args, "--latin-threshold")
    -- 2 is a share no line can reach, so nothing is suppressed
    table.insert(args, o.filter_english == "off" and "2" or tostring(o.latin_threshold))

    msg.info("starting translate worker for " .. id)
    mp.osd_message("Preparing English subtitles...", 3)

    -- Its last line says why it stopped, when it did not stop by itself.
    job.handle = spawn.start(args, { stderr = WORKER_ERR, done = function(code)
        local stderr = spawn.last_line(WORKER_ERR)
        if code == 0 then
            msg.info("translate worker finished")
            return
        end
        msg.error("translate worker failed: status " .. code .. " " .. stderr)
        mp.osd_message("Translation failed: " ..
                       (stderr ~= "" and stderr or "status " .. code), 6)
    end })
    if not job.handle then
        stop(true)
        mp.osd_message("Translation did not start", 6)
        return
    end

    publish()
    timer = mp.add_periodic_timer(o.poll, poll)
end

-- start -> stopped, the finished lines stay -> off. A video that is translated to
-- its end has nothing left to stop and goes straight to off.
local function press(chat_too)
    with_chat = chat_too
    if not job then
        if eligible == false then
            mp.osd_message("This video is not marked as Japanese. Starting anyway.", 3)
        end
        start()
    elseif job.state == "stopped" or job.state == "done" or not halt() then
        stop(false)
    else
        mp.osd_message("Translation stopped, the finished lines stay.\n" ..
                       "Press again to remove them.", 4)
    end
end

--------------------------------------------------------------------- events

mp.register_event("file-loaded", function()
    title = { open = true, applied = false }
    probe_file()
end)

-- A hook, because mpv waits for it: an event could still be on its way here
-- while the next file already opens. mpv takes the title back by itself.
mp.add_hook("on_unload", 50, function() title.open = false end)

-- The chat translator publishes a title of its own when it runs without
-- subtitles. One way read, exactly like the sheet reads this script.
mp.observe_property("user-data/chat_translate", "native", refresh_title)

mp.register_event("end-file", function() stop(true) end)
mp.register_event("shutdown", function() stop(true) end)

mp.add_key_binding(nil, "toggle", function() press(true) end)
mp.add_key_binding(nil, "toggle-video", function() press(false) end)
