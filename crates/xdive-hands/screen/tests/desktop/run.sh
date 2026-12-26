#!/bin/bash
# The desktop tests, in a sealed container: its own screen, no network, nothing of the real computer.
# IMAGE: Debian with xvfb, openbox, dbus-x11, at-spi2-core, mousepad, chromium, xdotool and python3-gi (the Dockerfile
# of the two-computer test). run.sh <the test program for Linux> [names of tests]. Each test gets LIMIT seconds.
HERE=$(cd "$(dirname "$0")" && pwd); PROGRAM=$1; shift
exec docker run --rm --init --name "xdive-screen-desktop-$$" --network none --cpus 4 --memory 3g --shm-size 512m -e DISPLAY=:7 -e NO_COLOR=1 -e LIMIT="${LIMIT:-420}" \
  -v "$HERE":/desktop:ro -v "$(cd "$(dirname "$PROGRAM")" && pwd)":/program:ro "${IMAGE:-xdive-two-computers}" bash -c '
  Xvfb :7 -screen 0 1280x800x24 >/dev/null 2>&1 & sleep 1; eval $(dbus-launch --sh-syntax)
  openbox >/dev/null 2>&1 & sleep 1; mkdir -p ~/logs; cd /desktop
  failed=0; for one in $("/program/$0" --list --ignored "$@" | sed -n "s/: test\$//p"); do
    timeout -k 5 "$LIMIT" "/program/$0" --ignored --nocapture --exact "$one"; is=$?
    [ $is = 0 ] || failed=1; [ $is != 124 ] && [ $is != 137 ] || { echo "test $one ... FAILED, not over after $LIMIT s"; pkill chromium; pkill mousepad; pkill python3; }
  done; exit $failed' "$(basename "$PROGRAM")" "$@"
