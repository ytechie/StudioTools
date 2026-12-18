#!/bin/sh
# Builds the StudioTools Stereo audio driver and its installer package, inside the project:
#   build/staged/StudioToolsAudio.driver  (universal, ad hoc signed)
#   build/staged/StudioToolsAudio.pkg     (installs only that bundle into /Library/Audio/Plug-Ins/HAL;
#                                          root-owned payload, no scripts, not relocatable)
# Building needs no admin rights. Installing is done by the user through macOS Installer.
set -eu
cd "$(dirname "$0")/.."
OUT=build/staged
WORK=build/driver-work
DRIVER=$OUT/StudioToolsAudio.driver
PKG=$OUT/StudioToolsAudio.pkg
VERSION=$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' Driver/Info.plist)

rm -rf "$DRIVER" "$PKG" "$WORK"
mkdir -p "$DRIVER/Contents/MacOS" "$WORK/root"
clang -bundle -O2 -Wall -Werror -arch arm64 -arch x86_64 -mmacosx-version-min=14.0 \
    -I Sources/StudioToolsAudioDriver/include \
    -framework CoreAudio -framework CoreFoundation \
    -o "$DRIVER/Contents/MacOS/StudioToolsAudio" Sources/StudioToolsAudioDriver/StudioToolsAudio.c
cp Driver/Info.plist "$DRIVER/Contents/Info.plist"
codesign --force --sign - --timestamp=none "$DRIVER"
codesign --verify --strict "$DRIVER"

# Package exactly the driver bundle.
ditto --noextattr --noqtn --noacl "$DRIVER" "$WORK/root/StudioToolsAudio.driver"
xattr -cr "$WORK/root"
pkgbuild --analyze --root "$WORK/root" "$WORK/components.plist" >/dev/null
/usr/libexec/PlistBuddy -c 'Add :0:BundleIsRelocatable bool false' \
    -c 'Set :0:BundleOverwriteAction upgrade' "$WORK/components.plist"
COPYFILE_DISABLE=1 pkgbuild --root "$WORK/root" \
    --component-plist "$WORK/components.plist" \
    --identifier local.StudioTools.Audio.pkg \
    --version "$VERSION" \
    --install-location /Library/Audio/Plug-Ins/HAL \
    --ownership recommended \
    "$WORK/raw.pkg"

# macOS keeps a protected com.apple.provenance attribute on build output, which pkgbuild
# archives as AppleDouble "._" entries. Rebuild Payload and Bom from the plain files so
# the package holds exactly the bundle, owned root:wheel.
pkgutil --expand "$WORK/raw.pkg" "$WORK/expanded"
(cd "$WORK/root" && COPYFILE_DISABLE=1 find . | COPYFILE_DISABLE=1 cpio -o --format odc --owner 0:0 --quiet) | gzip -9 > "$WORK/expanded/Payload"
mkbom "$WORK/root" "$WORK/plain.bom"
lsbom "$WORK/plain.bom" | awk -F '\t' 'BEGIN { OFS = "\t" } { $3 = "0/0"; print }' > "$WORK/bom.txt"
mkbom -i "$WORK/bom.txt" "$WORK/expanded/Bom"
FILES=$(find "$WORK/root" | wc -l | tr -d ' ')
sed -i '' "s/numberOfFiles=\"[0-9]*\"/numberOfFiles=\"$FILES\"/" "$WORK/expanded/PackageInfo"
pkgutil --flatten "$WORK/expanded" "$PKG"
rm -rf "$WORK"
echo "Built $PWD/$DRIVER"
echo "Built $PWD/$PKG"
