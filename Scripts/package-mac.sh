#!/usr/bin/env bash
set -euo pipefail

if [[ "$(uname -s)" != "Darwin" ]]; then
    echo "Error: TreeSheets.app must be packaged on macOS." >&2
    exit 1
fi

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO_ROOT"

if [[ -z "${DEVELOPER_DIR:-}" && -d "/Applications/Xcode.app/Contents/Developer" ]]; then
    export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
fi

MAKE_ZIP="${MAKE_ZIP:-0}"
for arg in "$@"; do
    case "$arg" in
        --zip) MAKE_ZIP=1 ;;
    esac
done

GIT_TAG_VERSION="$(git -C "$REPO_ROOT" describe --tags --abbrev=0 2>/dev/null | sed 's/^v//' || true)"
RELEASE_VERSION="${VERSION:-${GIT_TAG_VERSION:-0.1.0}}"
RELEASE_VERSION="${RELEASE_VERSION#v}"
ARCH="$(uname -m)"
if [[ "$ARCH" != "arm64" && "$ARCH" != "x86_64" ]]; then
    ARCH="arm64"
fi

# Prefer self-contained repo `Assets/`, with fallback to sibling `../treesheet` workspace
ASSETS_ROOT=""
ICON_SRC=""
TREESHEET_REF=""

if [[ -d "$REPO_ROOT/Assets/examples" ]]; then
    ASSETS_ROOT="$REPO_ROOT/Assets"
    if [[ -f "$REPO_ROOT/Assets/treesheets.icns" ]]; then
        ICON_SRC="$REPO_ROOT/Assets/treesheets.icns"
    fi
fi

for candidate in \
    "$REPO_ROOT/../treesheet" \
    "$REPO_ROOT/../../treesheet" \
    "/Users/nomanker/workspace/handdrawn-video-iterations/round-17/project/treesheet"
do
    if [[ -d "$candidate/upstream/TS" ]]; then
        TREESHEET_REF="$(cd "$candidate" && pwd)"
        if [[ -z "$ASSETS_ROOT" ]]; then
            ASSETS_ROOT="$TREESHEET_REF/upstream/TS"
        fi
        if [[ -z "$ICON_SRC" && -f "$TREESHEET_REF/upstream/platform/osx/App.icns" ]]; then
            ICON_SRC="$TREESHEET_REF/upstream/platform/osx/App.icns"
        fi
        break
    fi
done

if [[ -z "$ASSETS_ROOT" ]]; then
    echo "Error: Could not locate TreeSheets runtime assets directory (expected Assets/ or sibling treesheet/upstream/TS)." >&2
    exit 1
fi

echo "==> Building Release binary (TreeSheetsApp, release v${RELEASE_VERSION}, arch ${ARCH})..."
swift build -c release --product TreeSheetsApp
BIN_DIR="$(swift build -c release --show-bin-path)"
RELEASE_BIN="$BIN_DIR/TreeSheetsApp"

if [[ ! -x "$RELEASE_BIN" ]]; then
    echo "Error: Release executable not found at $RELEASE_BIN" >&2
    exit 1
fi

OUTPUT_DIR="$REPO_ROOT/release"
mkdir -p "$OUTPUT_DIR"
STAGE_DIR="$(mktemp -d "$OUTPUT_DIR/.pack-XXXXXX")"
cleanup() {
    rm -rf "$STAGE_DIR"
}
trap cleanup EXIT

APP_STAGE="$STAGE_DIR/TreeSheets.app"
CONTENTS_DIR="$APP_STAGE/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"
TARGET_APP="$OUTPUT_DIR/TreeSheets.app"

mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"

echo "==> Copying executable & Info.plist (TSReleaseVersion=${RELEASE_VERSION})..."
cp "$RELEASE_BIN" "$MACOS_DIR/TreeSheets"
chmod +x "$MACOS_DIR/TreeSheets"

cat > "$CONTENTS_DIR/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleLocalizations</key>
    <array>
        <string>en</string>
        <string>zh-Hans</string>
        <string>zh-Hant</string>
    </array>
    <key>CFBundleName</key>
    <string>TreeSheets</string>
    <key>CFBundleDisplayName</key>
    <string>TreeSheets</string>
    <key>CFBundleIdentifier</key>
    <string>org.treesheets.swift</string>
    <key>CFBundleVersion</key>
    <string>2.24.14</string>
    <key>CFBundleShortVersionString</key>
    <string>2.24.14</string>
    <key>TSReleaseVersion</key>
    <string>${RELEASE_VERSION}</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleExecutable</key>
    <string>TreeSheets</string>
    <key>CFBundleIconFile</key>
    <string>treesheets.icns</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSApplicationCategoryType</key>
    <string>public.app-category.productivity</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSSupportsAutomaticGraphicsSwitching</key>
    <true/>
    <key>CFBundleDocumentTypes</key>
    <array>
        <dict>
            <key>CFBundleTypeName</key>
            <string>TreeSheets Document</string>
            <key>CFBundleTypeExtensions</key>
            <array>
                <string>cts</string>
            </array>
            <key>CFBundleTypeIconFile</key>
            <string>treesheets.icns</string>
            <key>CFBundleTypeRole</key>
            <string>Editor</string>
            <key>LSHandlerRank</key>
            <string>Default</string>
        </dict>
    </array>
</dict>
</plist>
PLIST

/usr/bin/plutil -lint "$CONTENTS_DIR/Info.plist" >/dev/null

echo "==> Bundling icons, examples, images, scripts, translations & docs from $ASSETS_ROOT..."
if [[ -n "$ICON_SRC" && -f "$ICON_SRC" ]]; then
    cp "$ICON_SRC" "$RESOURCES_DIR/treesheets.icns"
fi

if [[ -n "$TREESHEET_REF" && -f "$TREESHEET_REF/dist-desktop/treesheets-lobster" ]]; then
    cp "$TREESHEET_REF/dist-desktop/treesheets-lobster" "$RESOURCES_DIR/treesheets-lobster"
    chmod +x "$RESOURCES_DIR/treesheets-lobster"
fi

if [[ -n "$TREESHEET_REF" && -d "$TREESHEET_REF/dist-desktop/licenses" ]]; then
    cp -R "$TREESHEET_REF/dist-desktop/licenses" "$RESOURCES_DIR/licenses"
fi

for folder in examples images scripts translations docs; do
    if [[ -d "$ASSETS_ROOT/$folder" ]]; then
        cp -R "$ASSETS_ROOT/$folder" "$RESOURCES_DIR/$folder"
    fi
done

echo "==> Ad-hoc codesigning & verifying TreeSheets.app..."
SIGN_IDENTITY="${MACOS_SIGN_IDENTITY:--}"
/usr/bin/codesign --force --deep --sign "$SIGN_IDENTITY" "$APP_STAGE"
/usr/bin/codesign --verify --deep --strict "$APP_STAGE"

if [[ -d "$TARGET_APP" ]]; then
    rm -rf "$TARGET_APP"
fi
mv "$APP_STAGE" "$TARGET_APP"

echo "==> Packaged native macOS app ready at: $TARGET_APP"

if [[ "$MAKE_ZIP" == "1" ]]; then
    ZIP_PATH="$OUTPUT_DIR/TreeSheets-macos-${ARCH}.zip"
    rm -f "$ZIP_PATH"
    /usr/bin/ditto -c -k --sequesterRsrc --keepParent "$TARGET_APP" "$ZIP_PATH"
    echo "==> Release zip ready at: $ZIP_PATH"
fi
