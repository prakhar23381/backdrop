# Backdrop

A macOS menu-bar app that turns any web page that animates into your **desktop wallpaper, screen saver and lock screen** at once, and switches all three with one click.

| [Shoreline](https://github.com/prakhar23381/glyphscapes/tree/main/shoreline) | [Skyline](https://github.com/prakhar23381/glyphscapes/tree/main/skyline) | [Ginkgo](https://github.com/prakhar23381/glyphscapes/tree/main/ginkgo) |
| --- | --- | --- |
| ![Shoreline](https://raw.githubusercontent.com/prakhar23381/glyphscapes/main/shoreline/preview.gif) | ![Skyline](https://raw.githubusercontent.com/prakhar23381/glyphscapes/main/skyline/preview.gif) | ![Ginkgo](https://raw.githubusercontent.com/prakhar23381/glyphscapes/main/ginkgo/preview.gif) |

*Three wallpapers from [glyphscapes](https://github.com/prakhar23381/glyphscapes), running through Backdrop.*

A wallpaper is just a folder with an `index.html` that draws something moving (canvas, WebGL, SVG, anything driven by `requestAnimationFrame`). Put the folder in a watched directory and it shows up in the menu. Your pages don't need any special code.

## What one click does

| Where | How |
| --- | --- |
| **Desktop** | The page runs live in a window behind your desktop icons, on every display. |
| **Screen saver** | The app copies the page into `Backdrop.saver`, one generic saver that shows whatever wallpaper is active. |
| **Lock screen** | macOS only shows Apple's own wallpaper types on the lock screen. The moving ones are Aerial videos. Backdrop records your page into a seamless looping video and puts it in an Aerial slot of its own, so the lock screen plays your wallpaper. |

The lock-screen video is rendered once per wallpaper in the background and cached. It is rendered again when you edit the page. Until a new video is ready, the lock screen keeps the previous one.

## Install

You need macOS 13 or later on Apple silicon, and the Xcode command-line tools.

```sh
./build.sh install      # ~/Applications/Backdrop.app and ~/Library/Screen Savers/Backdrop.saver
open ~/Applications/Backdrop.app
```

Then do two things, once each:

1. **Screen saver:** System Settings → Screen Saver → choose **Backdrop**.
2. **Lock screen:** pick a wallpaper in the menu once (that creates the Aerial entry), then go to System Settings → Wallpaper → Landscapes and choose **Backdrop**.

The menu shows a "choose Backdrop…" link for each step that isn't done yet.

## Adding wallpapers

Use **More → Add Folder of Wallpapers…** to watch a folder. Every subfolder that contains an `index.html` becomes a wallpaper, including ones you create later. To add one folder on its own, use **More → Add Wallpaper Folder…**.

The menu name comes from the page's `<title>`, up to the first dash: `Shoreline — ASCII waves` is listed as **Shoreline**.

An optional `backdrop.json` next to `index.html` tunes a wallpaper:

```json
{
  "name": "Shoreline",
  "desktopQuery": "lite=1",
  "saverQuery": "",
  "recordQuery": "",
  "lockSeconds": 120
}
```

- `desktopQuery`, `saverQuery`, `recordQuery`: URL query strings added to the page for the desktop, the screen saver and the lock-screen recording.
- `lockSeconds`: length of the lock-screen loop.

## How it works

- **Time control.** Backdrop injects `shared/inject.js` into every page before the page's own scripts run. It takes over `requestAnimationFrame`, `performance.now()` and `Date.now()`, which lets the app:
  - **pause** a page completely (0% CPU) when the desktop is covered, the screen is locked or asleep, or the screen saver is running, and resume it without a jump;
  - **cap the frame rate** (default 20 fps on the desktop);
  - **record frame by frame**: the clock only moves when the recorder steps it, so a slow page still records smoothly.
- **Recording.** An off-screen web view is stepped at 30 fps and snapshotted at the main display's full resolution, then encoded by the hardware HEVC encoder (Main 10, like Apple's Aerials). The last 4 seconds cross-fade into the first 4, so the loop has no visible seam.
- **The Aerial slot.** macOS lists Aerials from `~/Library/Application Support/com.apple.wallpaper/aerials/manifest/entries.json`. Backdrop adds one entry and, on every switch, replaces that entry's video and restarts `WallpaperAgent` so it plays the new one. Apple's own Aerials are left alone. If a macOS update rewrites the manifest, Backdrop adds its entry back the next time you switch.

This relies on undocumented parts of macOS and may need adjusting after major macOS updates.

## Command line

```sh
B=~/Applications/Backdrop.app/Contents/MacOS/Backdrop
$B --list              # wallpapers found, and whether each has a lock video
$B --apply skyline     # switch desktop, screen saver and lock screen (the app must be running)
$B --render skyline    # render a lock-screen video without installing it
$B --login on|off      # Open at Login
```
