# Preview3MF

[![Download](https://img.shields.io/github/v/release/cavoco/Preview3MF?label=Download&sort=semver)](https://github.com/cavoco/Preview3MF/releases/latest)
[![Website](https://img.shields.io/badge/Website-cavoco.github.io%2FPreview3MF-blue)](https://cavoco.github.io/Preview3MF/)

A macOS Quick Look extension for **.3mf files** (3D Manufacturing Format) and sliced **G-code** (`.gcode`, PrusaSlicer's `.bgcode`, Bambu Studio's `.gcode.3mf`). Press Space on one in Finder to see a 3D preview of the model, or of the print layer by layer — no slicer needed.

<p align="center">
  <img src="docs/preview.png" alt="Preview3MF showing a multi-colour knitted reindeer on a build-plate grid in Quick Look" width="700">
</p>

<p align="center">
  <img src="docs/gcode-preview.png" alt="Preview3MF showing a sliced 3DBenchy from a .gcode.3mf file in Quick Look, with the layer slider, plate paging and print details" width="700">
</p>

## Features

- **Quick Look integration** — press Space in Finder to preview `.3mf` files
- **3D rendering** with SceneKit — proper lighting, shading, and materials
- **Build plate** — Bambu Studio / OrcaSlicer / PrusaSlicer projects sit on the printer's real bed, sized
  from the project's bed shape; other files get a grid scaled to the model's footprint.
  Either way it turns with the model like a turntable
- **Auto-rotating model** — spins around the vertical axis so you can see all sides, with a
  pause/resume button to freeze it at any angle
- **Interactive controls** — orbit and zoom with your mouse/trackpad in the preview
- **Model info overlay** — triangle count, object count, and dimensions parsed from the file,
  plus the print profile for Bambu Studio / OrcaSlicer / PrusaSlicer projects (printer, nozzle, layer
  height, filament, infill, supports) and, once a plate has been sliced, its estimated print
  time and filament weight
- **Color support** — renders per-object/per-triangle colors from both `<basematerials>`
  and the 3MF Materials & Properties extension (`<m:colorgroup>`), with or without a
  namespace prefix
- **Painted colours** — colours brushed onto a model in Bambu Studio, OrcaSlicer or PrusaSlicer show up,
  following the brush even where paint covers only part of a triangle
- **Per-part filament** — parts of one object set to different filaments in Bambu Studio,
  OrcaSlicer or PrusaSlicer each show in their own colour; modifiers and negative parts are left out
- **Light and dark mode** — preview and host app follow the system appearance; light mode uses
  a grey backdrop so pale models stay visible
- **Finder thumbnails** — rendered icons for `.3mf` and `.gcode` files, reusing the slicer's embedded preview when available
- **G-code previews** — press Space on a `.gcode` file from PrusaSlicer, Bambu Studio, OrcaSlicer or Cura
  to see the toolpath drawn as printed lines, coloured by feature (walls, infill, supports) the way the
  slicer shows it, or by filament for a multi-colour print. A slider down the right edge scrubs through
  the print layer by layer (drag it, or scroll over it), and the info line shows the slicer, layer
  count, size, estimated time and filament, and the print profile. Very large prints are thinned to
  stay quick, and say so. PrusaSlicer's binary `.bgcode` works too, and so do Bambu Studio's sliced
  `.gcode.3mf` files (what goes to the printer), which hold the print and no model; one with
  several plates pages through their prints
- **Multi-object support** — handles files with multiple mesh objects (Bambu Studio, PrusaSlicer, etc.)
- **Slicer project files** — reads Bambu Studio / OrcaSlicer projects properly: filament
  colours per object, one build plate at a time rather than every plate at once, and boolean
  "negative parts" left out of the render
- **Plate paging** — multi-plate projects show a `‹ Plate 1/3 ›` control, named where the
  slicer named the plate. In the app window the left/right arrow keys work too; in Quick
  Look they don't, because the preview panel uses them to step through the Finder selection
- **Large projects** — only the plate on screen is parsed, the next one is loaded ahead of
  time, and ZIP64 packages open
- **Drag-and-drop** — drop `.3mf` or G-code files (`.gcode`, `.bgcode`, sliced `.gcode.3mf`) into the
  host app for inline preview, with the same layer slider and plate paging
- **Info on or off** — the ⓘ button, or **View → Hide Model Info** (⌘I) in the app; the app's choice
  also decides whether Space-bar previews open with the info showing
- **Languages** — English, German, Dutch, French, Spanish, Italian, Portuguese (Portugal and Brazil), Russian, Turkish,
  Finnish, Afrikaans and Simplified Chinese, following your Mac's language
- **Automatic updates** — signed updates delivered through Sparkle
- **Help links** — star the project or report a problem from the Help menu or the foot of the
  window; a report opens a GitHub issue with the app and macOS versions filled in

## Installation

1. Download the latest release (or build from source) and move `Preview3MF.app` to
   `/Applications` — or, with [Homebrew](https://brew.sh), run
   `brew install --cask cavoco/tap/preview3mf`
2. Launch it once — this registers the Quick Look extensions
3. Go to **System Settings → General → Login Items & Extensions**, click the ⓘ next to **Preview3MF**
   (on macOS 13 and 14: **Privacy & Security → Extensions → Quick Look**) and make sure **both** are enabled:
   - **PreviewExtension** — the 3D preview shown when you press Space
   - **ThumbnailExtension** — the rendered icon shown in Finder
4. That's it — press Space on any `.3mf` file in Finder, or just look at the icons

> **Tip:** If Quick Look doesn't pick it up immediately, run `qlmanage -r` in Terminal to reset the Quick Look cache.

## Updates

From v1.0.18 onward the app updates itself. It checks daily and you can ask any
time with **Preview3MF → Check for Updates…**. Updates are downloaded from the
GitHub release and verified against an EdDSA signature before installing, so a
tampered download is rejected.

Running v1.0.17 or earlier? Those builds predate Sparkle, so download v1.0.18
manually once — after that it's automatic.

## Building from Source

Requires Xcode 15+ and macOS 13+.

```bash
git clone https://github.com/cavoco/Preview3MF.git
cd Preview3MF
xcodebuild -scheme Preview3MF -configuration Release build
```

Or open `Preview3MF.xcodeproj` in Xcode and hit Cmd+R.

### Testing updates from a local build

Local builds can't check for updates out of the box. Sparkle ships its helpers
(`Updater.app`, `Autoupdate`, the XPC services) ad-hoc signed, and Sparkle refuses
to use helpers whose team identifier doesn't match the host app — it reports
"An error occurred in retrieving update information". Release builds are fixed up
by the release workflow; local builds need it done by hand:

```bash
./scripts/sign_sparkle.sh /path/to/Preview3MF.app \
  "$(security find-identity -v -p codesigning | grep 'Apple Development' | head -1 | awk -F'"' '{print $2}')"
```

This isn't an Xcode build phase because the project enables
`ENABLE_USER_SCRIPT_SANDBOXING`, under which `codesign` can't modify the app
bundle — and the phase fails silently rather than erroring.

## How It Works

`.3mf` files are ZIP archives containing XML model data. The extension:

1. Extracts all `.model` files from the archive (using [ZIPFoundation](https://github.com/weichsel/ZIPFoundation), from a [fork](https://github.com/cavoco/ZIPFoundation) with a ZIP64 fix)
2. Parses `<vertex>`, `<triangle>`, `<build>` items, materials, and metadata from the XML
3. Resolves `<component>` references so assembly objects expand to their part meshes with composed transforms
4. Builds SceneKit geometry with per-face normals for flat shading, applying each build item's transform
5. Renders with a 3-point lighting setup, a build-plate grid, and an auto-framed camera

For Finder **thumbnails**, slicers usually bake a rendered PNG into the package — the thumbnail
extension reuses that embedded image as a fast path and only falls back to SceneKit rendering when
none is present.

**G-code** is read line by line: only moves that extrude are kept (arcs are flattened), grouped into
layers by the slicer's layer-change comments, with each line's feature taken from its `;TYPE:` label.
Each extrusion is drawn as a short tube one line wide and one layer tall, all in a single geometry,
so scrubbing the layer slider just draws fewer of its triangles. G-code thumbnails use the picture
the slicer embeds at the top of the file, and draw the toolpath when there isn't one.

## Project Structure

```
├── Preview3MF/              # Host app (SwiftUI)
│   ├── Preview3MFApp.swift
│   └── ContentView.swift    # Drag-and-drop preview UI
├── PreviewExtension/        # Quick Look preview extension (Space to preview)
│   ├── PreviewViewController.swift
│   └── Info.plist           # UTI + QL config
├── ThumbnailExtension/      # Quick Look thumbnail extension (Finder icons)
│   └── ThumbnailProvider.swift
└── Shared/                  # Used by all targets
    ├── ThreeMFParser.swift  # ZIP extraction, XML parsing, metadata, embedded thumbnails
    ├── GCodeParser.swift    # G-code → toolpath, layers, print details, embedded thumbnails
    ├── ToolpathGeometry.swift # Toolpath → printed-line geometry
    └── SceneBuilder.swift   # Mesh → SCNScene with lighting and build-plate grid
```

## Landing Page

The [website](https://cavoco.github.io/Preview3MF/) is served from `docs/`, in several languages,
and built from `site/`:

- `site/template.html` is the page, with a `{{key}}` wherever there is text
- `site/i18n/en.json` holds the English text, and `site/i18n/<language>.json` each translation
- `scripts/build_site.py` writes `docs/index.html`, `docs/<language>/index.html` and the sitemap
- further pages, such as the G-code viewer page, have a template in `site/` and their own folder of text
  under `site/i18n/`; the script builds one in each language that has a file there

Edit the template or the JSON, never the pages in `docs/`, then run `scripts/build_site.py`. Once the change
is pushed and live, `scripts/indexnow.py` tells Bing and Yandex which pages to read again.
Text a language hasn't translated yet is shown in English, and the script lists it.

## Changelog

Full history and downloads are on the [Releases page](https://github.com/cavoco/Preview3MF/releases). Recent highlights:

- **v1.2.3** — Brazilian Portuguese
- **v1.2.2** — G-code opens in the app window too, with the layer slider and plate paging; every sliced `.gcode.3mf` gets a Finder icon
- **v1.2.1** — Bambu Studio's sliced `.gcode.3mf` files, with plate paging; Russian and Turkish; translucent filaments no longer draw invisible
- **v1.2.0** — binary G-code (`.bgcode`); PrusaSlicer parts in their own filament colours; View → Hide Model Info (⌘I); eight new languages
- **v1.1.0** — G-code previews and Finder thumbnails, with a layer slider
- **v1.0.27** — painted colours from Bambu Studio / OrcaSlicer; grey backdrop in light mode; Finder thumbnails fill the whole card
- **v1.0.26** — large projects load faster (only the shown plate is parsed); ZIP64 packages open; filament colours no longer washed out
- **v1.0.25** — estimated print time and filament weight per sliced plate, with a per-filament breakdown
- **v1.0.24** — build plate drawn at the printer's real bed size; Quick Look works when Bambu Studio or Shapr3D has claimed `.3mf`
- **v1.0.23** — print profile in the info overlay; pause/resume for the auto-rotation; build plate turns with the model
- **v1.0.21** — Bambu Studio / OrcaSlicer projects: filament colours, one plate at a time, `‹ Plate 1/3 ›` paging
- **v1.0.18** — automatic updates through Sparkle
- **v1.0.17** — scroll-wheel zoom in the 3D preview and host app

## License

MIT

