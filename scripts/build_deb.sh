#!/usr/bin/env bash
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")" && cd .. && pwd)"

UNAME_M=$(uname -m)
if [ "$UNAME_M" = "arm64" ] || [ "$UNAME_M" = "aarch64" ]; then
  FLUTTER_ARCH="arm64"
  ARCH="arm64"
else
  FLUTTER_ARCH="x64"
  ARCH="amd64"
fi

BUILD_DIR="$PROJECT_DIR/build/linux/$FLUTTER_ARCH/release/bundle"
DEB_ROOT="$PROJECT_DIR/build/deb"
DEB_CONTROL="$DEB_ROOT/DEBIAN"
DEB_OUT="$PROJECT_DIR/build"
VERSION=$(grep '^version:' "$PROJECT_DIR/pubspec.yaml" | awk '{print $2}' | tr -d '"')
BINARY=$(grep '^name:' "$PROJECT_DIR/pubspec.yaml" | awk '{print $2}')
NAME="cloudflare-manager"

echo "=== Building Flutter Linux release ==="
cd "$PROJECT_DIR"
flutter build linux --release

if [ ! -d "$BUILD_DIR" ]; then
  echo "ERROR: Build directory not found: $BUILD_DIR"
  exit 1
fi

echo "=== Preparing .deb structure ==="
rm -rf "$DEB_ROOT"
mkdir -p "$DEB_CONTROL"
mkdir -p "$DEB_ROOT/usr/lib/$NAME"
mkdir -p "$DEB_ROOT/usr/bin"
mkdir -p "$DEB_ROOT/usr/share/applications"
mkdir -p "$DEB_ROOT/usr/share/icons/hicolor/256x256/apps"
mkdir -p "$DEB_ROOT/usr/share/doc/$NAME"

echo "=== Copying application files ==="
cp -r "$BUILD_DIR"/* "$DEB_ROOT/usr/lib/$NAME/"

echo "=== Copying web dashboard ==="
if [ -d "$PROJECT_DIR/web/dist/browser" ]; then
  mkdir -p "$DEB_ROOT/usr/lib/$NAME/web/dist"
  cp -r "$PROJECT_DIR/web/dist/browser" "$DEB_ROOT/usr/lib/$NAME/web/dist/"
  echo "  Web dashboard included"
else
  echo "  Web dist not found at web/dist/browser — run 'cd web && npm run build' first"
fi

echo "=== Copying icon ==="
ICON_DIR="$PROJECT_DIR/macos/Runner/Assets.xcassets/AppIcon.appiconset"
if [ -d "$ICON_DIR" ]; then
  declare -A SIZE_MAP=(
    [16]="app_icon_16.png"
    [32]="app_icon_32.png"
    [64]="app_icon_64.png"
    [128]="app_icon_128.png"
    [256]="app_icon_256.png"
  )
  for size in "${!SIZE_MAP[@]}"; do
    src="$ICON_DIR/${SIZE_MAP[$size]}"
    if [ -f "$src" ]; then
      mkdir -p "$DEB_ROOT/usr/share/icons/hicolor/${size}x${size}/apps"
      cp "$src" "$DEB_ROOT/usr/share/icons/hicolor/${size}x${size}/apps/$NAME.png"
      echo "  Copied ${size}x${size}"
    fi
  done
else
  echo "  WARNING: No macOS icon set found, menu entry will be blank"
fi

echo "=== Creating launch script ==="
cat > "$DEB_ROOT/usr/bin/$NAME" << LAUNCH
#!/bin/sh
# cloudflare-manager — forwards all args to the binary
# CLI: status, api-key, install-service, --version
# Daemon: daemon start
# GUI: (no args) or --hidden

if [ "\$1" = "daemon" ] && [ "\$2" = "start" ]; then
  exec /usr/lib/$NAME/$BINARY daemon start
elif [ "\$#" -gt 0 ] && [ "\$1" != "--hidden" ]; then
  exec /usr/lib/$NAME/$BINARY "\$@"
else
  exec /usr/lib/$NAME/$BINARY "\$@"
fi
LAUNCH
chmod +x "$DEB_ROOT/usr/bin/$NAME"

echo "=== Installing systemd service file ==="
SYSTEMD_USER_DIR="$DEB_ROOT/usr/lib/systemd/user"
mkdir -p "$SYSTEMD_USER_DIR"
cp "$PROJECT_DIR/scripts/cloudflare-manager.service" "$SYSTEMD_USER_DIR/$NAME.service"

echo "=== Creating .desktop entry ==="
cat > "$DEB_ROOT/usr/share/applications/$NAME.desktop" << DESKTOP
[Desktop Entry]
Name=Cloudflare Manager
Comment=Manage Cloudflare Zero Trust tunnels
Exec=$NAME
Icon=$NAME
Type=Application
Categories=Network;
StartupWMClass=$NAME
StartupNotify=true
DESKTOP

echo "=== Creating control file ==="
INSTALLED_SIZE=$(du -sk "$DEB_ROOT/usr" | cut -f1)
cat > "$DEB_CONTROL/control" << CONTROL
Package: $NAME
Version: $VERSION
Section: net
Priority: optional
Architecture: $ARCH
Installed-Size: $INSTALLED_SIZE
Depends: libgtk-3-0 (>= 3.22), libwebkit2gtk-4.1-0 (>= 2.40), libayatana-appindicator3-1, libsecret-1-0, cloudflared
Recommends: lsof, curl
Maintainer: Cloudflare Manager Team
Description: Cloudflare Tunnel Manager
 A desktop application to manage Cloudflare Zero Trust tunnels.
 Features include:
   - Create, bind, and manage Cloudflare tunnels
   - HTTP request inspector with body capture and HAR export
   - Live tunnel health monitoring with latency sparklines
   - Auto-reconnect watcher with exponential backoff
   - DNS record editor
   - Webhook notifications for tunnel events
   - QR code generation for tunnel URLs
   - System tray support
CONTROL

  cat > "$DEB_CONTROL/postinst" << POSTINST
#!/bin/sh
set -e
if command -v gtk-update-icon-cache >/dev/null 2>&1; then
  gtk-update-icon-cache /usr/share/icons/hicolor/ || true
fi
if command -v update-desktop-database >/dev/null 2>&1; then
  update-desktop-database /usr/share/applications || true
fi
# Enable user systemd service on first login (lingering + enable)
if [ -d /usr/lib/systemd/user ]; then
  for SVC in /usr/lib/systemd/user/cloudflare-manager.service; do
    if [ -f "\$SVC" ]; then
      mkdir -p /etc/systemd/user/default.target.wants 2>/dev/null || true
      ln -sf "\$SVC" /usr/lib/systemd/user/default.target.wants/ 2>/dev/null || true
    fi
  done
fi
POSTINST
  chmod +x "$DEB_CONTROL/postinst"

echo "=== Building .deb package ==="
DEB_FILE="$DEB_OUT/${NAME}_${VERSION}_${ARCH}.deb"
dpkg-deb --build "$DEB_ROOT" "$DEB_FILE"

echo ""
echo "=== Done ==="
echo "Package: $DEB_FILE"
echo "Size:    $(du -h "$DEB_FILE" | cut -f1)"
echo ""
echo "Install with: sudo dpkg -i $DEB_FILE"
echo "Uninstall with: sudo dpkg -r $NAME"
