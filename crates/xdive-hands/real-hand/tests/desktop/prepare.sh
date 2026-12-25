#!/bin/bash
# Makes a throwaway image with desktops in it: prepare.sh <24.04|26.04>. The network is on only here, to fetch packages.
# 24.04 has the desktops on X11, 26.04 the ones on Wayland. On a Mac with an Apple chip:
# FROM=arm64v8/ubuntu. Remove it afterwards: docker rmi xdive-real-hand-<version>
set -e
BOTH="systemd systemd-sysv dbus-user-session libpam-systemd polkitd pkexec sudo xvfb xdotool xinput x11-utils imagemagick openbox xterm
  python3-gi gir1.2-polkit-1.0 polkit-kde-agent-1 gnome-shell procps tesseract-ocr"
case $1 in 24.04) MORE="kwin-x11 i3-wm";; 26.04) MORE="kwin-wayland sway xwayland";; *) exit 2;; esac
docker run --name "xdive-real-hand-make-$1" --cpus 3 --memory 3g "${FROM:-ubuntu}:$1" bash -ec '
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq; apt-get install -qq -y --no-install-recommends '"$(echo $BOTH $MORE)"' >/dev/null
  # Everybody and every password in here is made up. "alex" owns the computer, "kim" is no administrator.
  useradd -m -s /bin/bash -G sudo -c "Alex Example" alex; echo "alex:made-up-1" | chpasswd
  useradd -m -s /bin/bash -c "Kim Example" kim; echo "kim:made-up-2" | chpasswd
  systemctl mask systemd-networkd systemd-resolved gdm sddm NetworkManager wpa_supplicant bluetooth 2>/dev/null || true
  systemctl set-default multi-user.target >/dev/null
  pkexec --version; gnome-shell --version; dpkg-query -W -f "\${Package} \${Version}\n" polkit-kde-agent-1 polkitd '"$MORE"'
  apt-get clean; rm -rf /var/lib/apt/lists/*'
docker commit -c 'CMD ["/sbin/init"]' "xdive-real-hand-make-$1" "xdive-real-hand-$1" >/dev/null
docker rm "xdive-real-hand-make-$1" >/dev/null
