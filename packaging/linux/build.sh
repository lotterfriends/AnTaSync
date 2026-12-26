#!/bin/sh
# Builds the .tar.gz, .AppImage and .deb for Linux in dist/ from a checkout. Needs Flutter and its Linux toolchain,
# squashfs-tools, and the library libayatana-appindicator3 with those it needs.
set -eu
cd "$(dirname "$0")/../.."

(cd app && flutter build linux --release)
(cd packages/antasync_core && dart build cli -t bin/antasync.dart -o build/cli)

arch=$(uname -m)
id=io.github.lotterfriends.antasync
version=$(sed -n 's/^version: *\([^+]*\).*/\1/p' app/pubspec.yaml)
name=antasync-linux-$arch
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p dist

# --- .tar.gz, for the home folder of one user ---

out=$work/$name
mkdir -p "$out"
cp -r app/build/linux/*/release/bundle "$out/app"
cp -r packages/antasync_core/build/cli/bundle "$out/cli"
cp LICENSE packaging/icon.svg packaging/linux/install.sh packaging/linux/antasync.service "packaging/linux/$id.desktop" "$out/"
# For systems without the library for the tray icon.
mkdir "$out/app/lib/tray"
for library in libdbusmenu-glib.so.4 libdbusmenu-gtk3.so.4 libayatana-ido3-0.4.so.0 libayatana-indicator3.so.7 \
  libayatana-appindicator3.so.1; do
  file=$(PATH=$PATH:/sbin:/usr/sbin ldconfig -p | sed -n "s/^\t$library .*x86.64.* => //p" | head -1)
  cp -L "${file:?$library is missing}" "$out/app/lib/tray/$library"
done
tar -C "$work" -czf "dist/$name.tar.gz" "$name"

# --- .AppImage: a program that starts AppRun, followed by the files ---

image=$work/image
cp -r "$out/app" "$image"
cp packaging/icon.svg "$image/$id.svg"
ln -s "$id.svg" "$image/.DirIcon"
sed 's|@APP@|antasync|' "packaging/linux/$id.desktop" > "$image/$id.desktop"
ln -s antasync "$image/AppRun"
curl -fsSL --retry 5 -o "$work/runtime" \
  "https://github.com/AppImage/type2-runtime/releases/download/20251108/runtime-$arch"
echo "2fca8b443c92510f1483a883f60061ad09b46b978b2631c807cd873a47ec260d  $work/runtime" | sha256sum -c -
mksquashfs "$image" "$work/files" -root-owned -noappend -comp zstd -quiet
cat "$work/runtime" "$work/files" > "dist/$name.AppImage"
chmod +x "dist/$name.AppImage"

# --- .deb, for Debian, Ubuntu and their relatives ---

deb=$work/deb
mkdir -p "$deb/DEBIAN" "$deb/usr/bin" "$deb/usr/lib/antasync" "$deb/usr/lib/systemd/user" "$deb/usr/share/applications" \
  "$deb/usr/share/doc/antasync" "$deb/usr/share/icons/hicolor/scalable/apps"
cp -r "$out/app" "$out/cli" "$deb/usr/lib/antasync/"
rm -r "$deb/usr/lib/antasync/app/lib/tray"
ln -s ../lib/antasync/cli/bin/antasync "$deb/usr/bin/antasync"
sed 's|@APP@|/usr/lib/antasync/app/antasync|' "packaging/linux/$id.desktop" > "$deb/usr/share/applications/$id.desktop"
sed 's|%h/.local/bin|/usr/bin|' packaging/linux/antasync.service > "$deb/usr/lib/systemd/user/antasync.service"
cp packaging/icon.svg "$deb/usr/share/icons/hicolor/scalable/apps/$id.svg"
cp LICENSE "$deb/usr/share/doc/antasync/copyright"
chmod -R u=rwX,go=rX "$deb"
# The numbers are the versions of the system that the programs are built for, which is Ubuntu 22.04 or Debian 12.
cat > "$deb/DEBIAN/control" <<CONTROL
Package: antasync
Version: $version
Architecture: $(dpkg --print-architecture)
Maintainer: lotterfriends <lotterfriends@users.noreply.github.com>
Installed-Size: $(du -sk "$deb/usr" | cut -f1)
Depends: libc6 (>= 2.34), libstdc++6, libgtk-3-0t64 | libgtk-3-0
Recommends: libayatana-appindicator3-1
Section: net
Priority: optional
Homepage: https://antasync.de
Description: End-to-end encrypted file sync
 Keeps a folder in sync between PCs and Android devices through your own
 server, which can read neither contents nor file names.
CONTROL
dpkg-deb --root-owner-group --build "$deb" "dist/$name.deb"

ls -l "dist/$name".*
