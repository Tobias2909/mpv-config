# mpv config

My everyday video player for local files, YouTube and Twitch. A click on "Play in mpv" in the
browser sends the video to one running player, which upscales it with a neural network shader
on the GPU, shows live chat next to or over the picture, and can turn Japanese speech into
English subtitles without anything leaving the machine.

In my setup most videos come from [Weave](https://github.com/Tobias2909/Weave), my YouTube and
Twitch client, which sends them through the same ff2mpv wrapper as the browser and marks them
watched by listening to the player, and everything here works the same without it.

It is tuned for one RTX 4080 SUPER and one 4K television, so take the scripts and ignore the
tuning.

![Player, chat beside the video, chat over the video and the key cheat sheet](docs/screenshots/overview.jpg)

## Features

* **AI upscaling** with ArtCNN. A heavy model by default, switched to a light one above 85
  megapixels per second so 1080p60 never drops frames
* **Browser handoff** through ff2mpv. A click swaps the video in the running player or starts a
  new one
* **YouTube links cleaned** so resume always finds a video again, whole playlists expanded,
  radio mixes cut at 50 entries
* **Twitch through streamlink** with the ttvlol plugin, so stitched in ads are gone, titled with
  channel, stream title and category
* **Live chat** from Twitch and YouTube, also replayed in step with a YouTube recording. Shown
  beside the video or in a box that you drag, size and lock with the mouse (F10). When a chat
  cannot be loaded, it says why and F10 tries again
* **Chat and subtitles per video**. Each one comes back the way it was left, off and hidden
  included, with the chat layout and the subtitle language picked for it
* **Real emotes** from Twitch, 7TV, BTTV, FFZ and YouTube, animated
* **Japanese to English subtitles** recognised and translated locally on the GPU, ahead of the
  playback position (F12 with the chat, Alt+F12 without). Pressed again it stops and keeps the
  finished lines, and once more removes them
* **Japanese chat in English** while it scrolls (Shift+F12). Video titles are translated too
* **SponsorBlock** skips sponsors, self promotion and intros and marks every other segment on the
  seek bar. The server never learns which video is playing
* **Even loudness** for every video. A YouTube video is measured ahead before its first sound, the
  next one in a queue while the one before it still plays, a stream while it plays, and the volume
  keys set one level for all of them
* **Queue mode** (F9) makes browser clicks stack up into a looping playlist instead of
  replacing the video
* **Several points of view** of one gaming session in one window, lined up by the voice chat
  they share and played under one seek bar. In POV mode (Shift+F9) a click adds a view instead
  of replacing the video. A view that was cut afterwards or had a sponsor read put in stays in
  step past it. Drag a view onto another to swap them, 1 to 9 make one big, p puts one over
  the whole screen with the others in boxes that move and size like the chat box, and Ctrl+1
  to 9 move one to a second screen in a player of its own that stays in step. When the computer
  is too busy for all views, playback slows down a little so sound and picture stay together,
  says so in the top right corner, and comes back to normal speed once there is room again.
  Closing the player remembers the spot in every view, so each one opened alone later goes on
  from the same moment
* **Key cheat sheet** on h, read from `input.conf`, showing which shader is really active
* **YouTube Premium** enhanced bitrate, with cookies read live from the browser profile so the
  login never expires, and watched videos land in the YouTube history
* **Instant seek bar previews** in the ModernZ controller, made ahead of time from the
  cache and from YouTube storyboards, so hovering never waits for a download
* Videos under ten minutes always start from the beginning
* A failed `yt-dlp` load is explained on screen instead of closing the player
* A picture that stops because a server sends damaged video data goes on behind the damaged
  piece by itself
* Debanding, `gpu-next` on Vulkan and HDR passthrough

## Install

Needs `mpv`, `yt-dlp`, `ffmpeg`, `curl`, `socat`, `jq`, `python3` with `numpy`, `streamlink` with
`streamlink-ttvlol`, `ff2mpv-rust` and the ff2mpv extension for
[Firefox](https://addons.mozilla.org/firefox/addon/ff2mpv/) or
[Chrome](https://chromewebstore.google.com/detail/ff2mpv/ephjcajbkgplkjmelpglennepbpmdpjg).

```
git clone https://github.com/Tobias2909/mpv-config ~/mpv-config
ln -s ~/mpv-config/mpv ~/.config/mpv
ln -s ~/mpv-config/bin/* ~/.local/bin/
ln -s ~/mpv-config/config/ff2mpv-rust.json ~/.config/ff2mpv-rust.json
```

Then

1. Put the six files from the `GLSL` folder of [ArtCNN](https://github.com/Artoriuz/ArtCNN)
   into `mpv/shaders/`.
2. Get [ModernZ](https://github.com/Samillion/ModernZ) 0.3.3. Put `modernz.lua` into
   `mpv/scripts/`, its icon font into `mpv/fonts/` and `modernz-locale.json` into
   `mpv/script-opts/`, then apply the patch.
   ```
   patch -p1 -d ~/mpv-config/mpv/scripts < ~/mpv-config/vendor/modernz.patch
   ```
3. Point the cookie link at the profile of the Firefox based browser you are logged in with.
   ```
   ln -sfn "/path/to/your/firefox/profile" ~/.config/mpv/browser-profile
   ```
4. Change the lines that name my machine. The cookie path has to stay absolute because
   `yt-dlp` does not expand a tilde.
   ```
   mpv/mpv.conf                 ytdl-raw-options, screen-name, fs-screen-name
   mpv/scripts/pov_sync.lua     screen
   config/ff2mpv-rust.json      player_command
   ```
5. On a weaker GPU lower `85000000` in `mpv/mpv.conf` and `PIXEL_RATE_LIMIT` in
   `mpv/scripts/keyhelp.lua`.
6. Optional, for the Japanese features. Run `bin/mpv-translate-setup` once. It downloads about
   7 GB into `~/.local/share/mpv-translate` and the model cache.

## License

MIT, see `LICENSE`. ArtCNN (MIT) and ModernZ (LGPL 2.1) are not included, ModernZ only as a
patch against its source. Segment data comes from the SponsorBlock project.
