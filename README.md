# TreeSheets (Native Swift + Metal for macOS)

Pure native macOS implementation of [TreeSheets](https://github.com/aardappel/treesheets) (`v2.24.14` format compatible, plus view-level photo scaling extensions `TS-PICS1` / `TS-VIEW1`), built from scratch with **Swift 6**, **SwiftUI**, **AppKit**, **CoreText**, and a custom **120Hz Apple Silicon Metal 2D GPU rendering engine**.

- **App Bundle**: `release/TreeSheets.app` (~13 MB total including 37 bundled `.cts` examples, icons, translations, and the native `treesheets-lobster` script interpreter; **5.7 MB** native `arm64` Mach-O executable).
- **Zero External SwiftPM Dependencies**: Compiles completely offline with system frameworks (`Metal`, `QuartzCore`, `AppKit`, `SwiftUI`, `CoreText`, `CoreGraphics`, `ImageIO`, `Accelerate`, `zlib`) and an embedded RFC 9106 Argon2id + XChaCha20-Poly1305 C target (`CTreeSheetsCrypto`).

## Architecture

| Target | Path | Responsibility |
| --- | --- | --- |
| `CTreeSheetsCrypto` | `Sources/CTreeSheetsCrypto` | Self-contained C implementation of RFC 9106 Argon2id (`v1.3`) + HChaCha20 / RFC 8439 ChaCha20-Poly1305 AEAD for `.cts` v30/v31 password encryption |
| `TreeSheetsCore` | `Sources/TreeSheetsCore` | Value-type document model (`Sheet`, `Grid`, `Cell`, `Picture`), `.cts` v1–v31 binary codec, Undo/Redo `SheetDocument`, formulas & programmatic grids, rich text & East-Asian line navigation, CoreText recursive `LayoutEngine` & hit-testing, HTML/XML/OPML/CSV/TSV/Markdown exchange, and `wxImage`-accurate RGBA resampler |
| `TreeSheetsMetal` | `Sources/TreeSheetsMetal` | 120Hz ProMotion on-demand `CAMetalLayer` renderer (`MetalRenderer`), analytical SDF rounded-rect/border/shadow instanced shaders, dynamic CoreText `GlyphAtlas` (`r8Unorm` + `bgra8Unorm` Color Emoji), mipmapped `ImageTextureCache`, `MetalCanvasView` (`NSTextInputClient` native CJK/Pinyin IME, trackpad gestures, 8-point stationary photo resize), and `VectorPDFRenderer` |
| `TreeSheetsApp` | `Sources/TreeSheetsApp` | Native macOS SwiftUI/AppKit workbench: breadcrumb toolbar, collapsible Format Inspector, Find & Replace bar, recursive split-pane multi-tab notebook, 12-menu `NSMenu` bar, bilingual localization (`zh-Hans`, `zh-Hant`, `en`), auto-save recovery & external file auto-reload, `LobsterScriptEngine`, and `--agent` Unix socket server |

## Build, Test & Package

```sh
# Run all 70 unit, Metal GPU pixel, IME interaction, and Lobster E2E tests
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test

# Build Release binary, bundle assets & Lobster runtime, and codesign release/TreeSheets.app
bash Scripts/package-mac.sh

# Launch the native macOS app
open release/TreeSheets.app
```

## Key Features

- **120Hz Metal 2D GPU Canvas (0% Idle GPU)**: Instanced SDF geometry + CoreText glyph texture atlas + hardware-mipmapped photo textures; activates `NSView.displayLink` only during smooth zoom/pan transitions, drag auto-scroll, or active caret blink.
- **Native macOS Input Method (`NSTextInputClient`)**: Full inline Chinese Pinyin, Japanese, and Emoji composition with live Marked Text underlines and cursor-anchored candidate windows.
- **Per-View-Level Stationary Photo Resizing (`TS-PICS1`)**: Drag any of the 8 handles on a selected cell photo to resize proportionally in the current view level while outer overview thumbnails retain their compact size (`Esc` cancels mid-drag, `⌘Z` undoes).
- **Multi-Tab Split Workbench**: Drag tabs or split horizontally/vertically to view a sheet overview in one pane while editing a zoomed sub-table in another; full session, recovery (`*` / `+`), and external auto-reload support.
- **Vector PDF, HTML & Native Printing**: Exports selectable vector PDFs (`CGPDFContext` with clickable links), clean HTML with deduplicated sidecar images, 2x Retina PNG snapshots, XML, OPML, CSV/TSV, and Markdown.
- **Lobster Scripting & Agent Socket**: Executes upstream `.lobster` scripts via `treesheets-lobster` with atomic rollback on failure, and exposes an authenticated Unix domain socket (`/tmp/TreeSheets-agent-<user>-<pid>.sock`) when launched with `--agent`.
