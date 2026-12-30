-- seek_preview.lua
-- Seek bar preview pictures for the patched ModernZ, made ahead of time so a
-- hover only ever shows a picture that already exists.
--
-- WHY NOT THUMBFAST. thumbfast runs a second mpv that cannot see this
-- player's cache, so it downloads the stream again for every hover, and for
-- YouTube it opens the stream the main player picked, 4K AV1 included. Its
-- first answer is the nearest keyframe (about 0.3 s), but once the mouse rests
-- it seeks to the exact frame, which decodes every frame from that keyframe on
-- the CPU. Measured on a 4K AV1 60 fps video that took 3.1 to 5.5 s per
-- picture, and it happened on parts that were already in the cache.
--
-- WHERE THE PICTURES COME FROM
--
--   1. The demuxer cache. `dump-cache a b file` copies a slice of the cache to
--      a file without touching the network, and ffmpeg decodes only its
--      keyframes. A slice starts at the last keyframe at or before a and ends
--      just before the first keyframe after b, with its timestamps rebased to
--      zero. So each slice starts where the previous one's last keyframe was,
--      and that keyframe, whose time is known, anchors the next slice. A chain
--      that starts at the beginning of a cached range is anchored by the
--      range start. Measured against the keyframes of a whole dump, chained
--      times were within 7 ms. A 5 s slice of 4K AV1 is about 35 MB and took
--      8 to 26 ms to dump, and 30 dumps in 30 s cost no dropped or delayed
--      frame. Decoding the 28 keyframes of two minutes took 0.26 s of CPU.
--   2. YouTube storyboards, for what is not cached yet. They are the small
--      picture sheets youtube.com uses for its own seek bar, listed in the
--      yt-dlp JSON that ytdl_hook already fetched, so they cost no extra
--      yt-dlp call. One picture every 1 to 2 s on short videos, about 5 s at
--      ten minutes and 10 s on long ones.
--
-- A keyframe picture is shown from its keyframe until the next one, 1 to 5 s
-- apart on average. Exact frames would mean decoding from the keyframe to the
-- hover point, which is the slow step above, so previews snap to keyframes.
--
-- Everything lives in $XDG_RUNTIME_DIR, which is RAM, never on a drive. A
-- 480x270 picture is 518 KB, so a ten minute video holds about 110 MB of
-- keyframe pictures, and ram_mb caps a long one by keeping fewer of them.
-- Storyboard pictures stay at YouTube's 320x180 and are stretched on screen,
-- 230 KB each. A stream of ten hours has 3600 of them, 830 MB, so they are made
-- smaller when they would pass a quarter of ram_mb on top of it. The folder of a file is removed when the file ends, and
-- folders left by a player that crashed are removed when the next one starts.
--
-- HDR sources are tone mapped, since a PQ picture converted straight to RGB
-- looks grey and washed out.
--
-- LIVE STREAMS. A live stream is not seekable except inside the cache, and
-- its duration grows as it plays, so the duration is followed instead of read
-- once. Pictures behind the cache start are dropped, since that part can no
-- longer be reached. There is no length to spread ram_mb over, so every
-- keyframe is kept at first (2 s apart on Twitch), and each time the pictures
-- pass ram_mb every other one is dropped and the spacing doubles. With 3 GiB
-- of cache each way a 0.62 MB/s stream holds 2.9 h, which ends at one
-- picture per 8 s with 1024 MB.
--
-- ModernZ asks with `script-message-to seek_preview thumb <sec> <x> <y>` and
-- `clear`, and listens for `seek_preview-info`, which is thumbfast's protocol
-- under this script's name. Overlay id 42 is this script's, chat_overlay.lua
-- keeps its emotes off it.

local mp      = require 'mp'
local msg     = require 'mp.msg'
local utils   = require 'mp.utils'
local options = require 'mp.options'
-- mpv's `subprocess` forks the whole player, which stalls playback for about
-- 100 ms once the cache holds gigabytes, so ffmpeg and curl start through
-- posix_spawn instead, see script-modules/spawn.lua
package.path = mp.command_native({ "expand-path", "~~/script-modules/?.lua" })
               .. ";" .. package.path
local spawn   = require 'spawn'
local video   = require 'video'

local o = {
    max_width  = 480,
    max_height = 480,
    -- a dump stalls the playback thread for as long as it writes, so slices
    -- are cut to about this many megabytes (13 ms median for 35 MB)
    slice_mb   = 24,
    -- keyframe pictures of one video stay under this, a long file then keeps
    -- fewer of them rather than filling the RAM folder
    ram_mb     = 1024,
}
options.read_options(o, "seek_preview")

local OVERLAY_ID = 42
local BASE = (os.getenv("XDG_RUNTIME_DIR") or "/tmp") .. "/mpv-seek-preview"
local PID_DIR = BASE .. "/" .. utils.getpid()

-- Slices are cut by size, so a low bitrate stream gets long ones. These bound
-- them in seconds.
local SLICE_MIN, SLICE_MAX = 4, 90
-- YouTube keyframes measured 7 s apart at most. A picture past the last
-- keyframe of a chain is only trusted this far.
local MAX_GOP = 10
-- How often the cache is looked at: while there is more to cut, and otherwise.
-- A slice takes at least SLICE_MIN of new cache.
local PUMP, PUMP_IDLE = 0.1, 0.5

local gen = 0           -- bumped per file, a late answer for an old file is dropped
local dir = nil         -- this file's folder, nil while previews are off
local W, H = 0, 0
local tonemap = false
local duration = nil
local live = false      -- seekable only inside the cache
local growing = false   -- the duration grew while playing, a stream still being recorded
local first_duration = nil
local live_gap = 1      -- spacing of a live stream's pictures in seconds
local pics = {}         -- keyframe pictures, sorted by t: { t, file, off }
local chains = {}       -- stretches whose keyframes are all known: { a, b, limit, last_b, final }
local board = nil       -- storyboard: { file, interval, count, w, h }
local busy = false      -- a slice is being dumped or decoded
local failures = 0
local slice_n = 0
local jobs = {}         -- running async commands, aborted when the file ends
local kids = {}         -- running helper programs, killed when the file ends
local kid_n = 0
local hover = nil       -- last thumb request: { t, x, y }
local shown = nil       -- what is on screen, so a repeated request costs nothing
local pump_timer = nil
local pump_next = 0     -- nothing to cut before this time
local loaded = false    -- file-loaded has fired for the current file

local function run(cmd, cb)
    local id
    id = mp.command_native_async(cmd, function(ok, res, err)
        jobs[id] = nil
        if cb then cb(ok, res, err) end
    end)
    jobs[id] = true
    return id
end

-- Runs a helper program and waits for it, returns its exit code.
local function sh(args)
    return spawn.wait(args)
end

-- Starts a helper program. done(status, stderr) gets its exit code, -1 if it
-- did not start, and what it wrote to stderr.
local function launch(args, done)
    kid_n = kid_n + 1
    local err = ("%s/stderr%d.txt"):format(dir, kid_n)
    local h
    h = spawn.start(args, { stderr = err, done = function(status)
        kids[h] = nil
        local f = io.open(err, "rb")
        local text = f and f:read("*a") or ""
        if f then f:close() end
        os.remove(err)
        done(status, text)
    end })
    if h then kids[h] = true else done(-1, "") end
end

local function publish(disabled)
    mp.commandv("script-message", "seek_preview-info", utils.format_json({
        width = W, height = H, disabled = disabled, available = true }))
end

-- newest picture at or before t, by index
local function find(t)
    local lo, hi, best = 1, #pics, nil
    while lo <= hi do
        local mid = math.floor((lo + hi) / 2)
        if pics[mid].t <= t then best, lo = mid, mid + 1 else hi = mid - 1 end
    end
    return best
end

local function chain_at(t)
    for _, c in ipairs(chains) do
        if t >= c.a - 0.05 and t <= c.limit then return c end
    end
end

local function lookup(t)
    local i, c = find(t), chain_at(t)
    if i and c and pics[i].t >= c.a - 0.05 then return pics[i] end
    if board and board.count > 0 then
        local n = math.min(math.max(math.floor(t / board.interval), 0), board.count - 1)
        return { file = board.file, off = n * board.w * board.h * 4, w = board.w, h = board.h }
    end
end

local function draw()
    if not hover or not dir then return end
    local p = lookup(hover.t)
    if not p then
        if shown then
            mp.command_native_async({ "overlay-remove", OVERLAY_ID }, function() end)
            shown = nil
        end
        return
    end
    local key = p.file .. ":" .. p.off .. ":" .. hover.x .. ":" .. hover.y
    if key == shown then return end
    shown = key
    -- a storyboard picture is stored at its own smaller size and stretched
    -- here, which is the same picture for less than half the RAM
    local w, h = p.w or W, p.h or H
    mp.command_native_async({ "overlay-add", OVERLAY_ID, hover.x, hover.y, p.file, p.off,
                              "bgra", w, h, 4 * w, W, H }, function() end)
end

---------------------------------------------------------------- cache slices

local function add_picture(t, min_gap)
    local i = find(t)
    if i and t - pics[i].t < min_gap then return end
    if pics[(i or 0) + 1] and pics[(i or 0) + 1].t - t < min_gap then return end
    local p = { t = t }
    table.insert(pics, (i or 0) + 1, p)
    return p
end

local function forget(list)
    local gone = {}
    for _, p in ipairs(list) do gone[p] = true end
    local j = 0
    for i = 1, #pics do
        if not gone[pics[i]] then j = j + 1; pics[j] = pics[i] end
    end
    for i = #pics, j + 1, -1 do pics[i] = nil end
end

-- Copies the kept pictures out of the decoder's output into a file of their
-- own. ram_mb only bounds the RAM if a skipped picture is really gone, and
-- every chained slice repeats its anchor keyframe, which is always skipped.
local function store(raw, kept, size)
    if #kept == 0 then return true end
    slice_n = slice_n + 1
    local file = ("%s/k%05d.bgra"):format(dir, slice_n)
    local src = io.open(raw, "rb")
    local dst = src and io.open(file, "wb")
    local ok = dst ~= nil
    for i, p in ipairs(kept) do
        if not ok then break end
        src:seek("set", p.src)
        local data = src:read(size)
        ok = data ~= nil and #data == size and dst:write(data) ~= nil
        p.file, p.off, p.src = file, (i - 1) * size, nil
    end
    if src then src:close() end
    if dst then ok = dst:close() and ok end
    if not ok then os.remove(file) end
    return ok
end

-- Drops pictures from pics and removes every file none of the rest uses.
local function drop(gone)
    local before, used, n, j = {}, {}, #pics, 0
    for i = 1, n do
        local p = pics[i]
        before[p.file] = true
        if not gone[p] then j = j + 1; pics[j] = p; used[p.file] = true end
    end
    for i = n, j + 1, -1 do pics[i] = nil end
    for file in pairs(before) do
        if not used[file] then os.remove(file) end
    end
end

-- A live stream cannot seek behind its cache, so the pictures there go. The
-- newest one at or before the cache start still shows that point and stays.
local function prune(state)
    local from
    for _, r in ipairs(state["seekable-ranges"] or {}) do
        if not from or r.start < from then from = r.start end
    end
    if not from or not (pics[2] and pics[2].t <= from) then return end
    local gone, i = {}, 1
    while pics[i + 1] and pics[i + 1].t <= from do gone[pics[i]] = true; i = i + 1 end
    drop(gone)
    msg.debug(("cache starts at %.1f, %d pictures left"):format(from, #pics))
end

-- Doubles a live stream's spacing and keeps only the pictures that fit it.
-- A file that lost some is rewritten with the rest, so its RAM really comes
-- back. Keyframes are not evenly spaced, so a gap counts from 90 % of it.
local function thin()
    live_gap = live_gap * 2
    local keep, last, files, order = {}, nil, {}, {}
    for _, p in ipairs(pics) do
        local f = files[p.file]
        if not f then
            f = { all = 0, kept = {} }
            files[p.file], order[#order + 1] = f, p.file
        end
        f.all = f.all + 1
        if not last or p.t - last >= live_gap * 0.9 then
            keep[p], last = true, p.t
            f.kept[#f.kept + 1] = p
        end
    end
    for _, file in ipairs(order) do
        local f = files[file]
        if #f.kept < f.all then
            for _, p in ipairs(f.kept) do p.src = p.off end
            if not store(file, f.kept, W * H * 4) then
                for _, p in ipairs(f.kept) do keep[p] = nil end
            end
        end
    end
    -- a dropped picture still names its old file, so drop() removes that
    -- file once the kept ones have moved out of it
    local gone = {}
    for _, p in ipairs(pics) do
        if not keep[p] then gone[p] = true end
    end
    drop(gone)
    msg.debug(("one picture per %d s, %d pictures"):format(live_gap, #pics))
end

local function merge_chains()
    table.sort(chains, function(x, y) return x.a < y.a end)
    local i = 1
    while chains[i + 1] do
        local c, n = chains[i], chains[i + 1]
        if n.a <= c.b + 0.05 then
            if n.b > c.b then c.b, c.limit, c.last_b, c.final = n.b, n.limit, n.last_b, n.final end
            table.remove(chains, i + 1)
        else
            i = i + 1
        end
    end
end

-- The chain that can be continued from t: it covers t and its last keyframe
-- is still at or after t, so that keyframe is still in the cache.
local function covering(t)
    local best
    for _, c in ipairs(chains) do
        if c.a - 0.05 <= t and c.b >= t - 0.01 and (not best or c.b > best.b) then best = c end
    end
    return best
end

-- The next slice to cut: the range holding the playhead first, then the
-- others by distance. Inside a range, continue the chain that covers its
-- start, or start one at the range start.
local function next_slice(state)
    local ranges = state["seekable-ranges"]
    if not ranges or #ranges == 0 then return end
    local cached = 0
    for _, r in ipairs(ranges) do cached = cached + (r["end"] - r.start) end
    local rate = (state["total-bytes"] or 0) / math.max(cached, 1)
    local span = math.min(math.max(o.slice_mb * 1e6 / math.max(rate, 1), SLICE_MIN), SLICE_MAX)

    local pos = mp.get_property_number("time-pos", 0)
    local order = {}
    for _, r in ipairs(ranges) do order[#order + 1] = r end
    local function dist(r)
        return (pos < r.start and r.start - pos) or (pos > r["end"] and pos - r["end"]) or 0
    end
    table.sort(order, function(x, y) return dist(x) < dist(y) end)

    for _, r in ipairs(order) do
        local r_end = r["end"]
        local at_end = duration and r_end >= duration - 0.5
        -- A live stream's duration is its cache end, and a stream that is
        -- still being recorded (Twitch from the stream start) grows its
        -- duration as it plays. For both the end only counts once the stream
        -- has ended and the reader got there. Until then the end moves one
        -- 2 s segment at a time, with a full cache too, and each move would
        -- cut a slice holding one new keyframe at most.
        if live or growing then at_end = at_end and state.eof end
        -- at the range start itself, a chain of one keyframe ends right there
        -- and must still be found, else its first slice is cut forever
        local c = covering(r.start)
        -- walk along chains that meet, to the last keyframe known in this range
        while c do
            local nxt = covering(c.b + 0.05)
            if not nxt or nxt.b <= c.b then break end
            c = nxt
        end
        if c then
            -- A slice ends just before the first keyframe after its end, so
            -- one cut at the cache front would find nothing new. While the
            -- range grows only whole spans are cut, and a span that held no
            -- keyframe after the anchor is retried longer.
            --
            -- A known keyframe time can be a few ms early, as on Twitch, and
            -- a slice cut from just after an early one starts a whole
            -- keyframe before it, which puts every picture of that slice one
            -- keyframe late. 50 ms past it is safe.
            local b = c.b + span
            if c.last_b and c.last_b >= b then b = c.last_b + span end
            if at_end and not c.final and c.b < r_end - 0.1 then
                return { chain = c, a = c.b + 0.05, b = math.min(b, r_end),
                         range_end = r_end, at_end = true }
            elseif not at_end and b <= r_end then
                return { chain = c, a = c.b + 0.05, b = b, range_end = r_end }
            end
        elseif r_end - r.start >= span or at_end then
            -- a range starts with a keyframe, so the slice starts there too
            return { a = r.start + 0.05, b = math.min(r.start + span, r_end),
                     origin = r.start, range_end = r_end, at_end = at_end }
        end
    end
end

local function filters()
    local scale = ("scale=%d:%d:flags=bilinear"):format(W, H)
    if not tonemap then return scale .. ",format=bgra,showinfo" end
    -- scaled first, so the tone mapping only ever touches preview sized pictures
    return scale .. ",zscale=t=linear:npl=203,format=gbrpf32le,zscale=p=bt709,"
                 .. "tonemap=tonemap=hable:desat=0,zscale=t=bt709:m=bt709:r=tv,"
                 .. "format=bgra,showinfo"
end

-- Five failed slices in a row end the slicing for this file, and the seek
-- bar then shows an empty box wherever no storyboard covers it. That is
-- said once, with the last reason, since a slicing that never works leaves
-- nothing else to see. A dump with no video in it gives 0 pictures and
-- 0 times, which all_formats=yes in the ytdl hook causes, see
-- script-opts/ytdl_hook.conf.
local function failed(why)
    failures = failures + 1
    msg.verbose(why)
    if failures == 5 then
        msg.warn("no previews from the cache for this file, 5 slices in a row failed, the last: " .. why)
    end
end

local function decoded(job, my_gen, raw, res)
    if my_gen ~= gen then return end
    local times = {}
    for t in (res.stderr or ""):gmatch("pts_time:%s*([%-%d%.]+)") do times[#times + 1] = tonumber(t) end
    local size = W * H * 4
    local info = utils.file_info(raw)
    local n = info and math.floor(info.size / size) or 0
    -- the frame count comes from both sides, a mismatch means the slice
    -- cannot be mapped to video time and its pictures would be wrong
    local reached = job.b >= job.range_end - 0.01
    if res.status ~= 0 or n == 0 or n ~= #times then
        failed(("slice %.1f to %.1f gave %d pictures and %d times, ffmpeg exit %s")
               :format(job.a, job.b, n, #times, tostring(res.status)))
        if job.chain then job.chain.last_b = job.b end
        return
    end
    -- A chained slice starts at the anchor keyframe, whose time is known. The
    -- first slice of a range has its timestamps rebased to the range start.
    local offset = job.chain and (job.chain.b - times[1]) or job.origin
    local most = o.ram_mb * 1e6 / size
    local min_gap = live and live_gap * 0.9 or math.max(1, (duration or 0) / most)
    local kept = {}
    for k, t in ipairs(times) do
        local p = add_picture(offset + t, min_gap)
        if p then p.src = (k - 1) * size; kept[#kept + 1] = p end
    end
    if not store(raw, kept, size) then
        forget(kept)
        failed("could not store the pictures of a slice")
        if job.chain then job.chain.last_b = job.b end
        return
    end
    local last = offset + times[#times]
    local c = job.chain
    if not c then
        c = { a = offset + times[1] }
        chains[#chains + 1] = c
    end
    c.last_b = (last <= (c.b or -1) + 0.01) and job.b or nil
    c.b = last
    c.limit = job.at_end and reached and duration or math.min(job.range_end, last + MAX_GOP)
    c.final = job.at_end and reached
    msg.debug(("slice %.1f to %.1f: %d keyframes, chain %.1f to %.1f, %d pictures")
              :format(job.a, job.b, #times, c.a, c.b, #pics))
    merge_chains()
    while live and #pics > most and #pics > 1 do thin() end
    failures = 0
    draw()
end

local function cut(job)
    busy = true
    local my_gen = gen
    local slice = dir .. "/slice.mkv"
    local raw = dir .. "/slice.bgra"
    run({ "dump-cache", ("%.3f"):format(job.a), ("%.3f"):format(job.b), slice }, function(ok, _, err)
        if my_gen ~= gen then return end
        if not ok then
            failed(("dump-cache %.1f to %.1f failed: %s"):format(job.a, job.b, tostring(err)))
            busy = false
            if job.chain then job.chain.last_b = job.b end
            return
        end
        launch({ "nice", "-n", "10", "ffmpeg", "-nostdin", "-hide_banner", "-loglevel", "info",
                 "-threads", "2", "-skip_frame", "nokey", "-i", slice, "-map", "0:v:0",
                 "-vf", filters(), "-fps_mode", "passthrough",
                 "-f", "rawvideo", "-pix_fmt", "bgra", "-y", raw },
            function(status, stderr)
                if my_gen ~= gen then return end
                busy = false
                decoded(job, my_gen, raw, { status = status, stderr = stderr })
                os.remove(slice)
                os.remove(raw)
            end)
    end)
end

local function pump()
    if busy or not dir or W == 0 or failures >= 5 or mp.get_time() < pump_next then return end
    local state = mp.get_property_native("demuxer-cache-state")
    if not state then return end
    if live then prune(state) end
    local job = next_slice(state)
    if job then cut(job) else pump_next = mp.get_time() + PUMP_IDLE end
end

---------------------------------------------------------------- storyboards

local function storyboard()
    local json = video.answer()
    if not json or json.extractor_key ~= "Youtube" then return end
    local pick
    for _, f in ipairs(json.formats or {}) do
        if f.format_note == "storyboard" and f.fragments and f.fps and f.columns and f.rows then
            -- the smallest sheet still at least as wide as a picture, else the largest
            if not pick or (pick.width < W and f.width > pick.width)
               or (f.width >= W and f.width < pick.width) then
                pick = f
            end
        end
    end
    if not pick then return end
    local my_gen = gen
    local args = { "curl", "-sS", "--fail", "--max-time", "60", "--parallel", "--parallel-max", "8" }
    for k, frag in ipairs(pick.fragments) do
        args[#args + 1] = "-o"
        args[#args + 1] = ("%s/sb_%04d.jpg"):format(dir, k - 1)
        args[#args + 1] = frag.url
    end
    local out = dir .. "/storyboard.bgra"
    local total = math.max(1, math.ceil((duration or 0) * pick.fps))
    -- never stored larger than YouTube made it, the overlay stretches it
    local bw = math.min(W, pick.width, math.sqrt(o.ram_mb * 1e6 / 4 / 4 / total * W / H))
    bw = math.max(2, math.floor(bw / 2) * 2)
    local bh = math.max(2, math.floor(bw * H / W / 2 + 0.5) * 2)
    local sheets = {}
    for k = 1, #pick.fragments do sheets[k] = ("%s/sb_%04d.jpg"):format(dir, k - 1) end
    launch(args, function()
        if my_gen ~= gen then return end
        -- One ffmpeg per sheet. The sheets are named .jpg but arrive as WebP,
        -- and the last one is cut down to the pictures it holds, so a single
        -- run over all of them reinitialises its filters mid stream and
        -- aborts on timestamps that go backwards. Each sheet is padded to the
        -- full grid and cut into exactly columns x rows pictures, so picture n
        -- always sits at offset n. A sheet that failed to download ends the
        -- file there, since every later picture would shift.
        --
        -- The full grid is the first sheet's own size, and never less than
        -- yt-dlp's picture size times the grid. yt-dlp's size can be a pixel
        -- short: a 2:1 video listed 89x45 pictures on sheets 900 px wide with
        -- 10 in a row, and padding to 890 px failed on every sheet. The first
        -- sheet is a full one unless it is the only one. Its pictures were
        -- 45 px high, which 4:2:0 colour cannot be cut at, so the sheet
        -- turns into RGB before it is cut.
        local cmd = { "nice", "-n", "10", "sh", "-c",
            'out=$1; grid=$2; gw=$3; gh=$4; scale=$5; shift 5; : > "$out"; [ -s "$1" ] || exit 0; ' ..
            's=$(ffprobe -v error -select_streams v:0 -show_entries stream=width,height ' ..
            '-of csv=p=0:s=x "$1") || exit 1; ' ..
            '[ "${s%x*}" -gt "$gw" ] 2>/dev/null && gw=${s%x*}; ' ..
            '[ "${s#*x}" -gt "$gh" ] 2>/dev/null && gh=${s#*x}; ' ..
            'vf="format=bgra,pad=$gw:$gh:0:0:black,untile=$grid,$scale"; for f in "$@"; do [ -s "$f" ] || exit 0; ' ..
            'ffmpeg -nostdin -v error -i "$f" -vf "$vf" -f rawvideo -pix_fmt bgra - >> "$out" || exit 1; done',
            "sh", out, ("%dx%d"):format(pick.columns, pick.rows),
            tostring(pick.width * pick.columns), tostring(pick.height * pick.rows),
            ("scale=%d:%d:flags=lanczos,format=bgra"):format(bw, bh) }
        for _, s in ipairs(sheets) do cmd[#cmd + 1] = s end
        launch(cmd, function(status, stderr)
                if my_gen ~= gen then return end
                sh({ "sh", "-c", 'rm -f -- "$1"/sb_*.jpg', "sh", dir })
                -- only whole sheets count, a sheet that broke off would shift nothing
                -- before it but may be incomplete itself
                local info = utils.file_info(out)
                local per = pick.columns * pick.rows
                local done = info and math.floor(info.size / (bw * bh * 4) / per) * per or 0
                if status ~= 0 then
                    msg.warn("storyboard stopped early: " .. stderr)
                end
                if done == 0 then return end
                board = { file = out, interval = 1 / pick.fps, count = math.min(done, total),
                          w = bw, h = bh }
                msg.verbose(("storyboard %s, %d pictures, one per %.1f s")
                            :format(pick.format_id, board.count, board.interval))
                draw()
            end)
    end)
end

---------------------------------------------------------------- file life

local function remove_dir(d)
    if d then sh({ "rm", "-rf", "--", d }) end
end

local function stop()
    gen = gen + 1
    for id in pairs(jobs) do mp.abort_async_command(id) end
    for h in pairs(kids) do spawn.kill(h) end
    jobs, kids = {}, {}
    if pump_timer then pump_timer:kill() end
    if shown then mp.commandv("overlay-remove", OVERLAY_ID) end
    remove_dir(dir)
    dir, W, H, tonemap, duration, live, growing, live_gap = nil, 0, 0, false, nil, false, false, 1
    pics, chains, board, busy, failures, slice_n, shown = {}, {}, nil, false, 0, 0, nil
    pump_next = 0
    loaded = false
    publish(true)
end

-- Starts once the video size is known, which is after the first frame.
local function start()
    local params = mp.get_property_native("video-params")
    if dir or not loaded or not params or not params.dw or params.dw == 0 then return end
    local track = mp.get_property_native("current-tracks/video")
    duration = mp.get_property_number("duration")
    first_duration = duration
    if not track or track.image or track.albumart or not duration then return end
    local aspect = params.dw / params.dh
    if aspect >= o.max_width / o.max_height then
        W, H = o.max_width, math.floor(o.max_width / aspect / 2 + 0.5) * 2
    else
        W, H = math.floor(o.max_height * aspect / 2 + 0.5) * 2, o.max_height
    end
    tonemap = params.gamma == "pq" or params.gamma == "hlg"
    live = mp.get_property_native("seekable") == false
    dir = PID_DIR .. "/" .. gen
    if sh({ "mkdir", "-p", dir }) ~= 0 then dir = nil return end
    publish(false)
    -- a live stream's times start where playback started, not where the
    -- stream did, so no storyboard would line up
    if not live then storyboard() end
    if not pump_timer then
        pump_timer = mp.add_periodic_timer(PUMP, pump)
    else
        pump_timer:resume()
    end
end

-- folders of players that are gone, left behind by a crash
local function sweep()
    for _, pid in ipairs(utils.readdir(BASE, "dirs") or {}) do
        if not utils.file_info("/proc/" .. pid) or pid == tostring(utils.getpid()) then
            remove_dir(BASE .. "/" .. pid)
        end
    end
end

mp.register_script_message("thumb", function(t, x, y)
    t, x, y = tonumber(t), tonumber(x), tonumber(y)
    if not t or not x or not y then return end
    hover = { t = t, x = math.floor(x + 0.5), y = math.floor(y + 0.5) }
    draw()
end)

mp.register_script_message("clear", function()
    hover = nil
    if shown then
        mp.command_native_async({ "overlay-remove", OVERLAY_ID }, function() end)
        shown = nil
    end
end)

mp.register_event("start-file", stop)
mp.register_event("end-file", stop)
mp.register_event("shutdown", function()
    stop()
    remove_dir(PID_DIR)
end)
mp.register_event("file-loaded", function()
    loaded = true
    start()
end)
mp.observe_property("video-params", "native", start)
-- A live stream's duration grows while it plays. A chain that had reached the
-- old end is open again, else the previews would stop there.
mp.observe_property("duration", "number", function(_, d)
    if not dir then return start() end
    if not d then return end
    if first_duration and d > first_duration + 1 then growing = true end
    duration = d
    for _, c in ipairs(chains) do
        if c.final and d > c.limit + 0.5 then c.final = false end
    end
end)

sweep()
publish(true)
