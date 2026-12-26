#!/bin/sh
# Installs AnTaSync for the current user: app, menu entry, icon and the "antasync" command.
set -eu

here=$(cd "$(dirname "$0")" && pwd)
data=${XDG_DATA_HOME:-$HOME/.local/share}
target=$data/antasync
id=io.github.lotterfriends.antasync

mkdir -p "$target" "$data/applications" "$data/icons/hicolor/scalable/apps" \
  "$HOME/.local/bin" "$HOME/.config/systemd/user"
rm -rf "$target/app" "$target/cli"
cp -r "$here/app" "$here/cli" "$target/"
sed "s|@APP@|\"$target/app/antasync\"|" "$here/$id.desktop" > "$data/applications/$id.desktop"
cp "$here/icon.svg" "$data/icons/hicolor/scalable/apps/$id.svg"
cp "$here/antasync.service" "$HOME/.config/systemd/user/"
ln -sf "$target/cli/bin/antasync" "$HOME/.local/bin/antasync"

echo "Installiert. AnTaSync steht im Anwendungsmenü, das Kommando ist ~/.local/bin/antasync."
