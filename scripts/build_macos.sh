#!/usr/bin/env bash
set -euo pipefail

# Cloudflare Manager — macOS .app & .dmg release build script
# Produces: build/cloudflare_manager_<version>_macos_<arch>.dmg

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
cd "$PROJECT_DIR"

CLEAN_BUILD=true
SKIP_FLUTTER_BUILD=false
SKIP_WEB_BUILD=false
SIGN_IDENTITY="${CODESIGN_IDENTITY:--}" # "-" = ad-hoc signing; set CODESIGN_IDENTITY for Developer ID

usage() {
  cat << EOF
Usage: $(basename "$0") [options]
  --no-clean      Skip 'flutter clean' before building
  --dmg-only      Skip Flutter & Web builds; package existing Release .app into DMG
  --skip-web      Skip Angular web dashboard build
  --sign <id>     Code signing identity (default: "-" for ad-hoc, or set CODESIGN_IDENTITY)
  -h, --help      Show this help message
EOF
  exit 0
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --no-clean)   CLEAN_BUILD=false; shift ;;
    --dmg-only)   SKIP_FLUTTER_BUILD=true; SKIP_WEB_BUILD=true; shift ;;
    --skip-web)   SKIP_WEB_BUILD=true; shift ;;
    --sign)       SIGN_IDENTITY="$2"; shift 2 ;;
    -h|--help)    usage ;;
    *)            echo "Unknown option: $1"; usage ;;
  esac
done

# Read version & arch
RAW_VERSION=$(grep '^version:' pubspec.yaml | awk '{print $2}' | tr -d '"')
VERSION=$(echo "$RAW_VERSION" | cut -d'+' -f1)
UNAME_M=$(uname -m)
if [ "$UNAME_M" = "arm64" ] || [ "$UNAME_M" = "aarch64" ]; then
  ARCH="arm64"
elif [ "$UNAME_M" = "x86_64" ]; then
  ARCH="x64"
else
  ARCH="$UNAME_M"
fi

APP_NAME="Cloudflare Manager"
DMG_NAME="cloudflare_manager_${VERSION}_macos_${ARCH}"
BUILD_DIR="build/macos/Build/Products/Release"
DMG_STAGING="build/dmg_staging"
DMG_PATH="build/${DMG_NAME}.dmg"

echo "==================================================================="
echo " Building ${APP_NAME} v${VERSION} (${ARCH})"
echo "==================================================================="

# 1. Build Web Dashboard (Angular)
if [ "$SKIP_WEB_BUILD" = false ] && [ -d "web" ] && [ -f "web/package.json" ]; then
  echo ""
  echo "[1/6] Building Angular web dashboard..."
  if command -v npm &>/dev/null; then
    (cd web && npm ci --silent 2>/dev/null || npm install --silent && npm run build)
  else
    echo "  WARNING: npm not found, skipping web dashboard build."
  fi
else
  echo "[1/6] Skipping web dashboard build."
fi

# 2. Clean & dependencies
if [ "$SKIP_FLUTTER_BUILD" = false ]; then
  if [ "$CLEAN_BUILD" = true ]; then
    echo "[2/6] Cleaning previous builds..."
    flutter clean > /dev/null 2>&1
  else
    echo "[2/6] Skipping flutter clean (--no-clean)."
  fi

  echo "[3/6] Resolving Flutter dependencies & building macOS release..."
  flutter pub get > /dev/null 2>&1
  flutter build macos --release
else
  echo "[2/6] Skipping clean (--dmg-only)."
  echo "[3/6] Skipping Flutter build (--dmg-only)."
fi

# 4. Locate .app bundle
APP_PATH="${BUILD_DIR}/Cloudflare Manager.app"
if [ ! -d "$APP_PATH" ]; then
  APP_PATH="${BUILD_DIR}/cloudflare_manager.app"
fi
if [ ! -d "$APP_PATH" ]; then
  echo "ERROR: .app bundle not found at ${BUILD_DIR}/"
  exit 1
fi

# Bundle headless pure-Dart daemon binary into Contents/MacOS/cloudflare-manager-server
SERVER_BIN="build/server_build/cloudflare-manager-server"
if [ "$SKIP_FLUTTER_BUILD" = false ] && [ -x "scripts/build_server.sh" ] && command -v dart &>/dev/null; then
  echo "[4/6] Compiling headless daemon binary (cloudflare-manager-server)..."
  (
    mkdir -p build/server_build
    cat > build/server_build/pubspec.yaml << 'PUBSPEC'
name: cfm_server
publish_to: none
environment:
  sdk: ^3.0.0
dependencies:
  http: ^1.0.0
  crypto: ^3.0.0
  uuid: ^4.0.0
  args: ^2.6.0
PUBSPEC
    cat > build/server_build/main.dart << 'DART'
import '../../lib/daemon/server_main.dart' as s;
void main(List<String> args) => s.main(args);
DART
    cd build/server_build
    dart pub get > /dev/null 2>&1
    dart compile exe main.dart -o cloudflare-manager-server > /dev/null
  )
fi
if [ -f "$SERVER_BIN" ]; then
  echo "  Bundling cloudflare-manager-server into .app/Contents/MacOS..."
  cp "$SERVER_BIN" "${APP_PATH}/Contents/MacOS/cloudflare-manager-server"
  chmod +x "${APP_PATH}/Contents/MacOS/cloudflare-manager-server"
else
  echo "  WARNING: $SERVER_BIN not found; daemon will fall back to GUI binary."
fi

# Bundle web dashboard into Contents/Resources/web/dist/browser
if [ -d "web/dist/browser" ]; then
  echo "  Bundling web dashboard into .app Resources..."
  mkdir -p "${APP_PATH}/Contents/Resources/web/dist/browser"
  rm -rf "${APP_PATH}/Contents/Resources/web/dist/browser/"*
  cp -r web/dist/browser/* "${APP_PATH}/Contents/Resources/web/dist/browser/"
else
  echo "  Web dist not found at web/dist/browser (skipping bundle)."
fi

APP_SIZE=$(du -sh "$APP_PATH" | cut -f1)
echo "  App bundle: ${APP_PATH} (${APP_SIZE})"

# 5. Strip quarantine attributes & code sign
echo "[5/6] Stripping quarantine flags and signing (${SIGN_IDENTITY})..."
xattr -cr "$APP_PATH" 2>/dev/null || true
if command -v codesign &>/dev/null; then
  codesign --force --deep --sign "$SIGN_IDENTITY" "$APP_PATH"
fi

# 6. Create DMG with /Applications drag-and-drop symlink
echo "[6/6] Creating DMG at ${DMG_PATH}..."
rm -rf "$DMG_STAGING" "$DMG_PATH"
mkdir -p "$DMG_STAGING"
cp -R "$APP_PATH" "$DMG_STAGING/"
ln -s /Applications "$DMG_STAGING/Applications"

hdiutil create \
  -volname "${APP_NAME}" \
  -srcfolder "$DMG_STAGING" \
  -ov \
  -format UDZO \
  -imagekey zlib-level=9 \
  "$DMG_PATH" > /dev/null

rm -rf "$DMG_STAGING"

DMG_SIZE=$(du -sh "$DMG_PATH" | cut -f1)

echo ""
echo "==================================================================="
echo " Done!"
echo "==================================================================="
echo "  DMG:  ${DMG_PATH} (${DMG_SIZE})"
echo "  App:  ${APP_PATH}"
echo ""
if [ "$SIGN_IDENTITY" = "-" ]; then
  echo " Distribution notes (ad-hoc signed):"
  echo "  - Users on other Macs may need to right-click -> Open on first launch,"
  echo "    or run:"
  echo "      xattr -cr \"/Applications/Cloudflare Manager.app\""
  echo "  - For Developer ID signing: CODESIGN_IDENTITY=\"Developer ID Application: ...\" $0"
fi
echo ""
