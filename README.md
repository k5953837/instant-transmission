<p align="center">
  <img src="assets/logo/mark-512.png" alt="Instant Transmission Cam logo" width="168">
</p>

<h1 align="center">Instant Transmission Cam</h1>

<p align="center">
  <b>Two fingers to your forehead — and you vanish from the video call.</b><br>
  A macOS menu-bar app that turns a hand gesture into a manga-style disappearing act on Google Meet, Zoom, or anything that reads a camera.
</p>

<p align="center">
  <a href="LICENSE"><img alt="License: MIT" src="https://img.shields.io/badge/license-MIT-black"></a>
  <img alt="macOS 26+" src="https://img.shields.io/badge/macOS-26%2B-black?logo=apple">
  <img alt="Swift" src="https://img.shields.io/badge/Swift-menu--bar%20shell-black?logo=swift">
  <img alt="Python 3.12" src="https://img.shields.io/badge/Python-3.12-black?logo=python&logoColor=white">
  <img alt="MediaPipe" src="https://img.shields.io/badge/MediaPipe-hands%20%2B%20face%20%2B%20segmentation-black">
  <a href="CONTRIBUTING.md"><img alt="PRs welcome" src="https://img.shields.io/badge/PRs-welcome-black"></a>
</p>

<p align="center"><b>English</b> · <a href="README.zh-TW.md">繁體中文</a></p>

---

## What it does

1. Put your **index and middle fingers together on your forehead, between the eyebrows**, and hold for 0.8 s.
2. Ink keylines, ki spikes and focus lines burst out, a white slit snaps shut — **シュン！** — and you're gone. Your call only sees the empty room.
3. Do it again to teleport back.

It runs entirely on your Mac: the camera feed goes through MediaPipe and OpenCV locally and comes out as **OBS Virtual Camera**. No accounts, no network calls.

> The idea comes from the Goku mode of [Nicovic17/vanish_webcam](https://github.com/Nicovic17/vanish_webcam). This project rebuilds it as a native macOS app with its own manga effect, onboarding and preview.

## Features

- **Gesture trigger** — hand + face landmarks, so it only fires when your fingertips are at your brow, not when you scratch your head. Hold time and radius are tunable.
- **Three effects** — `manga` (default: ink outline → ki spikes → focus lines → speed lines → white slit + 「シュン！」), `goku` (golden aura, afterimage, light pillar, shockwave; gold or blue), and `classic`.
- **Menu-bar app** — start/stop, vanish/appear, retake background, pick camera and effect, launch at login (standby only, never opens the camera on its own).
- **Global hotkeys** — `⌃⌥⌘T` vanish/appear, `⌃⌥⌘M` opens the menu at your cursor (for crowded menu bars that hide the icon).
- **3-step onboarding** — allow camera → capture the empty room → try the gesture and watch yourself vanish, in about a minute.
- **Native preview window** — live frame, state and a "charge" bar that fills while you hold the gesture.
- **Picks a working camera** — opens cameras by name, prefers the built-in camera, falls back to an iPhone via Continuity Camera when the lid is closed.

## Screenshots

<table>
  <tr>
    <td width="50%" align="center"><img src="docs/images/onboarding.png" alt="Onboarding, step 1 of 3"><br><sub>First-run onboarding (step 1 of 3)</sub></td>
    <td width="50%" align="center"><img src="docs/images/menu.png" alt="Menu-bar menu"><br><sub>Menu-bar menu</sub></td>
  </tr>
  <tr>
    <td align="center"><img src="docs/images/hud-live.png" alt="Status HUD"><br><sub>Status HUD on launch</sub></td>
    <td align="center">
      <img src="docs/images/menubar-states-light.png#gh-light-mode-only" alt="Menu-bar icon states">
      <img src="docs/images/menubar-states-dark.png#gh-dark-mode-only" alt="Menu-bar icon states">
      <br><sub>Menu-bar icon: standby · live (with countdown) · vanished · error</sub>
    </td>
  </tr>
</table>

<p align="center"><img src="docs/images/app-icon-sizes.png" alt="App icon from 16 px to 512 px" width="640"><br><sub>App icon, 16 px → 512 px. Same visual language as the vanish effect.</sub></p>

> The UI is currently in Traditional Chinese. An English localization is one of the most wanted contributions — see [Contributing](#contributing).

## Requirements

- macOS 26 or later (Apple Silicon recommended)
- [OBS Studio](https://obsproject.com/) installed, with its camera extension turned on: **System Settings → General → Login Items & Extensions → Camera Extensions → OBS Virtual Camera**. OBS itself doesn't need to be running.
- Xcode Command Line Tools (`swiftc`) and [uv](https://docs.astral.sh/uv/) to build from source

## Install (build from source)

```bash
git clone https://github.com/k5953837/instant-transmission.git
cd instant-transmission
uv venv -p 3.12 .venv && uv pip install -p .venv/bin/python -r requirements.txt
scripts/build_app.sh        # freezes the engine, builds the Swift shell, signs ad-hoc, installs to /Applications
```

Then open **瞬間移動** (Instant Transmission) from Spotlight. The first launch walks you through camera access, capturing your background and a test vanish.

In your video call, pick **OBS Virtual Camera** as the camera and turn off the call's own background or framing effects.

## Command-line mode

The engine also runs on its own with an OpenCV preview window:

```bash
./run.sh --new-bg           # 5-second countdown: step out of frame to capture the empty room
./run.sh                    # reuse the saved background
```

| Flag | What it does |
|---|---|
| `--fx manga\|goku\|classic` | Pick the effect (`--glow gold\|blue` for `goku`) |
| `--hold 1.0` | Seconds the gesture must be held (default 0.8) |
| `--radius 1.2` | How far the fingertips may be from the brow, in eye-distances (default 0.9) |
| `--camera-name iPhone` | Open a camera by part of its name; `--list-cameras` lists them |
| `--video-file clip.mp4 --bg room.png --no-virtual` | Preview the effect on a recording without touching the virtual camera |
| `--stats` | Print output FPS every 3 s |

Preview-window keys: `v` toggle · `b` retake background · `d` debug overlay · `q` quit. You can also trigger it with `kill -USR1 <pid>`.

## How it works

<p align="center">
  <img src="docs/images/architecture-light.png#gh-light-mode-only" alt="Architecture: camera → Python engine (MediaPipe landmarks, gesture detector, segmentation, effect) → OBS Virtual Camera → video call; Swift menu-bar shell talks to the engine over stdin/stdout and reads preview frames over mmap">
  <img src="docs/images/architecture-dark.png#gh-dark-mode-only" alt="Architecture: camera → Python engine (MediaPipe landmarks, gesture detector, segmentation, effect) → OBS Virtual Camera → video call; Swift menu-bar shell talks to the engine over stdin/stdout and reads preview frames over mmap">
</p>

- **`app/`** — the Swift shell: menu, hotkeys, HUD, onboarding and preview window. It owns the camera permission and supervises the engine process.
- **`instant_transmission.py`, `fx_manga.py`, `fx.py`** — the engine: capture, gesture detection, segmentation, effects and virtual-camera output.
- **[`docs/PROTOCOL.md`](docs/PROTOCOL.md)** — the shell ↔ engine contract: commands, events, error codes and the shared-memory preview format.
- **`assets/logo/`** — the logo, app icon and menu-bar glyphs, all generated from one SVG master.

## Contributing

PRs are welcome, big or small. Start with **[CONTRIBUTING.md](CONTRIBUTING.md)** for setup, tests and the PR checklist.

Good places to start:

- 🌐 **English localization** of the menu, HUD and onboarding (currently Traditional Chinese)
- 🎬 **A demo GIF** of the vanish effect for this README (record yourself with `--video-file … --no-virtual`)
- ✨ **New effects** — `fx_manga.py` and `fx.py` show the shape an effect takes
- 🖐️ **Configurable gesture and hotkeys** from the menu
- 📦 **Easier install** — a signed release or a Homebrew cask
- 🪟 **Windows / Linux** port of the engine

Found a bug or have an idea? [Open an issue](https://github.com/k5953837/instant-transmission/issues/new/choose).

## Credits

- Inspired by [Nicovic17/vanish_webcam](https://github.com/Nicovic17/vanish_webcam)
- [MediaPipe](https://developers.google.com/mediapipe) models (Apache-2.0) for hands, face and segmentation
- [OBS Studio](https://obsproject.com/) virtual camera via [pyvirtualcam](https://github.com/letmaik/pyvirtualcam)

## License

[MIT](LICENSE) © k5953837

---

<p align="center">
  Built by <a href="https://github.com/k5953837">@k5953837</a>.<br>
  If it made your next meeting a little more fun, a ⭐ helps others find it.
</p>
