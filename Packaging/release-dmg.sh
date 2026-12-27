#!/bin/bash
set -euo pipefail

mode="$1"
if [[ "$mode" == notarized ]]; then
    : "${DEVELOPER_ID:?Set DEVELOPER_ID to your Developer ID Application identity}"
    : "${NOTARY_PROFILE:?Set NOTARY_PROFILE to your notarytool Keychain profile}"
    xcrun --find stapler >/dev/null
fi

mkdir -p .build
work_dir=$(mktemp -d "${TMPDIR:-/tmp}/bando-release.XXXXXX")
trap 'rm -rf "$work_dir"' EXIT

staging="$work_dir/staging"
app="$staging/Bando.app"
image="$work_dir/Bando.dmg"
mkdir -p "$app/Contents/MacOS"
for arch in arm64 x86_64; do
    swift build -c release --arch "$arch"
    bin_dir=$(swift build -c release --arch "$arch" --show-bin-path)
    cp "$bin_dir/Bando" "$work_dir/Bando-$arch"
done
lipo -create "$work_dir/Bando-arm64" "$work_dir/Bando-x86_64" -output "$app/Contents/MacOS/Bando"
cp Packaging/Info.plist "$app/Contents/Info.plist"
xattr -cr "$app"
if [[ "$mode" == notarized ]]; then
    codesign --force --sign "$DEVELOPER_ID" --timestamp --options runtime \
        --entitlements Packaging/Release.entitlements "$app"
else
    codesign --force --sign "${DEVELOPER_ID:--}" "$app"
fi
codesign --verify --deep --strict "$app"

if [[ "$mode" != notarized ]]; then
    ditto "$app" .build/Bando.app
    # ditto can retain Finder metadata from an earlier local build.
    if xattr -p com.apple.FinderInfo .build/Bando.app >/dev/null 2>&1; then
        xattr -d com.apple.FinderInfo .build/Bando.app
    fi
    codesign --verify --deep --strict .build/Bando.app
    if [[ "$mode" == app ]]; then
        exit 0
    fi
fi

ln -s /Applications "$staging/Applications"
hdiutil create -volname Bando -srcfolder "$staging" -format UDZO "$image"
if [[ "$mode" == notarized ]]; then
    codesign --sign "$DEVELOPER_ID" --timestamp "$image"
    xcrun notarytool submit "$image" --keychain-profile "$NOTARY_PROFILE" --wait
    xcrun stapler staple "$image"
    xcrun stapler validate "$image"
    mv -f "$image" .build/Bando-release.dmg
else
    mv -f "$image" .build/Bando-universal.dmg
fi
