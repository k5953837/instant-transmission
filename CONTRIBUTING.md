# Contributing

Thanks for wanting to help! Bug fixes, new effects, translations, docs and ideas are all welcome. Issues and PRs can be written in English or Chinese.

## Set up

```bash
git clone https://github.com/k5953837/instant-transmission.git
cd instant-transmission
uv venv -p 3.12 .venv && uv pip install -p .venv/bin/python -r requirements.txt
```

You'll also need macOS 26+, Xcode Command Line Tools and OBS Studio with its camera extension enabled (see the [README](README.md#requirements)).

- Run the engine alone: `./run.sh --new-bg`, then `./run.sh`
- Build and install the app: `scripts/build_app.sh` (add `--skip-engine` if you only changed Swift code, `--no-install` to build without touching `/Applications`)

## Where things live

| Path | What's there |
|---|---|
| `app/Sources/` | Swift menu-bar shell: `AppDelegate` (menu, state machine), `HUD`, `Onboarding`, `PreviewWindow`, `Engine` (process supervision), `Design` |
| `instant_transmission.py` | Engine: camera, gesture detection, segmentation, compositing, virtual camera, control mode |
| `fx_manga.py`, `fx.py` | Effects (`manga`, `goku`, `classic`) |
| `docs/PROTOCOL.md` | Shell ↔ engine protocol. Update it whenever you add a command or event |
| `assets/logo/` | Logo, icon and menu-bar glyphs, generated from SVG by `build_logo.py` / `export.sh` |
| `tests/`, `app/tests/` | Checks and end-to-end tests (see below) |

## Tests

Most tests drive real hardware or the real UI, so pick the ones that match your change.

**Safe to run anytime** (no windows, no virtual camera):

```bash
# shell ↔ engine protocol against the mock engine
D=$(mktemp -d); /usr/bin/python3 tests/protocol_check.py --no-bg -- /usr/bin/python3 -u app/tests/mock_engine.py --control --data-dir $D
# Swift compiles
swiftc -typecheck -target arm64-apple-macos26.0 -framework AppKit -framework AVFoundation -framework Carbon app/Sources/*.swift
```

**Need a recording of the gesture** (`<clip.mp4>`: a short video of someone doing the gesture twice; the scripts' `--crop` values assume the reference clip, so adjust them for yours):

- `.venv/bin/python tests/test_reel.py <clip.mp4>` — gesture detection fires exactly twice
- `tests/test_control.sh <clip.mp4>` — engine control mode end to end
- `tests/e2e_gesture.sh <clip.mp4>` — real gesture → OBS Virtual Camera shows the background
- `app/tests/preview_reader_check.sh <clip.mp4>` — preview shared-memory reader

**Take over your screen and the virtual camera** (don't use the Mac while they run): `app/tests/lifecycle_test.sh`, `tests/e2e_app.sh`, `tests/e2e_menu.sh`, `tests/e2e_onboarding.sh`, `tests/e2e_vcam.sh` (needs a real camera). `tests/shots_ui.sh <clip.mp4> <out-dir> both` captures UI screenshots of the app's own windows only.

If you can't run a GUI suite, say so in the PR. That's fine; a maintainer will run it.

## Pull requests

1. Keep each PR to one change, and explain the *why* in the description.
2. Run the tests that cover what you touched and paste the result lines.
3. For UI changes, attach before/after screenshots (light and dark mode if it matters).
4. If you change the shell ↔ engine contract, update `docs/PROTOCOL.md` and `tests/protocol_check.py` in the same PR.
5. Don't commit recordings of other people, personal paths, or anything under `build/`.

## Good first contributions

- English (and other) localization of the menu, HUD and onboarding strings
- A demo GIF for the README
- A new effect in its own `fx_*.py`
- Menu options for gesture hold time and hotkeys

Questions? [Open an issue](https://github.com/k5953837/instant-transmission/issues/new/choose).
