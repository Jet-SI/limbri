<p align="center">
  <img src="assets/brand/AppIcon.svg" width="96" height="96" alt="">
</p>

<h1 align="center">Limbri · 枝序</h1>

<p align="center">
  <strong>Where ideas branch out.</strong><br>
  A native Mac mind mapping app written in <a href="https://github.com/anomalyco/blood">Blood</a>.<br>
  Edit offline, no account required.
</p>

<p align="center">
  <a href="#quick-start">Quick start</a> ·
  <a href="#why-blood">Why Blood</a> ·
  <a href="docs/images/templates-en.png">Template gallery</a> ·
  <a href="#files-and-privacy">Files and privacy</a> ·
  <a href="README.zh-CN.md">简体中文</a>
</p>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/editor-dark-en.png">
  <img src="docs/images/editor-en.png" width="100%" alt="Limbri with a four-branch map, its outline on the left and style controls for the selected topic on the right.">
</picture>

## Quick start

**[Download v0.0.7 preview (DMG)](https://github.com/Jet-SI/limbri/releases/download/v0.0.7/Limbri-0.0.7-macOS-arm64.dmg)** · Apple Silicon · macOS 15 or later

Open the DMG, drag Limbri to Applications, then eject the disk image and launch Limbri. This preview is ad hoc signed and has not been notarized by Apple. macOS may block it from opening. [Release notes](https://github.com/Jet-SI/limbri/releases/tag/v0.0.7)

Limbri follows your Mac’s language by default. Press <kbd>⌘,</kbd> and choose **General → Language → English**. In the Chinese interface, choose **常规 → 语言 → English**. Switching languages leaves existing maps unchanged.

<details>
<summary>Run or package from source</summary>

Install Xcode Command Line Tools, download or clone the source, then run this command from the project root.

```sh
./scripts/blood run
```

The first run downloads Blood 0.0.26, verifies its checksum, and installs it under `target/blood-sdk/` in the project. Run the command again to resume an interrupted download.

To use a local SDK, download the [macOS arm64 archive](https://github.com/anomalyco/blood/releases/download/v0.0.26/blood-0.0.26-macos-arm64.tar.gz) and leave it compressed.

```sh
LIMBRI_BLOOD_ARCHIVE="$HOME/Downloads/blood-0.0.26-macos-arm64.tar.gz" ./scripts/blood run
```

Run `./scripts/package-macos-dmg.sh` to build a DMG in `target/blood/`.

</details>

### Turn three lines into a branch

Choose **File → Open Sample Map**. Under **Inspiration**, click **Collect notes**. Copy these lines and press <kbd>⌘V</kbd>.

```text
Interview recordings
Field photos
Reading notes
```

Each line becomes a child topic. To share just this branch, right-click **Collect notes** and choose **Share Branch… → Export PNG**.

<p align="center">
  <img src="docs/images/branch-en.png" width="630" alt="The exported branch with Interview recordings, Field photos and Reading notes under Collect notes.">
</p>

## Write with the keyboard, organize on the canvas

**Branch editing** — Move or copy several branches at once, or paste an indented Markdown outline. Press <kbd>⌘1</kbd> for the floating outline, <kbd>⌘3</kbd> for the minimap, <kbd>⌘4</kbd> to focus on a branch, and <kbd>⌘5</kbd> for the AI sidebar. Double-click a title to format selected text. Save palettes and styles locally to reuse them across maps.

The packaged app supports signed in-app updates. Go to **Settings → About** to check manually or enable checks at launch and every 24 hours. **Settings → Release Notes** works offline. If you use v0.0.2 or earlier, install this version manually once.

- **Keep typing.** Press <kbd>Tab</kbd> for a child or <kbd>Return</kbd> for a sibling. Drag a branch to move it, or draw a selection around several topics to style them together.
- **Change the view.** Combine 18 layouts with 8 palettes. Connect topics across branches, draw a boundary around a group, or give it a summary.
- **Find your place.** Keep several sheets in one file. Press <kbd>⌘F</kbd> to search titles, notes, links, and tags across sheets. Press <kbd>⇧⌘0</kbd> to fit the map in the window.
- **Revisit earlier work.** Press <kbd>⌘S</kbd> to save locally. Open **File → Version History…** to restore a previous version. After an unexpected exit, Limbri can recover confirmed edits.

## Why Blood

Limbri uses [Blood](https://github.com/anomalyco/blood/blob/v0.0.26/README.md) for everything from the topic tree to the editor interface. Blood checks ownership at compile time and compiles to native Apple Silicon code that runs without a garbage collector.

**A small native app.** In v0.0.3 the executable is about **2.5 MB**. The full `Limbri.app` bundle, including the updater, icons and templates, is about **6.5 MB**. The built app runs without the Blood SDK. AppKit handles windows, text input, and the clipboard.

**Pan without recalculating the tree.** Limbri computes topic positions in Blood. When you pan or zoom, the [canvas](src/ui/canvas.blood) reuses the [layout](src/editor/layout.blood) and skips offscreen topics and connectors before sending drawing commands to macOS.

**Editor logic you can test in isolation.** Blood marks functions that need the [Mac service](src/macos/platform.blood) with `needs { Mac }`. You can test whether the [topic tree](src/model/tree.blood) allows a branch to move under another topic without opening a window.

**A readable file format.** Blood derives JSON readers and writers from the [document types](src/model/document.blood). Limbri stops when it encounters an unknown field or unsupported format version, so a later save won't silently discard unfamiliar data.

<details>
<summary>Measure the app and run the canvas benchmark</summary>

Run from the repository root. Sizes above use decimal MB and sum the bytes of files in the bundle, excluding the build toolchain. Signing and OS versions can affect the result.

```sh
./scripts/package-macos-app.sh
app=target/blood/Limbri.app
stat -f%z "$app/Contents/MacOS/Limbri"
find "$app" -type f -exec stat -f%z {} + | awk '{total += $1} END {print total}'
"$app/Contents/MacOS/Limbri" --bench
```

The [benchmark](src/diagnostics/smoke.blood) tests panning, zooming, drag selection, and panning with all topics selected on maps of 13, 101, 1,001, 5,000, and 10,000 topics. Each case warms up for 5 frames and reports median and P95 times over 21 frames. The measurements cover Blood drawing commands and AppKit bitmap rendering. Window compositing and input latency are outside the test.

</details>

## Files and privacy

| Action | Formats |
| --- | --- |
| Open and save | `.limbri` (versioned JSON) |
| Import | Markdown outlines, OPML, mind map archives |
| Export a sheet or a single branch | PNG, PDF, SVG, Markdown outlines |

**Importing maps.** Limbri reads mind map archives with `content.json` at the root. Review the import report and save a new `.limbri` file. The source stays untouched. Comments, floating topics, and some formatting may be lost. Encrypted and legacy XML-only files are unsupported. Try the preview on a copy of important maps first.

**Local data.** Version history and recovery copies contain unencrypted document content. They live under `~/Library/Application Support/Limbri/Blood/`.

**Optional AI.** AI is off by default. Connect your own endpoint, select a topic and press <kbd>⌘5</kbd>. Ask follow-up questions, rewrite a title, organize branches or create a map from text. A new discussion includes only the selected title by default. Click the eye to review the request or press <kbd>⌘↩</kbd> to send it directly. You choose which changes to apply. Limbri stores your API key in the macOS Keychain.

## Contributing

[How to contribute](CONTRIBUTING.md#contributing-in-english) · [Changelog](CHANGELOG.md) · [Source guide](src/README.md) · [Design guidelines](DESIGN.md) · [Roadmap](docs/roadmap.md) · [Packaging](docs/macos-packaging.md) (in Chinese)

```sh
./scripts/blood lint
./scripts/blood verify
python3 scripts/verify-blood-compat.py
```

Window tests need a logged-in macOS desktop session. Local builds are ad hoc signed and have not been notarized. When opening an issue, please include your macOS version, steps to reproduce, and the expected result. Use a minimal example without personal information.

## License

Limbri is available under the [MIT License](LICENSE). See the [Kubai Icons license](third_party/kubai-icons-LICENSE) and [third-party notices](third_party/kubai-icons-THIRD-PARTY-NOTICES.txt) for the icons.
