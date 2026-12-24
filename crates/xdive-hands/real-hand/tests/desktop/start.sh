#!/bin/bash
# Starts a sealed computer with one desktop and leaves it running: start.sh <24.04|26.04> <desktop> <folder with "ask" for Linux>
# No network, nothing of the real computer, everybody in it made up. Stop and remove it: docker rm -f xdive-real-hand-<desktop>
set -e
HERE=$(cd "$(dirname "$0")" && pwd); NAME="xdive-real-hand-$2"
docker run -d --name "$NAME" --network none --cpus 3 --memory 3g --shm-size 256m --privileged --cgroupns private \
  --tmpfs /run --tmpfs /tmp:exec -v "$HERE":/desktop:ro -v "$(cd "$3" && pwd)":/program:ro "xdive-real-hand-$1" >/dev/null
docker exec "$NAME" bash -c 'systemctl is-system-running --wait >/dev/null; true'
TYPE=wayland; case $2 in *-x11) TYPE=x11;; esac
# A login of its own, as a login screen makes it: logind knows it, and polkit finds it.
docker exec "$NAME" systemd-run -q --unit desktop --uid alex -p PAMName=login -E XDG_SESSION_TYPE=$TYPE -E XDG_SESSION_CLASS=user \
  -E XDG_SESSION_DESKTOP="${2%-*}" -E LANG=C.UTF-8 bash /desktop/session.sh "$2"
docker exec "$NAME" bash -c 'for i in $(seq 40); do [ -e /tmp/ready ] && exit; sleep 1; done; journalctl -u desktop -n 40 --no-pager; exit 1'
docker exec "$NAME" loginctl --no-pager
