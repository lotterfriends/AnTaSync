#!/bin/sh
# Runs the integration test on a connected emulator, against a server on this machine.
# Needs Node.js 26, adb and Flutter.
set -eu
cd "$(dirname "$0")/.."

token=integration-test-setup-token
data=$(mktemp -d)
ANTASYNC_DATA=$data ANTASYNC_SETUP_TOKEN=$token node ../server/src/main.ts &
server=$!
# The app can only get this permission after it is installed, so keep trying.
(while :; do
  adb shell appops set --uid io.github.lotterfriends.antasync MANAGE_EXTERNAL_STORAGE allow >/dev/null 2>&1 || true
  # The test asks for a link to be opened with this file, as only another app can do that.
  adb shell "[ -e /sdcard/AnTaSyncLink ] && am start -a android.intent.action.VIEW -c android.intent.category.BROWSABLE \
    -d 'antasync:https://sync.example.org/join/#ABCDE-FGHIJ-KLMNO-PQRST'" >/dev/null 2>&1 || true
  sleep 2
done) &
grant=$!
trap 'kill $server $grant; rm -rf "$data"' EXIT

flutter test integration_test/android_test.dart --dart-define=SETUP_TOKEN=$token
