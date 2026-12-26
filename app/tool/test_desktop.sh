#!/bin/sh
# Starts the built app in the background, as after a login, and checks that it syncs with another device. Then starts it
# again, which has to bring up the window, and makes a picture of the screen.
# Usage: test_desktop.sh PROGRAM PICTURE. Needs Node.js 26 and Dart. On Windows it runs in the Git Bash.
set -eu
program=$1
picture=$2
root=$(cd "$(dirname "$0")/../.." && pwd)
work=$(mktemp -d)
command -v cygpath > /dev/null && work=$(cygpath -m "$work")

antasync() {
  config=$1
  shift
  (cd "$root/packages/antasync_core" && ANTASYNC_CONFIG=$work/$config dart run bin/antasync.dart "$@")
}

wait_for() {
  for _ in $(seq 60); do
    "$@" && return
    sleep 1
  done
  echo "Timed out: $*"
  exit 1
}

token=desktop-test-setup-token
ANTASYNC_DATA=$work/server ANTASYNC_PORT=8492 ANTASYNC_SETUP_TOKEN=$token node "$root/server/src/main.ts" &
server=$!
trap 'kill $server $app 2> /dev/null || true' EXIT
app=
wait_for curl -fs -o "$work/health" http://127.0.0.1:8492/v1/health

echo $token | antasync app create --server http://127.0.0.1:8492 --folder "$work/one" --name App > /dev/null
# One after the other, because two `dart run` at once remove each other's libraries.
code=$(antasync app pair | grep '^antasync1:')
echo "$code" | antasync cli join --folder "$work/two" --name Terminal > /dev/null

echo hello > "$work/one/Grüße.txt"
ANTASYNC_CONFIG=$work/app "$program" --background &
app=$!
arrived() {
  antasync cli sync > /dev/null
  [ -f "$work/two/Grüße.txt" ]
}
wait_for arrived
echo 'The app syncs without a window.'

echo answer > "$work/two/answer.txt"
antasync cli sync > /dev/null
wait_for test -f "$work/one/answer.txt"
echo 'Changes of the other device arrive on their own.'

case $(uname) in
  Darwin)
    open "${program%/Contents/MacOS/*}"
    sleep 8
    screencapture -x "$picture"
    ;;
  MINGW* | MSYS*)
    "$program"
    sleep 8
    powershell -NoProfile -Command "
      Add-Type -AssemblyName System.Windows.Forms, System.Drawing
      \$size = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds.Size
      \$image = New-Object System.Drawing.Bitmap \$size.Width, \$size.Height
      [System.Drawing.Graphics]::FromImage(\$image).CopyFromScreen(0, 0, 0, 0, \$size)
      \$image.Save('$(cygpath -m "$picture")')"
    ;;
esac
kill -0 $app
echo 'Still running.'
