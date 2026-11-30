# StackAnt for macOS — native rewrite plan

Native Swift 6 + SwiftUI app that replaces the zsh launcher in
`~/Applications/StackAnt.app`. The PyQt6 app stays for Windows/Linux.

## Decisions (Nov 2026)

- Stacking: Laplacian-pyramid ported to Swift (Accelerate/vImage, Metal only
  where profiling demands it); alignment via Vision image registration instead
  of OpenCV ECC. `focus-stack` CLI kept as the second method through `Process`
  when it is installed (CPU `--no-opencl` default on macOS).
- Frame extraction: AVFoundation; ffmpeg via `Process` only as a fallback when
  AVFoundation cannot open the file and ffmpeg is installed.
- Layout: `macos/` in this repo. `project.yml` (xcodegen) is the source of
  truth; the `.xcodeproj` is generated and gitignored.
- Minimum macOS 26 (Liquid Glass with no fallback branches).

## Layout

```
macos/
  project.yml                 xcodegen spec for the app target
  StackAnt/                   SwiftUI app (views, view models, AppIcon.icon)
  Packages/StackAntKit/       all logic, testable without the app
    StackAntCore              shared value types (RGBImage, settings, errors)
    StackAntLogic             pure helpers: thresholds, decimation, Auto rule, batch naming
    StackAntEngine            image I/O, Laplacian scoring, pyramid stacker, alignment
    StackAntIO                AVFoundation/ffmpeg extraction, folder input, focus-stack, export, temp dirs
    StackAntPipeline          single-run pipeline + batch controller (async, cancellable)
    stackant-cli              headless pipeline for smoke tests
```

## Phases

1. Core modules in parallel: Logic, Engine, IO, app icon.
2. Pipeline + batch + CLI, and the SwiftUI app on top of them.
3. Integration build, end-to-end run on a real focus-pull video, comparison
   with the Python output, review.

## Commands

```bash
cd macos/Packages/StackAntKit && swift test
cd macos && xcodegen generate && xcodebuild -scheme StackAnt -derivedDataPath build/dd build
cd macos && xcodebuild test -scheme StackAnt -derivedDataPath build/dd   # XCUITests, Release app
```

UI tests (`StackAntUITests`) drive the Release app on real footage; fixture setup is in the
header of `StackAntUITests.swift`. Test hooks: `-StackAntUITest YES` (throwaway defaults),
`-StackAntUITestInput <path>`, `-StackAntUITestBatchFolder <path>`, `-StackAntAppearance light|dark`.
