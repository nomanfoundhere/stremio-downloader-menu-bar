# Stremio Downloader

A macOS menu bar app that saves the stream playing in Stremio Native (or any Stremio app that runs the local streaming server at `127.0.0.1:11470`). It reads active torrents and their files from the server's `/stats.json`, then downloads the selected episode through [Surge](https://github.com/SurgeDM/Surge) or the built-in URLSession downloader into a folder you choose.

## Features

- Custom SwiftUI dropdown panel under the menu bar icon (popover material, auto-sizing, closes on outside click or Escape).
- Stream card with the active torrent and its episodes (`S01E05 — Balloonenstein · 138.7 MB`), selected-row pill, play marker and pointing-hand cursor.
- Arrow keys move the selection and scroll the list; Return starts the download; Escape closes the panel.
- **Download** saves the selected episode via Surge (`surge add <url> --output <folder> --output-version 1`, starting a headless Surge server if none is running) or the built-in downloader, with live progress cards and a Saved card with Reveal.
- **Copy Stream URL** copies the local download URL (`http://127.0.0.1:11470/<infoHash>/<fileIndex>?external=1&download=1`).
- **Saving** card: backend choice (Surge / Built-in) and download folder (default `~/Downloads`, custom folder remembered, reset to default).
- Offline and nothing-playing notice cards.

## Build

Requires macOS 13+ and the Xcode command line tools (Swift 6).

```sh
./build_app.sh
ditto "Stremio Downloader.app" "/Applications/Stremio Downloader.app"
open -g "/Applications/Stremio Downloader.app"
```

`build_app.sh` compiles `main.swift` and `Core/StremioCore.swift`, copies `Info.plist` and `AppIcon.icns`, and ad-hoc signs the bundle. `make_icon.py` regenerates `AppIcon.icns` (run with `uv run --with pillow python3 make_icon.py`).

## Tests

Pure logic lives in `Core/StremioCore.swift` and is shared by the app and a Tear model-test host in `TearHost/`. Three model tests drive it:

- `selection` — stats parsing, highlighted row equals the download target, arrow-key movement, copied URL.
- `saving` — backend routing, Surge add receipts and list reconciliation, in-app downloads, Saved/error state.
- `restart` — persisted backend/folder/Surge jobs across relaunch, transient state dropped on launch, a list poll overlapping a new submission.

```sh
swift build -j 2
npx -y @anomaly/tear@latest test --host .build/debug/stremio-tear-host --runs 500
```

Add `--test selection|saving|restart` to run one test, or `--replay <tpbt1_…>` to reproduce a saved failure.

## Layout

- `main.swift` — app delegate, panel, SwiftUI views, model.
- `Core/StremioCore.swift` — pure logic shared with the tests.
- `TearHost/` — fixtures, hosts and Tear model tests.
- `Info.plist`, `build_app.sh`, `make_icon.py`, `AppIcon.icns`.
