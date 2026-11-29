# remoteplay-60fps

30 → 60 fps frame interpolation for PS5 Remote Play on macOS.

Many PS5 games run at 30 fps, and some (GTA 6) have no 60 fps mode at all. remoteplay-60fps is built
into [chiaki-ng](https://github.com/chiaki-ng/chiaki-ng), the open-source Remote Play client, and
inserts a generated frame between every two game frames, so the game plays at 60 fps on a Mac. It
uses only Apple frameworks (VideoToolbox, Metal, MetalFX, Core Animation).

MIT licensed, except `smooth-hook.patch`, which modifies chiaki-ng and is under chiaki-ng's
AGPL-3.0 (with its OpenSSL exception). A binary built with chiaki-ng is covered by the AGPL-3.0 as
well. Not affiliated with Sony.

## Requirements

- Apple silicon Mac, macOS 27
- A PS5 registered in the app, streaming 1080p SDR
- Local Network access, or the app cannot reach the PS5. The downloaded app asks on first launch;
  a build run from a terminal uses the terminal's access (System Settings > Privacy & Security >
  Local Network)
- To build: Xcode command line tools and Homebrew

## Build and run

Download the zip from [Releases](https://github.com/Curt-Park/remoteplay-60fps/releases), unzip it and
move the app to Applications. It is not notarized, so macOS blocks the first launch: allow it under
System Settings > Privacy & Security > Open Anyway, or run
`xattr -dr com.apple.quarantine /Applications/remoteplay-60fps.app`. To build it yourself:

```sh
brew install qt@6 ffmpeg pkgconf opus openssl@3 cmake ninja nasm protobuf@29 speexdsp libplacebo \
             json-c miniupnpc libevent sdl2 vulkan-loader molten-vk
git submodule update --init --recursive
./build.sh
./run.sh
```

- `build.sh` applies `smooth-hook.patch` to the chiaki-ng submodule (v1.10.1) and builds it.
- `run.sh` starts the app and passes arguments on.
- `./verify --match pid:<chiaki pid>` measures what really reaches the screen (needs Screen Recording
  permission).
- `./package.sh <version>` builds the self-contained app, a zip and a DMG of it, and a source archive in `dist/`.

## How it works

1. **Stream.** A local PS5 connection at 1080p defaults to 30 Mbps instead of chiaki-ng's 15
   (Settings > Video changes it). At 15 the repeated frames differ enough to be read as new ones.
2. **Take** each frame chiaki-ng decodes (`SmoothSubmit` in `smooth.m`) instead of its own view.
3. **Drop repeats.** A 30 fps game in a 60 fps stream sends every frame twice; the second copy is
   recognised by its small difference from the first.
4. **Make the middle frame** of each pair of game frames from the stream's own pixels: `VTOpticalFlow`
   runs on 480x270 copies, each point takes the motion that best matches the two real frames, and a
   Metal pass moves the 1080p pixels half way along it. `VTLowLatencyFrameInterpolation` runs
   alongside, and its picture is used only where the two results disagree at coarse scale (beside
   fast-moving outlines, where only one real frame shows what is there). The interpolation runs at
   1080p where a call fits in 25 ms (M2 Pro and up) and at 720p otherwise (an M1 takes about 90 ms
   at 1080p).

   Scene cuts get no middle frame, and neither does a frame that arrives too soon after the previous
   one for a refresh to fit between them (menus, near-still pictures).
5. **Schedule** the middle frame and the untouched real frame on consecutive display refreshes.
6. **Present** through a Metal layer in a child window over chiaki-ng, synced to the display refresh.
   Dark gradients, which the stream delivers as bands one level apart, are smoothed first, and the
   half-resolution colour is brought to full size along the edges in brightness. Every frame is then upscaled with MetalFX (at most 2x), sharpened, stretched the rest of the way to the
   window's pixels with a bicubic filter, and given
   light film grain, which makes the difference in fine detail between real and generated frames
   harder to see. If frames start reaching the screen a refresh late, one present is left out to get
   back in step.

The added delay is about 55–70 ms after a frame is decoded.

## Environment variables

Set them before `./run.sh`, or before `/Applications/remoteplay-60fps.app/Contents/MacOS/chiaki` for the
downloaded app.

| Variable | Effect |
|---|---|
| `SMOOTH_OFF=1` | Run as plain chiaki-ng |
| `SMOOTH_UPSCALE=0` | Let Core Animation stretch the frame instead of MetalFX upscaling and sharpening |
| `SMOOTH_SHARPEN=<0–1>` | Sharpening strength. Default 0.7; 0 turns it off |
| `SMOOTH_GRAIN=<0–1>` | Film grain strength. Default 0.3; 0 turns it off |
| `SMOOTH_DEBAND=0` | Leave the bands in dark gradients as the stream sent them |
| `SMOOTH_DEBUG=1` | Print the settings in effect at start-up, then frame rates, timings, delay and on-screen lateness every two seconds |
| `SMOOTH_DIFF=1` | Print how each decoded frame was classified (new, repeat or cut) |
| `SMOOTH_DUMP=<dir>` | Save up to 15 raw NV12 triples (previous real frame, middle, next real frame) during fast motion, for offline comparison |
