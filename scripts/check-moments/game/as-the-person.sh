# Sourced. gui: runs something in the session of the person who is logged in. GitHub switches motion and glass off on its Macs; people have them on.
gui() { sudo launchctl asuser "$(id -u)" sudo -u "$(id -un)" "$@"; }
for effect in reduceMotion reduceTransparency; do defaults write com.apple.universalaccess $effect -bool false; done
