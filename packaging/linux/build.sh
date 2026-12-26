#!/bin/sh
# Builds dist/antasync-linux-<arch>.tar.gz from a checkout. Needs Flutter and its Linux toolchain.
set -eu
cd "$(dirname "$0")/../.."

(cd app && flutter build linux --release)
(cd packages/antasync_core && dart build cli -t bin/antasync.dart -o build/cli)

arch=$(uname -m)
out=dist/antasync-linux-$arch
rm -rf "$out"
mkdir -p "$out"
cp -r app/build/linux/*/release/bundle "$out/app"
cp -r packages/antasync_core/build/cli/bundle "$out/cli"
cp LICENSE packaging/icon.svg packaging/linux/install.sh packaging/linux/antasync.service packaging/linux/*.desktop "$out/"
tar -C dist -czf "$out.tar.gz" "antasync-linux-$arch"
echo "$out.tar.gz"
