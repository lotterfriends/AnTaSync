#!/bin/sh
# Plays a video of a pairing code on a virtual webcam, and scans it with the app. For Linux with FFmpeg, and the module
# v4l2loopback loaded with `video_nr=42 exclusive_caps=1`.
set -eu
cd "$(dirname "$0")/.."
export ANTASYNC_TEST_CAMERA=/dev/video42

scan() {
  ffmpeg -v error -re -stream_loop -1 -i test/data/pairing-code.mp4 "$@" -f v4l2 $ANTASYNC_TEST_CAMERA &
  player=$!
  trap 'kill $player 2> /dev/null || true' EXIT
  sleep 3
  flutter test test/camera_test.dart --plain-name 'scans with a camera on Linux'
  kill $player
  wait $player || true
}

scan -pix_fmt yuyv422
scan -pix_fmt nv12
export ANTASYNC_TEST_CAMERA_JPEG=1
scan -c:v mjpeg -pix_fmt yuvj420p
