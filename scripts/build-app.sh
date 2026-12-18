#!/bin/sh
# Builds build/StudioTools.app (release, ad hoc signed), or the .app path given as $1
# (e.g. build/staged/StudioTools.app). Everything stays inside the project.
set -eu
cd "$(dirname "$0")/.."
swift build -c release
APP=${1:-build/StudioTools.app}
case "$APP" in build/*.app) ;; *) echo "Output must be build/…/*.app" >&2; exit 1 ;; esac
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp "$(swift build -c release --show-bin-path)/StudioTools" "$APP/Contents/MacOS/StudioTools"
cp Packaging/Info.plist "$APP/Contents/Info.plist"
mkdir -p "$APP/Contents/Resources"
cp Packaging/StudioTools.icns "$APP/Contents/Resources/"
# Background playback agents (registered only when the user turns it on).
mkdir -p "$APP/Contents/Library/LaunchAgents"
cp Packaging/LaunchAgents/local.StudioTools.renderer.plist Packaging/LaunchAgents/local.StudioTools.guardian.plist "$APP/Contents/Library/LaunchAgents/"
codesign --force --sign - --timestamp=none "$APP"
codesign --verify --strict "$APP"
echo "Built $PWD/$APP"
