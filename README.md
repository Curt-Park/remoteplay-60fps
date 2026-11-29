# remoteplay-60fps

Play 30 fps PS5 games at 60 fps on a Mac, over Remote Play.

[![remoteplay-60fps (top) next to the original Remote Play stream (bottom), on an M1 Mac mini](https://img.youtube.com/vi/S7MKjmgGVWs/maxresdefault.jpg)](https://youtu.be/S7MKjmgGVWs)

*Click to watch: this project on top, the original 30 fps stream below, on the same M1 Mac mini.*

Many PS5 games run at 30 fps, and some (GTA 6) have no 60 fps mode. The usual way to add generated
frames is a capture card and a PC with a graphics card. This project is for Mac users who have neither:
a Mac and a PS5 on the same network are enough. It is built into
[chiaki-ng](https://github.com/chiaki-ng/chiaki-ng), the open-source Remote Play client, and puts a
generated frame between every two game frames using only Apple frameworks. An M1 Mac mini keeps up
at 60 fps.

## Limitations

- Remote Play streams 1080p at most, and this project uses its SDR stream. The picture is upscaled and
  cleaned up, but it is still a compressed 1080p stream: for more than that you need a capture card.
- Generated frames cost delay: a frame is on screen about 75 ms after it is decoded (M1 Mac mini, 60 Hz
  display). They can also show artifacts around fast-moving outlines.
- A menu or a near-still picture gets no generated frames; neither does a scene cut.

## Install

Requires an Apple silicon Mac on macOS 27 and a PS5 on the local network.

Download the zip from [Releases](https://github.com/Curt-Park/remoteplay-60fps/releases), unzip it and
move the app to Applications. It is not notarized, so macOS blocks the first launch: allow it under
System Settings > Privacy & Security > Open Anyway, or run
`xattr -dr com.apple.quarantine /Applications/remoteplay-60fps.app`. Then register the PS5 in the app
as in chiaki-ng, and allow Local Network access when asked.

## Build

Needs Xcode command line tools and Homebrew.

```sh
brew install qt@6 ffmpeg pkgconf opus openssl@3 cmake ninja nasm protobuf@29 speexdsp libplacebo \
             json-c miniupnpc libevent sdl2 vulkan-loader molten-vk
git submodule update --init --recursive
./build.sh    # applies smooth-hook.patch to chiaki-ng v1.10.1 and builds it
./run.sh      # starts the app; a terminal build uses the terminal's Local Network access
```

`./package.sh <version>` builds the self-contained app, a zip, a DMG and a source archive in `dist/`.
`./verify --match pid:<chiaki pid>` measures what reaches the screen (needs Screen Recording permission).

## How it works

1. **Stream** at 30 Mbps instead of chiaki-ng's 15 for a local 1080p connection (Settings > Video).
2. **Drop repeats.** A 30 fps game in a 60 fps stream sends every frame twice.
3. **Make the middle frame.** `VTOpticalFlow` finds the motion between two game frames and a Metal pass
   moves the 1080p pixels half way along it. `VTLowLatencyFrameInterpolation` runs alongside and fills
   in where the two disagree. It runs at 1080p if a call fits in 25 ms and at 720p otherwise (M1).
4. **Present** the middle frame and the real frame on consecutive display refreshes, each one
   debanded, upscaled with MetalFX, sharpened and given light film grain.

`smooth.m` holds all of it; `smooth-hook.patch` hands it the frames chiaki-ng decodes.

## Environment variables

Set them before `./run.sh`, or before `/Applications/remoteplay-60fps.app/Contents/MacOS/chiaki`.

| Variable | Effect |
|---|---|
| `SMOOTH_OFF=1` | Run as plain chiaki-ng |
| `SMOOTH_UPSCALE=0` | No MetalFX upscaling or sharpening |
| `SMOOTH_SHARPEN=<0–1>` | Sharpening strength, default 0.7 |
| `SMOOTH_GRAIN=<0–1>` | Film grain strength, default 0.3 |
| `SMOOTH_DEBAND=0` | Leave the bands in dark gradients |
| `SMOOTH_PREDICT=1` | Experimental: show each real frame at once and follow it with a frame predicted from the last two, instead of one made between two. About 30 ms less delay, more artifacts around moving outlines |
| `SMOOTH_COMPARE=1` | Show two captioned pictures stacked: this project's on top, the decoded 30 fps stream untouched below. `SMOOTH_COMPARE="top caption\|bottom caption"` sets the captions |
| `SMOOTH_DEBUG=1` | Print settings at start-up, then frame rates, timings and delay every two seconds |
| `SMOOTH_DIFF=1` | Print how each decoded frame was classified |
| `SMOOTH_DUMP=<dir>` | Save raw frame triples during fast motion |

## License

MIT, except `smooth-hook.patch`, which modifies chiaki-ng and is under its AGPL-3.0 (with the OpenSSL
exception); a binary built with chiaki-ng is covered by the AGPL-3.0 as well. Not affiliated with Sony.
