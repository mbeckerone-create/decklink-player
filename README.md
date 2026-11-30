# DeckLink Player

A simple macOS app that plays video files out of a Blackmagic DeckLink / UltraStudio card, built on the Blackmagic DeckLink SDK.

## Features

- Open a file with **Open…** (⌘O), by dragging it onto the window, or with Finder's "Open With"
- Preview in the window
- Scrub bar with accurate seeking, frame step (← / →), play/pause (Space), Home/End, loop
- Timecode display (HH:MM:SS:FF)
- Pick the **output device** and **video mode**; **Match File** picks the mode that matches the clip's resolution and frame rate
- Embedded audio on SDI/HDMI (48 kHz stereo), plus an optional mute for the Mac's own speakers
- Late/dropped frame counter
- **Custom sizing for video walls** (see below)
- **Output preview** that shows exactly what is sent to the card, layout applied (toggle Output / Source over the preview)

Anything QuickTime can play works (H.264, HEVC, ProRes, …).

## Custom sizing / video walls

The card always sends a standard format (1080p, UHD, DCI 4K, etc., picked in **Mode**). The **Layout / Video Wall** panel controls where your video lands inside that frame:

| Scale | What it does |
|---|---|
| **Fit** | Whole picture, aspect kept, centered (letterbox/pillarbox) |
| **Fill** | Fills the frame, aspect kept, overflow cropped |
| **Stretch** | Fills the frame exactly, aspect ignored |
| **1:1** | Native pixels, top-left |
| **Custom** | Exact **X / Y / W / H** in output pixels. Can extend past the edges, where it's clipped |

- **Crop source**: use only a region of the file (X / Y / W / H in source pixels), for example one slice of a wide wall render. Crop and Custom work together.
- **Match Aspect** sets H from W so the picture keeps its shape. **Full Frame** fills the whole output.
- Everything outside the output area is black.
- **Save Preset… / Load Preset…** store the layout and output mode as a JSON file, so you can keep one per wall or per output. The last layout is also remembered between launches.

Example: a 5760×1080 render split across three 1080p outputs. On each machine/output, use Mode 1080p, Crop source X = 0 / 1920 / 3840 with W 1920 H 1080, and Scale **1:1**.

## Requirements

- macOS 13 or later
- [Blackmagic Desktop Video](https://www.blackmagicdesign.com/support/family/capture-and-playback) driver installed (provides `DeckLinkAPI.framework`)
- To build: Xcode or just the Command Line Tools (`xcode-select --install`)

## Download / build

A prebuilt universal app is attached to the [Releases](../../releases) page. It is ad-hoc signed, so the first time, right-click the app → **Open**, or run:

```bash
xattr -dr com.apple.quarantine "DeckLink Player.app"
```

To build it yourself:

```bash
git clone <this repo>
cd <repo>
./scripts/build-app.sh                 # native arch → build/DeckLink Player.app
UNIVERSAL=1 ./scripts/build-app.sh     # Apple Silicon + Intel
```

You can also open `Package.swift` in Xcode and run the `DeckLinkPlayer` scheme.

## Layout

```
Sources/DeckLinkBridge/     Objective-C++ wrapper around the DeckLink SDK (scheduled playback)
Sources/DeckLinkPlayer/     SwiftUI app: player model, audio tap, UI
ThirdParty/DeckLinkSDK/     DeckLink SDK 12.0 headers (Blackmagic's permissive license, see file headers)
scripts/build-app.sh        Builds and ad-hoc signs the .app bundle
```

### How playback works

Frames come out of AVFoundation at full resolution. `FrameSource` crops, scales and positions them onto a black raster at the output size with Core Image (GPU), then converts to 8-bit 4:2:2 YUV (Rec.709) with VideoToolbox.

`DLOutput` runs DeckLink **scheduled playback** with a 4-frame preroll. Each time the card finishes a frame, the bridge asks the app for the picture that should be on air when the next frame goes out (`AVPlayerItemVideoOutput.itemTime(forHostTime:)`) and copies it into the DeckLink frame. So the output follows the player clock: scrubbing, pausing and frame stepping show up on the output right away, and files whose frame rate differs from the output mode get frames repeated or dropped as needed.

Audio is taken from AVPlayer with an `MTAudioProcessingTap`, resampled to 48 kHz 16-bit stereo, and sent to the card as a continuous stream.

## Notes / limitations

- Output is progressive 8-bit YUV. Interlaced modes work, but the frames aren't field-aware.
- Audio on the output is kept within about 250 ms of the picture. It isn't sample-locked.
- The DeckLink headers are SDK 12.0 (the same ones OBS ships). They work with newer Desktop Video drivers. To use a newer SDK, replace the files in `ThirdParty/DeckLinkSDK/include`.
