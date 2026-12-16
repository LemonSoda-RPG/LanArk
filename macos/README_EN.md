<p align="center">
  <img src="../AppScope/resources/base/media/foreground.png" alt="LanArk" width="128" height="128">
</p>

# LanArk for macOS

[简体中文](README.md) · [Project overview](../README_EN.md) · [Releases](https://github.com/LemonSoda-RPG/LanArk/releases)

LanArk is a native SwiftUI reader for LANraragi on **macOS 14 Sonoma or later**. To get started, you need access to a LANraragi server and its API key if authentication is enabled.

## Install and connect

1. Open [Releases](https://github.com/LemonSoda-RPG/LanArk/releases) and choose a macOS release. Download the file named `LanArk-macOS-<version>.dmg`.
2. Open the disk image, drag **LanArk** into **Applications**, then launch it from Applications. If you prefer to compile the app, follow [Build from source](#build-from-source).
3. In **Settings**, enter the server URL, including `http://` or `https://`. Use `http://localhost:3000` if the server runs on this Mac at port 3000. For another computer, use its network address, such as `http://192.168.1.10:3000`.
4. Enter the API key if required, then click **Verify and Save**. Once the connection succeeds, the library loads your covers. You can save multiple servers and switch between them in Settings.

## Browse and organize

- **Find an archive** by title or tag. Use reading history to resume a book, filter for unfinished titles, or open a random selection.
- **Customize the library** with grid or list view, automatic sizing or 2–12 columns, adjustable margins, and five color themes.
- **Organize favorites** by linking a server bookmark category. Right-click an archive to add it to or remove it from a category. Deleting an archive from the server affects other clients too.
- **Read a series** by opening a Tankoubon collection in the sidebar. Reorder its volumes or use the previous and next volume controls in the reader.
- **Read offline** by downloading an archive while connected. Check Download Manager for incomplete pages before going offline. Open the archive from Downloads. Temporary reader images are separate from saved downloads.

## Read an archive

Move the pointer to the top of the window to reveal the toolbar. Click the center of the page to keep the controls visible, then click again to hide them.

| Mode | How to use it |
| --- | --- |
| Single page | View one page at a time. Pinch to inspect details. |
| Two pages | View facing pages together. Choose the reading direction to match the original spread. |
| Continuous | Scroll vertically through consecutive pages. |
| Guided panels | Step through enlarged panels with the page controls. Switch to the full page to see the panel outlines. |

Use the left thumbnail sidebar to jump to a page. Drag its divider to resize the previews. The right sidebar lets you manage chapter entries and add, edit, or remove page notes (Stamps).

### Guided panels

If panels appear in the wrong order, switch between right-to-left and left-to-right reading in the toolbar. For artwork spanning several panels, select **Full Page** to see the composition, then switch back to **Panel** to continue.

LanArk uses local image processing when a Core ML model is unavailable. For optional RF-DETR detection, quit LanArk and run the following from the source checkout’s `macos` directory.

```bash
bash install_rfdetr_model.sh
```

The [installer](install_rfdetr_model.sh) downloads about 58 MB from Hugging Face. It uses `uv` if available. Otherwise it uses Python 3 and pip to install `huggingface_hub`.

The script replaces the existing RF-DETR model in `~/Library/Application Support/LanArk/Models/`. If `dist/LanArk.app` exists, it also updates the bundled model and signs that local build again. Relaunch LanArk when the script finishes.

## Keyboard shortcuts and gestures

| Action | Shortcut or gesture |
| --- | --- |
| Refresh the library | ⌘R |
| Open history / random selection / settings | ⌘Y / ⇧⌘D / ⌘, |
| Turn pages | Left and right arrows, A and D, click either side, or swipe horizontally with two fingers |
| Advance | Space |
| Zoom in / out / reset | + / − / 0, or pinch to zoom |
| Toggle thumbnails | T |
| Return to the library | Esc or a one-finger force click on a supported trackpad |

## Build from source

Press **⌘Space**, search for **Terminal**, and open it. Run `swift --version` to check for Swift 5.10 or later. If the developer tools are missing, run `xcode-select --install`, finish the installation, and check again.

From the repository root, run these commands.

```bash
cd macos
bash build_app.sh
open dist/LanArk.app
```

The [build script](build_app.sh) creates a locally signed app and a versioned disk image in `dist/`. To install it, open the disk image and drag LanArk into Applications.

For an app-only build, use `bash build_app.sh --no-dmg`. For development, run `swift run` from `macos/` or open [Package.swift](Package.swift) in Xcode and choose **Run**.

## Troubleshooting and updates

- **Connection fails** — Open the server URL in a browser on the same Mac. If the server responds with HTTP 401 or 403, check the API key and account permissions. The sidebar’s diagnostic log can help identify the failed request.
- **macOS cannot verify the developer** — Check the download source before proceeding. For a build you trust, look for **Open Anyway** in **System Settings → Privacy & Security** after attempting to open it.
- **Force click does nothing** — Check **System Settings → Trackpad → Point & Click → Force Click and haptic feedback**. Press Esc if the trackpad lacks Force Touch.
- **Update LanArk** — Quit the app and replace it in Applications with the new macOS release. For a source build, update your checkout and rerun the build script before replacing the installed copy.
