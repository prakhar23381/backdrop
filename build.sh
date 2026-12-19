#!/bin/zsh
# Builds Backdrop.app and Backdrop.saver into ./build.
#   ./build.sh           build only
#   ./build.sh install   build, then install the app to ~/Applications and the saver to ~/Library/Screen Savers
set -euo pipefail

ROOT=${0:A:h}
OUT=$ROOT/build
TARGET=arm64-apple-macos13.0

rm -rf "$OUT"
mkdir -p "$OUT"

# ---- app ----
APP="$OUT/Backdrop.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$ROOT/app/Info.plist" "$APP/Contents/"
cp "$ROOT/shared/inject.js" "$APP/Contents/Resources/"
swiftc -O -module-name Backdrop -target $TARGET -o "$APP/Contents/MacOS/Backdrop" "$ROOT/app/main.swift" \
  -framework AppKit -framework WebKit -framework AVFoundation -framework VideoToolbox -framework ServiceManagement
codesign --force --sign - "$APP"

# ---- screen saver (its web/ folder is filled in by the app when you pick a wallpaper) ----
SAVER="$OUT/Backdrop.saver"
mkdir -p "$SAVER/Contents/MacOS" "$SAVER/Contents/Resources/web"
cp "$ROOT/saver/Info.plist" "$SAVER/Contents/"
cp "$ROOT/shared/inject.js" "$SAVER/Contents/Resources/"
cp "$ROOT/saver/placeholder.html" "$SAVER/Contents/Resources/web/index.html"
swiftc -O -module-name BackdropSaver -target $TARGET -emit-executable -Xlinker -bundle \
  -o "$SAVER/Contents/MacOS/Backdrop" "$ROOT/saver/BackdropSaverView.swift" -framework ScreenSaver -framework WebKit
codesign --force --sign - "$SAVER"

echo "built: $APP"
echo "built: $SAVER"

if [[ "${1:-}" == "install" ]]; then
  mkdir -p "$HOME/Applications" "$HOME/Library/Screen Savers"
  pkill -x Backdrop || true
  rm -rf "$HOME/Applications/Backdrop.app"
  cp -R "$APP" "$HOME/Applications/"
  # keep the wallpaper the app already copied into an installed saver
  if [[ -d "$HOME/Library/Screen Savers/Backdrop.saver/Contents/Resources/web" ]]; then
    rm -rf "$SAVER/Contents/Resources/web"
    cp -R "$HOME/Library/Screen Savers/Backdrop.saver/Contents/Resources/web" "$SAVER/Contents/Resources/"
    codesign --force --sign - "$SAVER"
  fi
  rm -rf "$HOME/Library/Screen Savers/Backdrop.saver"
  cp -R "$SAVER" "$HOME/Library/Screen Savers/"
  echo "installed: ~/Applications/Backdrop.app"
  echo "installed: ~/Library/Screen Savers/Backdrop.saver"
fi
