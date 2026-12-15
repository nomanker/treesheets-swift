# TreeSheets Swift + Metal — 1:1 UX Parity Iteration Roadmap

Reference baseline (PRIMARY): **Original C++ TreeSheets `v2.24.14`** (`/Users/nomanker/workspace/handdrawn-video-iterations/round-17/project/treesheet/upstream/src/*`).
Supervisor cadence: **Every 30 minutes** (`*/30 * * * *`), merging verified branches, repackaging `release/TreeSheets.app`, and dispatching the next C++-aligned parity wave.

## Wave 3 — Interactive Canvas Semantics & Native Workbench 1:1 UX Alignment (COMPLETED)

### Track 3A (`wave3/canvas-zoom-visual` — `Sources/TreeSheetsCore/*`, `Sources/TreeSheetsMetal/*`, `Tests/TreeSheetsMetalTests/*`) — COMPLETED (`645b06b`)
- [x] **9-Checkpoint `desktop-zoom.ts` Parity**:
  - Auto-unfold folded ancestor grids when selection moves inside them (`ts.select()` / search jump / internal link jump).
  - `zoomTiny`: auto-zoom `doc.view` inward when selecting a deep cell (`>8` levels) whose rendered text shrinks into `tiny` micro-text mode (`R099` & `desktop-zoom.ts` checkpoint 9).
  - Exact cumulative wheel/pinch zoom thresholds (`100px` per level for `⌘+wheel`, `log(1.4)` for pinch) and `ZOOMSCR` (`zoomWheel`) inversion behavior (`desktop-zoom.ts` lines 141–180).
  - Exact pointer-anchored zoom coordinate preservation (cell point `(fx, fy)` under cursor remains at the same screen coordinates before and after hierarchy zoom).
- [x] **Inline Editing & Keyboard Parity (`desktop-navigation.ts` & `desktop-selection.ts`)**:
  - Single-character direct typing on a selected cell replaces/begins editing (`main.tsx` line 106), `F2` / `Enter` enters editing, `Ctrl/Cmd+Shift+Enter` (`ENTERGRIDN`), `Alt/Option+Shift+Enter` splits cell title preserving subgrid & image.
  - Scattered `⌘+click` multi-selection preservation across formatting commands (`keepsMultiSelection`), `Shift+click` on toolbar/inspector formatting applies recursively to descendants in a single Undo step.
  - Drag-selection continuous edge auto-scrolling & bottom-right black selection knob drag.
- [x] **Metal Visual Fidelity vs `Drawing.tsx` & `style.css`**:
  - Match exact classic TreeSheets & `TreeSheets TS` cell border strokes, bubble/line mind-map tree connectors, note top-right corner indicator, folded grid `+` badge, thin-selection line rendering, active selection `2px` border + corner fill handle, and 8-point white-filled dark-stroked photo resize handles.

### Track 3B (`wave3/workbench-ux-parity` — `Sources/TreeSheetsApp/*`, `Tests/TreeSheetsCoreTests/*`) — COMPLETED (`ab2636c`)
- [x] **Drag-Tab-to-Canvas-Edge Splitting & Keyboard Divider Resize (`Notebook.tsx` & `desktop-tabs.ts`)**:
  - Dragging a tab onto the left / right / top / bottom edge zone of any canvas pane shows a live translucent split preview overlay and splits that pane horizontally or vertically on drop.
  - Dragging a tab onto another pane's tab bar reorders/merges tabs; closing the last tab in a split pane collapses the split cleanly.
  - Focusing a `.tab-divider` split bar supports `ArrowLeft`/`ArrowRight` (or `ArrowUp`/`ArrowDown`) 5% (`0.05`) keyboard resizing + persists split fractions in session state.
- [x] **Toolbar, FindBar, FormatInspector & StatusBar Exact UX (`Toolbar.tsx`, `FindBar.tsx`, `FormatInspector.tsx`, `main.tsx`, `style.css`)**:
  - `48pt` compact Toolbar with `29×29` tinted rounded-rect outline badge, auto-scrolling breadcrumbs to current level, responsive compact layout at narrow widths (`<820`, `<720` floating overlay inspector, `<560`, `<420`).
  - `FindBar` right-aligned compact layout (`maxWidth: 640`), `Enter`/`Shift+Enter` next/prev match, `Replace` toggle (`Replace next`, `Replace all`), `Escape` closes FindBar and restores first-responder focus directly to active `MetalCanvasView`.
  - `FormatInspector` (`253pt` width): `Image` section (`Size in this view` vs `Original pixels` + `Resize in this view…`), `Text style` & `Alignment` segmented bars, `Cell appearance` 2×2 swatch buttons (`Cell fill`, `Text color`, `Grid border`, `Symbol` showing last Nuvola icon) with inline collapsible 41-color palette + Custom Color + scrollable Nuvola icon picker (`Escape` closes open swatch popover first, then closes inspector and restores focus to `MetalCanvasView`!), and bottom `Formula bar` (`Enter` commits & updates `=` formula type `6` and focuses canvas; `Escape` reverts and focuses canvas).
  - `StatusBar` exact fields matching `main.tsx`: status message, `Edited <date> <time>`, `Width <min[-max]>`, `Size <min[-max]>`, and `<N> characters` (when selecting text in editor) or `<W*H> cells`.
- [x] **Interactive Print Preview Modal (`PrintPreview.tsx`)**:
  - `PRINTPREVIEW` opens an in-window Print Preview modal displaying the live vector page via `PDFKit.PDFView` (`TreeSheetsVectorPDFRenderer` with `PrintSettings` paper size, orientation, margins, scale) + `Page Setup…`, `Print…`, and `Close` (`Escape`).
- [x] **Upstream Menu Hierarchy, Templates & Custom Shortcuts (`menus.ts`, `resources.ts`, `R057`–`R059`, `R100`)**:
  - Top-level menus matching `TreeSheets TS` (`File`, `Edit`, `Search`, `View`, `Options`, `Script`, `Program`, `Help`), Templates submenu (`Save as Template`, template list), Scripts submenu (`Add Script`, bundled & user `.lobster` scripts), and customizable keyboard shortcuts (`settings.shortcuts` with `+` key support `R058`, layout-independent physical keycode fallback `R057`, unique rebinding `R100`).
- [x] **Window Lifecycle & Global Hotkey (`desktop/window.ts` & `desktop-window.ts`)**:
  - `MINCLOSE` (red close button minimizes window; `⌘Q` quits), `STARTMINIMIZED`, `SAVEDISMISS` (auto-writes named dirty `.cts` files—including committing in-progress inline cell formula/text edits while preserving caret—on minimize/exit, while keeping untitled dirty tabs open on minimize and prompting Save/Discard/Cancel on exit), and `GLOBALKEY` (`Ctrl+Alt+Shift+Space` global Carbon hotkey to toggle window minimize/restore).

## Wave 4 — Full 9-Suite `desktop-*.ts` Native Integration Parity & R001–R100 Complete Audit (COMPLETED — `9a8bb9c`)
- [x] Ported and verified all 9 `treesheet/tests/desktop-*.ts` suites (`desktop.ts`, `desktop-export.ts`, `desktop-images.ts`, `desktop-navigation.ts`, `desktop-reload.ts`, `desktop-selection.ts`, `desktop-tabs.ts`, `desktop-window.ts`, `desktop-zoom.ts`), including 100% byte-for-byte HTML export equality against `treesheet/src/core/html.ts`.
- [x] Audited and verified `R001`–`R100` in `treesheet/BUG-AUDIT.md` with dedicated Swift unit & multi-process E2E regression coverage (`87/87` tests passing).

## Wave 5 — Full-Window Light/Dark Visual Side-by-Side Comparison & Deep Core/Formula/Lobster Cross-Check (COMPLETED)
- [x] **Track 5A (`wave5/window-visual-polish` — COMPLETED `ec633c9`)**: Captured headless Playwright reference PNGs of `TreeSheets TS` across all 6 canonical Light/Dark UI states and composited matching 2x Retina `NSWindow` + `MetalCanvasView` PNGs via `WindowSnapshotRenderer.swift`; polished SwiftUI/AppKit chrome, toolbar, Format Inspector popovers, FindBar, split tabs, responsive floating overlay, and Print Preview to 1:1 visual parity (`105/105` tests passing).
- [x] **Track 5B (`wave5/core-legacy-formula-parity` — COMPLETED `b0c1fca`)**: Cross-checked all remaining TS unit suites (`document.test.ts`, `export.test.ts`, `hierarchy.test.ts`, `legacy-notes.test.ts`, `navigation.test.ts`, `pictures.test.ts`, `selection.test.ts`, `tabs.test.ts`, `zoom.test.ts`), cross-verified `Formulas.swift` & `Program.swift` evaluation results cell-by-cell against `treesheet/src/core/formulas.ts` & `program.ts` across all 37 upstream `.cts` examples (396 formulas + 128-bit IEEE-754 `numText`), and verified all bundled `.lobster` scripts (`Export JSON.lobster`, `Statistics.lobster`) — `104/104` tests passing.

## Wave 6 — Vector SVG Exporter (`EXPSVG`/`COPYSVG`), 100% `tsframe.h`/`workbench.ts` Command ID Coverage & Dialog Micro-UX (COMPLETED — `3e6941b`)
- [x] Implemented `TreeSheetsVectorSVGRenderer` (`EXPSVG` full view vector SVG export & `COPYSVG` selection SVG clipboard copy with `<a href>` internal/external links, Bezier connectors, base64 images & `fold.svg`, verified via `XMLParser`).
- [x] Wired 100% of `workbench.ts` (`89/89`) and `upstream/src/tsframe.h` (`261/261`) actionable command IDs (`EXPSVG`, `COPYSVG`, `SETLANG` + all 20+ bundled `.mo` languages & 11 localized tutorials, `ROUND0`–`ROUND6` corner roundness radio items, `CELLCOLOR`/`TEXTCOLOR`/`BORDCOLOR`/`DDIMAGE` `R024` inspector triggers, `TAGSET`, `SEARCH`) and `Dialog.tsx` `NEW` rows-to-columns auto-sync (`108/108` tests passing).

## Wave 7 — macOS `NSAccessibility` Metal Canvas Exposure, Byte/Formula Crash-Proof Fuzzing & Packaged `.app` Hardening (COMPLETED — `349ce84`)
- [x] Exposed native macOS `NSAccessibility` `.table`/`.cell` hierarchy, zoomed formula-aware breadcrumbs, inline Chinese IME selected text ranges, and `O(1)` change notifications on `MetalCanvasView`, plus full `R085`–`R089` keyboard/VoiceOver audit.
- [x] Deterministic `SplitMix64` fuzz suite across `.cts` byte prefixes & decompressed-body mutations, Argon2id/XChaCha20 headers, PNG/JPEG EXIF offsets, `.mo` catalogs, deep XML/OPML/UTF-16 inputs, and exponential/cyclic formulas — caught and fixed 8 overflow/trap edge cases (`116/116` tests passing, `0.00MB` 30-frame RSS delta).

## Wave 8 — 3-Choice Autosave Recovery Dialog (`Yes`/`No`/`Cancel`), Encrypted Password Retry UX & Packaged Release `.app` Full Acceptance Suite (COMPLETED — `1c5e74e`)
- [x] Aligned `openDocument` autosave recovery prompt 1:1 with `workbench.ts` lines 328–345 (`"Autosave load"` / `"A temporary autosave file exists, would you like to load it instead?"` with `Yes`, `No`, and `Cancel` preserving `.tmp` recovery file on cancel, plus scriptable headless `queueRecoveryChoice`).
- [x] Aligned encrypted `.cts` password unlock dialog with `workbench.ts` lines 351–366 so entering an incorrect password displays the error inline and allows immediate retry without dismissing the open flow until unlocked or cancelled.
- [x] Added `PackagedReleaseBundleAcceptanceTests.swift` verifying `codesign --verify --deep --strict`, `Info.plist`, bundled assets, autosave recovery `Yes`/`No`/`Cancel`, encrypted retry->unlock, Lobster scripts, and SVG/PDF/HTML/PNG exports directly against the Release `release/TreeSheets.app/Contents/MacOS/TreeSheets` binary.

## Wave 9 — 1:1 Arrow-Key, macOS Modifier, `ENTERCELL`/`PROGRESSCELL`, `Option+Arrow` Scroll & Immediate First-Responder Focus Parity (COMPLETED)
- [x] **Unbreakable Canvas `firstResponder` Focus**: `MetalCanvasView` automatically claims `window.firstResponder` on mount (`viewDidMoveToWindow`) and pane/tab activation (`applyHostUpdate`); removed SwiftUI `TabChipView` / `SplitDividerView` arrow-key focus stealing; added `WorkbenchState.runCommand` post-action canvas refocus and main-window `NSEvent` local monitor focus guard matching `main.tsx`.
- [x] **1:1 Arrow Keys & macOS `⌘`/`⌃`/`⌥`/`⇧` Modifiers (`tsframe.h`, `menus.ts`, `tutorial-zh.cts`)**:
  - Plain `↑/↓/←/→`: exact cell / thin-line / edge-wrap / `(0,0)` subgrid parent exit (`thin = true` & `thin = false`), and character / wrapped-visual-line caret navigation exiting inline editor at top/bottom visual line.
  - `⇧ + ↑/↓/←/→`: `SUP`/`SDOWN`/`SLEFT`/`SRIGHT` rectangular selection expansion/contraction and text range extension (with backward focus auto-reveal).
  - `⌘ + ↑/↓/←/→` & `⌃ + ↑/↓/←/→`: `MUP`/`MDOWN`/`MLEFT`/`MRIGHT` moving cells/rows/columns in grid mode, and word/visual-line jump in inline edit mode; `+ ⇧` -> `SCUP`/`SCDOWN`/`SCLEFT`/`SCRIGHT`; `⌘⇧A` -> `SCOLS`, `⌘⇧B` -> `SROWS`.
  - `⌥ + ↑/↓/←/→` & `PageUp`/`PageDown` (`Fn+↑/↓`): `AUP`/`ADOWN`/`ALEFT`/`ARIGHT` `±240pt` viewport scrolling (`⌥ + ←/→` word jump when inline editing), `⌥⇧↑/↓` & `⌥+PGUP/PGDN` -> `INCWIDTH`/`DECWIDTH`, `⌘⌥↑/↓` & `⌘⌥+PGUP/PGDN` -> `INCWIDTHNH`/`DECWIDTHNH`, `⇧+PGUP/PGDN` -> `INCSIZE`/`DECSIZE`, `⌘+PGUP/PGDN` -> `ZOOMIN`/`ZOOMOUT`.
  - `Return`/`Enter` -> `ENTERCELL` (commits & advances down onto thin line when editing), `⌘+Return` -> `PROGRESSCELL`, `⌥+Return` -> `ENTERCELL_JUMPTOSTART`, `F2` -> `ENTERCELL_JUMPTOEND`, `F9` -> `WRAP`, `F10`/`⌘F10` -> `FOLD`.
  - Cross-checked 80+ step `NSEvent` sequence step-by-step against `treesheet` via `tsx` (`120/120` XCTests passing, `0` warnings).

## Wave 10 — Localized Canvas Context Menu, `⌘ + Right-Click` Quick Tag Popup, Double/Triple-Click Word-Snap Drag & AppKit Field Transitions (COMPLETED — `8be7dc8`)
- [x] **1:1 Canvas Right-Click & `⌘ + Right-Click` Quick Tag Popup Menu (`Canvas.tsx:682-691`, `workbench.ts:836-849`, `tscanvas.h:244`)**:
  - Disambiguated standard macOS secondary click (`Right-Click` & trackpad `Control + Left-Click`) from Quick Tag Popup (`⌘ + Right-Click`, `⌘ + Control + Left-Click`, physical `⌃ + Right-Click`).
  - Wired `AppMenuController.buildCanvasContextMenu(tagPopup:)` with 100% localized `Edit` / Quick Tag items across `zh_CN`, `zh_TW`, and all 20 bundled `.mo` locales, live `.on`/`.mixed`/`.off` checkmarks, dynamic submenus, and multi-selection preservation.
- [x] **Mouse & Inline Editing Micro-Interactions (`selection.h:91-101`, `Canvas.tsx:610-618`)**:
  - Double-click word selection + drag-after-double-click whole-word boundary snapping, triple-click full-cell selection, in-place caret update preserving uncommitted `editing.changed` (`R001`), and empty-margin click clearing selection while preserving `MetalCanvasView` `firstResponder`.
- [x] **AppKit `WorkbenchTextField` Keyboard & IME Transitions (`FindBarView`, `FormatInspectorView`)**:
  - Protected active Chinese/Japanese IME composition (`!hasMarkedText()`), clean `Shift+Enter` (`SEARCHPREV`), `Tab`/`Shift+Tab` field cycling, `#formula` draft revert on `Escape`/`Tab` vs commit (`=expr` -> `type = 6`) on `Enter` (`123/123` XCTests passing, `0` warnings).

## Wave 5 — Visual Side-by-Side Pixel Audit, Dark Mode Polish & 120Hz Large-Sheet Benchmarks (COMPLETED — `1e070c9`)
- [x] Exact upstream `v2.24.14` root canvas layout dimensions (`tutorial.cts` `729×1921`, `tutorial-zh.cts` `877×1617`, `todo_calendar.cts` `650×703`) and natural-size Vector PDF dimensions (`< 0.25pt` delta vs upstream `wxPdfDC`), Retina 1pt hairline border snapping, luminance-aware CJK/Emoji glyph gamma, and 0-extra-pass GPU shader Dark/Inverted mode preserving natural photos & Color Emojis.
- [x] Profiled and optimized 58,221-cell 6-level nested sheet: **33.4ms** Release layout (**10.1× faster**) and **3.99–4.93ms** 2560×1600 Retina interactive frame time (120Hz ProMotion), plus 2,640+ CJK multi-page `GlyphAtlas` stress test.

## Wave 11 — Unified Clipboard Routing, Shortcut Collisions, `⌥⇧C/T/B/I`, Workbench-Wide `LASTIMAGE` & `COPYBM` Parity (COMPLETED — `a216ed9`)
- [x] Unified `⌘X`/`⌘C`/`⌘⌥C`/`⌘V`/`⌘⇧V`/`⌘⌥V` clipboard routing between `MetalCanvasView` and `WorkbenchState`, honoring `flatCopy`, evaluated formula values, `R027`/`R028` pasteboard safety, and inline cell text selection isolation.
- [x] Eliminated duplicate `CTRL+SHIFT+S` binding (`RESETSIZE` vs `SAVEAS`), fixed all `⌘`/`⌥`/`⇧` modifier collisions in `MetalCanvasView.handleExplicitShortcut`, and wired `⌥⇧C/T/B/I` (`LASTCELLCOLOR`/`LASTTEXTCOLOR`/`LASTBORDCOLOR`/`LASTIMAGE`) cleanly without typing `"Ç"`, `"ˇ"`, `"ı"`, `"ˆ"`.
- [x] Added workbench-wide `lastPicture` across tabs, fixed Swift exclusivity crash in `SheetDocument.repeatLastPicture`, and aligned `COPYBM` selection cropping with `COPYSVG` (`125/125` tests passing).

## Wave 12 — Instant Single-Click/Arrow Metal Selection (`cachedDisplaySheet` Fix), Nested Photo-Cell Selection, Spacebar Non-Lockup & PUA Routing Parity (COMPLETED — `3adb2f6`, `c7de2e0`)
- [x] **Eliminated Stale `cachedDisplaySheet` Selection Freeze (`CanvasInteractionController.swift`)**: Non-IME frames now render directly from live `document.doc` while preserving `O(1)` zero-relayout cache hits; IME preview frames sync live `selection`/`view`, and `foldPeek` invalidates layout cache immediately. First single-click and every `↑`/`↓`/`←`/`→` keypress now render instantaneously on Frame 1 (verified with GPU pixel assertions!).
- [x] **Removed Non-Standard `isSpaceKeyHeld` Space-Pan Lockup (`MetalCanvasView.swift`, `CanvasInteractionController.swift`)**: Pressing `Space` in grid mode now types `" "` (`main.tsx:100` parity) instead of entering Space-pan mode, permanently eliminating the macOS focus-loss / screenshot (`⌘⇧4+Space`) lockup.
- [x] **Exact Interior Photo-Handle Hit-Testing (`LayoutEngine.swift`, `CanvasInteractionController.swift`)**: `hitActivePictureHandle` now hit-tests ONLY the selected cell's own picture frame using `TreeSheets TS`'s interior 3×3 `--hit: min(12px, 25%)` grid (`style.css:206-224`) without recursing into `children` or protruding into child/sibling cells.
- [x] **Inline-Editing Child Cell Selection, Multi-Column Interior Divider Guard, Window-Blur Cleanup & PUA Arrow Routing**: Clicking child cells inside an edited parent selects them immediately; `NSWindow.didResignKeyNotification` / `NSApplication.didResignActiveNotification` clean up dangling drags/IME; macOS PUA function scalars (`0xF700...0xF8FF`) excluded from `isNonASCIIPhysicalCmd`.

## Wave 13 — `PictureResizer` Keyboard Resize, Print Preview Escape Isolation, FormatInspector Custom Color/Image/Symbol & Dialog Focus Parity (COMPLETED — `678e13c`)
- [x] **Wrapped CJK Caret & `PictureResizer` Keyboard/Accessibility Resize**: Aligned `wrapLines` leading-whitespace fallback & empty-lines guard in `TextNavigation.swift`, added `nudgeSelectedPicture(sign:largeStep:)` (`⌘⌥←/→` + `⇧` 10px steps + VoiceOver increment/decrement preserving camera position & per-view scale isolation), and synced UI chrome after long-hold `foldPeek` release.
- [x] **FormatInspector & Toolbar Micro-UX**: Fixed `.custom-color` swatch to apply custom colors directly to targeted cell/text/border (with `Shift+Click` recursive formatting), added localized `Reset`/`Remove` buttons under `Resize in this view…`, `RESIZEVIEW`/`IMGDIM` aliases, `Shift+Click` recursive Symbol insertion + `lastPicture` thumbnail fallback, Formula bar `Escape` direct revert, and outside-click picker dismissal.
- [x] **Print Preview Modal Isolation & Dialog Focus Restoration**: `Escape` closes Print Preview cleanly and restores `MetalCanvasView` `firstResponder`, `⌘P` triggers print, stray keystrokes are blocked while Print Preview is open, and closing any modal dialog reliably restores `MetalCanvasView` focus (`128/128` XCTests passing, `0` warnings).

## Wave 14 — Original C++ TreeSheets (`upstream/src/*`) Metal Visual, Thin-Line Arrow, Hyperlink & Native Tray Parity (COMPLETED — `75a5b75`)
- [x] **Exact C++ Selection Frame, Corner Knob & Hover Rendering (`upstream/src/grid.h:596-625`, `document.h:515-525, 1741-1752`, `cell.h:196-208`)**: Aligned primary 3pt/2pt frame + 2-rect 5×5 corner knob (and L-shaped editing knob), solid 3pt extra-selection frames, thin-border hover shade (`rgba(128,128,128,56/255)` + dashed guide), flat hover shadow, and accent hover highlights for fold/checkbox/note badges.
- [x] **Exact C++ Tiny Micro-Bars, Checkboxes, White-Under-Dashed Grids & Formula Breadcrumbs (`upstream/src/text.h:857-975, 1028-1040`, `grid.h:312-316`, `document.h:454`)**: Aligned search/filter/tag color priority (`0x0000ff` bright red search match, `0xc0c0c0` filtered, word-segmented non-fast tiny spans), checkbox tick polyline & search/filter colors, white underlay beneath dashed inner grid lines on colored parents, and evaluated formula breadcrumbs across Metal, PDF, and SVG.
- [x] **Exact C++ Thin-Line Boundary Arrows & `Cmd+Click` Hyperlinks (`upstream/src/selection.h:314-354`, `document.h:501-505`, `tscanvas.h:268, 283`)**: Removed TS-fork-only `(0,0)` thin-line auto-exit to parent (clamps parallel / wraps perpendicular; `Esc` exits to parent), and aligned hyperlinks to open on `⌘+Click` with live modifier-aware `.pointingHand` cursor.
- [x] **Native macOS `NSStatusItem` Tray (`TOTRAY`/`SINGLETRAY`), Canonical Recent Files, `RELOAD`, & `IMPOPML`/`EXPMD` (`upstream/src/tsframe.h:198-219, 773-782, 2085-2112`)**: Added headless-safe `TrayIconController`, symlink-canonicalized Recent Files dedup & pruning, explicit `RELOAD` command, case-insensitive OPML `_note` import, and formula-evaluated Markdown headings (`130/130` XCTests passing, `0` warnings, `3.74ms` 58k-cell interactive frame time).

## Next Planned Parity Wave (Wave 15)
- [ ] Deep C++ `upstream/src/*` audit of `document.h` / `grid.h` / `tscanvas.h` / `tsframe.h`: hover status-bar preview (`tscanvas.h:102-104`), filter commands (`FILTER5`/`10`/`20`/`50`/`FILTERM`/`FILTERBYCELLBG`/`FILTEREDITRANGE`), `HSWAP`/`HIERARCHIFY`/`FLATTEN`/`COLLAPSE`/`SORT`/`TRANSPOSE`, and `text.h` BiDi/word-boundary/clipboard edge cases.
- [ ] Optional next architecture milestone (pending user confirmation): `TreeSheetsPluginKit` modular plugin SDK + 120Hz Metal GPU hierarchy transition animation plugins (`None / Hero Zoom Morph / Spatial Depth / Crossfade` + runtime-compiled custom `.metal` shaders).
