#!/bin/sh
# Builds dist/antasync-windows-x64-setup.exe from a checkout. Runs in the Git Bash on Windows. Needs Flutter, Visual
# Studio with C++, and Inno Setup 6.
set -eu
cd "$(dirname "$0")/../.."

(cd app && flutter build windows --release)

version=$(sed -n 's/^version: *\([^+]*\).*/\1/p' app/pubspec.yaml)
iscc=$(command -v iscc || echo '/c/Program Files (x86)/Inno Setup 6/ISCC.exe')
"$iscc" -Qp "-DVersion=$version" packaging/windows/antasync.iss
ls -l dist
