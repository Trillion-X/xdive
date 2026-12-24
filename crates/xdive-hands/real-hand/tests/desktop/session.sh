#!/bin/bash
# What runs inside the login of the made-up owner. Everything is drawn into a screen that exists only in memory.
export DISPLAY=:7 NO_AT_BRIDGE=1 QT_LOGGING_RULES='*.debug=false' LIBGL_ALWAYS_SOFTWARE=1
Xvfb :7 -screen 0 1280x800x24 >/dev/null 2>&1 & sleep 2
AGENT=$(ls /usr/lib/*/libexec/polkit-kde-authentication-agent-1 | head -1)
case $1 in
  gnome-x11) XDG_CURRENT_DESKTOP=GNOME gnome-shell --x11 & ;;
  kde-x11) kwin_x11 & sleep 3; XDG_CURRENT_DESKTOP=KDE "$AGENT" & ;;
  i3-x11) i3 -c /dev/null & ;;
  gnome-wayland) XDG_CURRENT_DESKTOP=GNOME gnome-shell --headless --unsafe-mode --wayland-display wayland-0 --virtual-monitor 1280x800 & ;;
  kde-wayland) kwin_wayland --x11-display :7 --socket wayland-0 --width 1200 --height 720 --xwayland & sleep 4
    WAYLAND_DISPLAY=wayland-0 QT_QPA_PLATFORM=wayland XDG_CURRENT_DESKTOP=KDE "$AGENT" & ;;
  sway-wayland) WLR_BACKENDS=x11 sway -c /dev/null & ;;
esac
sleep 8; touch /tmp/ready
wait
