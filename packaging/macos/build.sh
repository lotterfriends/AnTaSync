#!/bin/sh
# Builds dist/antasync-macos.dmg for Apple and Intel processors from a checkout. Needs Flutter and Xcode.
set -eu
cd "$(dirname "$0")/../.."

(cd app && flutter build macos --release)

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cp -R app/build/macos/Build/Products/Release/AnTaSync.app "$work/"
ln -s /Applications "$work/Applications"
codesign --verify --deep --strict "$work/AnTaSync.app"
mkdir -p dist
hdiutil create -volname AnTaSync -srcfolder "$work" -format UDZO -ov dist/antasync-macos.dmg
ls -l dist
