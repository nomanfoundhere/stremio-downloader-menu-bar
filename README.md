<p align="center">
  <img src="docs/icon.png" width="128" alt="Stremio Downloader icon">
</p>

<h1 align="center">Stremio Downloader</h1>

<p align="center">A macOS menu bar app that saves the stream playing in Stremio — through <a href="https://github.com/SurgeDM/Surge">Surge</a> or its own built-in downloader.</p>

<p align="center">
  <img src="docs/panel-dark.png" width="330" alt="Stremio Downloader panel in dark mode">
  &nbsp;
  <img src="docs/panel-light.png" width="330" alt="Stremio Downloader panel in light mode">
</p>

Stremio plays everything through a local streaming server on `127.0.0.1:11470`. Stremio Downloader reads what that server is playing, lets you pick the episode or file you want, and downloads it straight from the local server over HTTP — no torrent client, no browser extension, no copy-pasting links.

## Features

- **Live stream list** pulled from Stremio's streaming server: active torrents, episode titles, file sizes and a marker for the file that is currently playing.
- **Keyboard friendly**: ↑/↓ move the selection and scroll the list, Return starts the download, Esc closes the panel.
- **Two download backends**:
  - **Surge** — queues the stream in [Surge](https://github.com/SurgeDM/Surge) with multi-connection downloading and its own TUI queue; starts a headless Surge server automatically if none is running.
  - **Built-in** — downloads directly in the menu bar app with live progress, percentage, size and speed.
- **Download folder** — pick any folder once and it is remembered; reset to `~/Downloads` at any time.
- **Copy Stream URL** — copies the local download link (`http://127.0.0.1:11470/<infoHash>/<fileIndex>?external=1&download=1`) for use in any external download manager.
- **Saved card** — shows the finished file with a Reveal in Finder shortcut.
- Native SwiftUI panel with popover material, dark and light mode support, reduced-motion handling and pointer cursors.

## Requirements

- macOS 13 or later.
- A Stremio app that runs the local streaming server at `127.0.0.1:11470` — Stremio Native, Stremio 5 for macOS, or Stremio Service — playing something from a torrent-based add-on.
- Optional: [Surge](https://github.com/SurgeDM/Surge) installed (`brew install SurgeDM/tap/surge`) for the Surge backend. Without it the app uses the built-in downloader.

## Install

### Download the release

1. Download `StremioDownloader-3.3.zip` from [Releases](https://github.com/nomanfoundhere/stremio-downloader-menu-bar/releases/latest) and unzip it.
2. Drag **Stremio Downloader.app** into `/Applications`.
3. The app is ad-hoc signed but not notarized by Apple, so the first launch is blocked by Gatekeeper. Right-click the app and choose **Open**, or run:

```sh
xattr -dr com.apple.quarantine "/Applications/Stremio Downloader.app"
```

The app lives in the menu bar (no Dock icon, no window at launch).

### Homebrew

```sh
brew tap nomanfoundhere/tap
brew trust nomanfoundhere/tap
brew install --cask nomanfoundhere/tap/stremio-downloader
xattr -dr com.apple.quarantine "/Applications/Stremio Downloader.app"
```

Homebrew no longer offers a flag to skip the Gatekeeper check, so after installing or upgrading this unsigned build, clear the quarantine attribute as shown or right-click the app and choose **Open** on first launch.

### Build from source

Xcode command line tools required:

```sh
git clone https://github.com/nomanfoundhere/stremio-downloader-menu-bar.git
cd stremio-downloader-menu-bar
./build_app.sh
ditto "Stremio Downloader.app" "/Applications/Stremio Downloader.app"
open -g "/Applications/Stremio Downloader.app"
```

`build_app.sh` compiles the app, copies `Info.plist` and `AppIcon.icns`, and ad-hoc signs the bundle.

## Usage

1. Start playing something in Stremio. Its streaming server must be running.
2. Click the download-arrow icon in the menu bar. The panel lists the active torrent and its files.
3. Pick the episode or file you want — click it or move with ↑/↓.
4. Press **Download** (or Return). With **Surge** selected it is queued in Surge and tracked in the panel; with **Built-in** selected it downloads in the app. Both show live progress, and finished files get a **Saved** card with **Reveal**.
5. Under **Saving**, switch between Surge and Built-in, or change the download folder.

**Copy Stream URL** copies the direct local HTTP link if you would rather hand it to another download manager.

## How it works

- The app reads active torrents and their files from Stremio's streaming server at `http://127.0.0.1:11470/stats.json`.
- A download URL is built as `http://127.0.0.1:11470/<infoHash>/<fileIndex>?external=1&download=1`. The server streams the file over HTTP and answers with `Content-Disposition: attachment` and the real filename.
- For Surge, the app calls `surge add <url> --output <folder> --output-version 1` and polls `surge ls --output-version 1` while the panel is open. If no Surge server is running, it starts a headless one in the background.
- The built-in backend uses `URLSession` against the same local URL.
- Downloaded file names, stream labels and episode titles come from the torrent metadata reported by the streaming server.

## Project layout

- `main.swift` — app delegate, dropdown panel, SwiftUI views and download model.
- `Core/StremioCore.swift` — pure logic for parsing the streaming server, formatting names, selection, backends and Surge reconciliation.
- `Info.plist`, `build_app.sh`, `make_icon.py`, `AppIcon.icns` — bundle metadata, build script and icon sources.
- `docs/` — README images.

## License

[MIT](LICENSE).

## Notes

- This is an unofficial companion app and is not affiliated with Stremio.
- It does not provide or host any content; it downloads whatever your own add-ons and streams provide through Stremio's local server.
- The streaming server has to be running (Stremio open) while a download runs, since the download is served from it.
