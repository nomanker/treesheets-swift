#!/usr/bin/env bash
set -euo pipefail

if [[ "$(uname -s)" != "Darwin" ]]; then
    echo "Error: TreeSheets.app must be packaged on macOS." >&2
    exit 1
fi

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO_ROOT"

export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"

# Locate sibling reference assets (`treesheet/upstream/TS`, `treesheet/dist-desktop`, `treesheet/upstream/platform/osx/App.icns`)
TREESHEET_REF=""
for candidate in \
    "$REPO_ROOT/../treesheet" \
    "$REPO_ROOT/../../treesheet" \
    "/Users/nomanker/workspace/handdrawn-video-iterations/round-17/project/treesheet"
do
    if [[ -d "$candidate/upstream/TS" ]]; then
        TREESHEET_REF="$(cd "$candidate" && pwd)"
        break
    fi
done

if [[ -z "$TREESHEET_REF" ]]; then
    echo "Error: Could not locate treesheet reference asset directory." >&2
    exit 1
fi

echo "==> Building Release binary (TreeSheetsApp)..."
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

echo "==> Copying executable & Info.plist..."
cp "$RELEASE_BIN" "$MACOS_DIR/TreeSheets"
chmod +x "$MACOS_DIR/TreeSheets"

cat > "$CONTENTS_DIR/Info.plist" <<'PLIST'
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

echo "==> Bundling icons, Lobster runtime, examples, images, scripts & translations..."
cp "$TREESHEET_REF/upstream/platform/osx/App.icns" "$RESOURCES_DIR/treesheets.icns"

if [[ -f "$TREESHEET_REF/dist-desktop/treesheets-lobster" ]]; then
    cp "$TREESHEET_REF/dist-desktop/treesheets-lobster" "$RESOURCES_DIR/treesheets-lobster"
    chmod +x "$RESOURCES_DIR/treesheets-lobster"
fi

if [[ -d "$TREESHEET_REF/dist-desktop/licenses" ]]; then
    cp -R "$TREESHEET_REF/dist-desktop/licenses" "$RESOURCES_DIR/licenses"
fi

for folder in examples images scripts translations docs; do
    if [[ -d "$TREESHEET_REF/upstream/TS/$folder" ]]; then
        cp -R "$TREESHEET_REF/upstream/TS/$folder" "$RESOURCES_DIR/$folder"
    fi
done

echo "==> Ad-hoc codesigning & verifying TreeSheets.app..."
/usr/bin/codesign --force --deep --sign - "$APP_STAGE"
/usr/bin/codesign --verify --deep --strict "$APP_STAGE"

if [[ -d "$TARGET_APP" ]]; then
    rm -rf "$TARGET_APP"
fi
mv "$APP_STAGE" "$TARGET_APP"

echo "==> Packaged native macOS app ready at: $TARGET_APP"
