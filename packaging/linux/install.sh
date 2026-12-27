#!/bin/sh
# Installs AnTaSync for the current user: app, menu entry, icon and the "antasync" command.
set -eu

here=$(cd "$(dirname "$0")" && pwd)
data=${XDG_DATA_HOME:-$HOME/.local/share}
target=$data/antasync
id=io.github.lotterfriends.antasync

mkdir -p "$target" "$data/applications" "$data/icons/hicolor/scalable/apps" \
  "$HOME/.local/bin" "$HOME/.config/systemd/user"
# The app also runs this for an update. If copying fails, for example because the drive is full, the old version stays.
rm -rf "$target/new"
mkdir "$target/new"
cp -r "$here/app" "$here/cli" "$target/new/"
rm -rf "$target/app" "$target/cli"
mv "$target/new/app" "$target/new/cli" "$target/"
rmdir "$target/new"
sed "s|@APP@|\"$target/app/antasync\"|" "$here/$id.desktop" > "$data/applications/$id.desktop"
cp "$here/icon.svg" "$data/icons/hicolor/scalable/apps/$id.svg"
cp "$here/antasync.service" "$HOME/.config/systemd/user/"
ln -sf "$target/cli/bin/antasync" "$HOME/.local/bin/antasync"

echo "Installed. AnTaSync is in the application menu, the command is ~/.local/bin/antasync."
