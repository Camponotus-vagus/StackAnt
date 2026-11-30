<p align="center">
  <img src="assets/icon.png" alt="StackAnt icon" width="128" />
</p>

<h1 align="center">StackAnt</h1>

[![CI](https://github.com/Camponotus-vagus/StackAnt/actions/workflows/ci.yml/badge.svg)](https://github.com/Camponotus-vagus/StackAnt/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)
[![DOI](https://zenodo.org/badge/DOI/10.5281/zenodo.20597239.svg)](https://doi.org/10.5281/zenodo.20597239)

A focus-stacking GUI for macro entomology photography.

Record a short video of a specimen while rotating the lens's focus ring
through the depth of the subject, drop it into StackAnt, and get back a
single publication-ready composite in which the whole specimen is in
focus — all without manually picking and stacking frames.

<p align="center">
  <img src="assets/demo.gif" alt="A focus-pull video of an ant resolving into a single fully-focused composite" width="720" />
</p>

<p align="center">
  <img src="assets/screenshot.png" alt="StackAnt in action — filmstrip on the left, stacked ant specimen with crop detail on the right" />
</p>

<p align="center"><em>Pictured: a Ugandan ant specimen, stacked from a single manual-focus-pull video.</em></p>

## Features

- Load a video (MP4/MOV/AVI/MKV/M4V/MTS/M2TS) **or** an existing folder of images.
- Extract frames through `ffmpeg` with optional decimation.
- Automatic blur detection (Laplacian variance) flags unusable transition
  frames; a slider tunes the threshold live.
- Even-spaced decimation caps the set at a target frame count (~75 by
  default) before stacking.
- Stack with either an in-process **Laplacian-pyramid** backend (pure
  Python/NumPy/OpenCV, the default) or
  [`focus-stack`](https://github.com/PetteriAimonen/focus-stack) — pick
  one with the method radio, let **Auto** choose by stack size and
  resolution, or hit **Compare** to run both and toggle between the
  results. Defaults work out of the box, with an Advanced panel for the rest.
- Preview the result at a scaled size, draw a rectangle to inspect any
  region at 1:1, and toggle between the stacked output and a selected
  input frame for comparison.
- Export to TIFF (lossless) and/or JPEG (quality 60–100).
- **Batch mode** (`File ▸ Batch…`): point it at a folder and it runs the
  whole extract → score → filter → stack → export pipeline on every video
  in sequence, writing each composite next to its source and skipping ones
  already done.
- Keyboard shortcuts, persistent settings, cancellable subprocesses.

## Why StackAnt?

Two things StackAnt does that Helicon Focus and Zerene Stacker don't:

- **Video-first.** A manual-focus-pull video is often the fastest way
  to capture a specimen — in the field, or at a microscope whose stock
  software doesn't ship with focus-stacking (or where it's a paid
  add-on). StackAnt takes the video directly and extracts frames for
  you. Commercial stackers expect you to arrive with *N*
  already-separated image files.
- **Automatic frame-quality filtering.** Transition frames where the
  lens is still sliding are motion-blurred and useless. StackAnt
  scores each frame's Laplacian variance on ingest and rejects the
  bottom tail automatically, with a live slider for override. Other
  stackers require manual pre-culling.

It's also free and open-source (MIT), and the log panel records every
subprocess command so any run is reproducible.

## Examples

A few Ugandan ant specimens, each stacked from a single manual-focus-pull
video:

<table>
  <tr>
    <td align="center" width="50%"><img src="assets/examples/ugandan-ant-01.jpg" alt="Ugandan ant specimen, lateral view" width="340"><br><sub><em>Ugandan ant 01</em></sub></td>
    <td align="center" width="50%"><img src="assets/examples/ugandan-ant-02.jpg" alt="Ugandan ant specimen, lateral view" width="340"><br><sub><em>Ugandan ant 02</em></sub></td>
  </tr>
  <tr>
    <td align="center"><img src="assets/examples/ugandan-ant-03.jpg" alt="Ugandan ant specimen, lateral view" width="340"><br><sub><em>Ugandan ant 03</em></sub></td>
    <td align="center"><img src="assets/examples/ugandan-ant-04.jpg" alt="Ugandan ant specimen, lateral view" width="340"><br><sub><em>Ugandan ant 04</em></sub></td>
  </tr>
</table>

## Native macOS app

On a Mac with Apple Silicon and macOS 26 (Tahoe) or later you can skip
Python and Homebrew entirely:

1. Download `StackAnt-macOS-<version>.zip` from the
   [latest release](https://github.com/Camponotus-vagus/StackAnt/releases/latest)
   and unzip it.
2. Move `StackAnt.app` to `/Applications` (or `~/Applications`).
3. The app is not notarized, so macOS blocks it on first launch. Clear the
   quarantine flag once:

   ```bash
   xattr -cr /Applications/StackAnt.app
   ```

The native app reads videos with AVFoundation and stacks with its own
Pyramid engine. Install `focus-stack` (see below) only if you also want the
second stacking method; ffmpeg is optional and used only for videos
AVFoundation cannot open. Its source is in [`macos/`](macos/).

On Linux, Windows, Intel Macs, or macOS before 26, use the Python app
described below.

## Requirements

- **Python 3.10 or newer** (tested on 3.12).
- **[ffmpeg](https://ffmpeg.org/)** on your PATH.
- **[focus-stack](https://github.com/PetteriAimonen/focus-stack)** on
  your PATH (Petteri Aimonen's CLI — not any other "focus-stack" tool).
- Linux (primary), Windows, or macOS.

StackAnt shows a blocking dialog at launch if either tool is missing,
with exact install instructions for your platform.

## Install

### 1. System dependencies

**Debian / Ubuntu / Linux Mint**

```bash
sudo apt install ffmpeg libopencv-dev libxcb-cursor0 build-essential git
git clone https://github.com/PetteriAimonen/focus-stack.git
cd focus-stack && make
# Install to either a system path (needs sudo):
sudo cp build/focus-stack /usr/local/bin/
# …or to your user-local bin (no sudo, assumes ~/.local/bin is on PATH):
mkdir -p ~/.local/bin && cp build/focus-stack ~/.local/bin/
```

`libxcb-cursor0` is required by PyQt6 ≥ 6.5 on X11. Without it the app
aborts at launch with "no Qt platform plugin could be initialized".

**Note on OpenCL:** on some machines `focus-stack` fails mid-run with an
OpenCL error from the GPU driver (e.g. `CL_OUT_OF_RESOURCES`). StackAnt
retries once on the CPU automatically; to skip the GPU from the start,
open **Advanced options** and check **Disable OpenCL (GPU)** (slower but
reliable; already the default on macOS).

**Windows**

- `ffmpeg`: download a static build from
  <https://www.gyan.dev/ffmpeg/builds/> and add its `bin/` folder to
  `PATH`.
- `focus-stack`: grab a release binary from
  <https://github.com/PetteriAimonen/focus-stack/releases> and put it in
  a folder on `PATH`.

**macOS**

```bash
brew install ffmpeg
```

For `focus-stack`, download `focus-stack_MacOSX.zip` from
<https://github.com/PetteriAimonen/focus-stack/releases>, unzip it, and
link the command-line binary inside the app bundle:

```bash
mkdir -p ~/.local/share/focus-stack ~/.local/bin
mv focus-stack/focus-stack.app ~/.local/share/focus-stack/
# The bundle is unsigned; run this if macOS calls it "damaged":
xattr -dr com.apple.quarantine ~/.local/share/focus-stack/focus-stack.app
ln -s ~/.local/share/focus-stack/focus-stack.app/Contents/MacOS/focus-stack \
  ~/.local/bin/focus-stack
```

StackAnt looks in `~/.local/bin`, `/opt/homebrew/bin` and
`/usr/local/bin` even when they are not on `PATH`.

Building from source also works, with one catch: Homebrew's OpenCV 5
ships only `opencv5.pc`, while the focus-stack Makefile asks pkg-config
for `opencv4`, so the file has to be exposed under that name:

```bash
brew install opencv pkg-config
git clone https://github.com/PetteriAimonen/focus-stack.git
cd focus-stack
mkdir -p pc && ln -s "$(brew --prefix opencv)/lib/pkgconfig/opencv5.pc" pc/opencv4.pc
PKG_CONFIG_PATH="$PWD/pc" make
mkdir -p ~/.local/bin && cp build/focus-stack ~/.local/bin/
```

### 2. StackAnt

```bash
git clone https://github.com/Camponotus-vagus/StackAnt.git
cd StackAnt
python3 run.py                   # Windows: py run.py
```

`run.py` creates the `.venv` virtualenv on first launch, installs the
dependencies, and starts the app. Use it for every launch: it recreates
`.venv` when it no longer works and reinstalls when `requirements.txt`
changes. A virtualenv stores the absolute path of the Python that made it,
so one copied or synced from another computer, or left behind by a Python
upgrade (e.g. `brew upgrade`), stops working.
Don't copy or sync `.venv` between machines; `run.py` rebuilds it.

## Usage

1. **Open a video** (or an image folder) from the File menu or the
   Controls panel.
2. Pick a decimation factor if the video is long (e.g. `3` keeps every
   third frame), then click **Extract Frames**.
3. StackAnt scores each frame, auto-picks a blur threshold, and flags
   unusable frames in red. Nudge the slider or double-click (or press
   **Space**) any frame to override.
4. Pick a stacking **method** (Pyramid, focus-stack, or Auto) and click
   **Stack Frames**. The chosen backend runs in the background and its
   output streams to the collapsible log panel; **Compare** runs both and
   shows the two results with a view toggle.
5. The composite appears in the preview pane. Drag a rectangle to see a
   1:1 detail. Toggle between the stacked result and any input frame
   with the button above the preview.
6. **Export** to TIFF and/or JPEG with a single click. Output folder
   opens automatically on success.

To process many videos unattended, use **File ▸ Batch…**: it takes the
current settings once and runs the full pipeline on every video in a
folder, writing each composite alongside its source.

## Development

```bash
pip install -r requirements-dev.txt
pytest                # unit + headless-smoke tests
ruff check stackant tests
```

The codebase is split cleanly between pure-logic modules (frame_filter,
stacker, exporter, frame_extractor command building) and Qt UI widgets,
so most logic has non-Qt tests.

## Roadmap

Shipped so far: **v0.2 — Laplacian-pyramid fusion** (a pure-Python
stacking method alongside `focus-stack`, same algorithm family as Helicon
"Method C" and Zerene "PMax"), **v0.3 — Batch processing** (queue a
folder of videos and run the full pipeline on each) and **v0.4 — Native
macOS app** (Swift + SwiftUI for macOS 26 or later). Next up:

- **v0.5 — Windows installer (next):** a
  self-contained build with ffmpeg bundled and the Pyramid stacker only,
  so end users don't need a Python toolchain. macOS and Linux bundles
  follow.
- **v0.6 — Polish:** optional input downscaling for
  memory-constrained integrated GPUs, reproducibility manifest on
  export, Windows end-to-end validation.
- **v1.0 — Stable release** once everything above is shipped and
  verified without caveats.

See `CHANGELOG.md` for details.

## Contributing

Bug reports and pull requests welcome. Please include the contents of
the log panel (use the **Copy log** button) when reporting a problem.

## Support

StackAnt is free and open source. If it saves you time, you can support
its development on [Ko-fi](https://ko-fi.com/zermat) or through
[GitHub Sponsors](https://github.com/sponsors/Camponotus-vagus).

## License

MIT — see `LICENSE`.

## Star History

<a href="https://www.star-history.com/?repos=Camponotus-vagus%2FStackAnt&type=date&legend=top-left">
 <picture>
   <source media="(prefers-color-scheme: dark)" srcset="https://api.star-history.com/chart?repos=Camponotus-vagus/StackAnt&type=date&theme=dark&legend=top-left" />
   <source media="(prefers-color-scheme: light)" srcset="https://api.star-history.com/chart?repos=Camponotus-vagus/StackAnt&type=date&legend=top-left" />
   <img alt="Star History Chart" src="https://api.star-history.com/chart?repos=Camponotus-vagus/StackAnt&type=date&legend=top-left" />
 </picture>
</a>
