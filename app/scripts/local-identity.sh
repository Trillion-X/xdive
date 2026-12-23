# The one owner of this Mac's local signing identity. Source it (never run it):
#   . app/scripts/local-identity.sh
#   use_local_identity      sets LOCAL_ID (SHA-1) and puts LOCAL_KC on the keychain search
#                           list until the calling script exits; creates both on first use
#   forget_local_identity   deletes them (make forget-signing)
#
# Why: an ad-hoc signature changes with every build, and macOS ties Screen
# Recording, Accessibility, Input Monitoring and Microphone grants to it, so
# each rebuild silently drops them (the switch in System Settings still shows
# "on" for the old build). Signed with a fixed certificate, the designated
# requirement becomes "identifier + certificate" and grants survive rebuilds.
#
# The identity lives in its own keychain, never in the login keychain, and
# never leaves this Mac. codesign may use its key without a prompt; any other
# program needs the keychain password, which is kept in a file only your user
# account can read (mode 600), so a program running as you can read it too.
# It is not a Developer ID: builds signed with it run only here.
LOCAL_NAME="xdive Local Signing"
LOCAL_KC="$HOME/Library/Keychains/xdive-signing.keychain-db"
LOCAL_PASS="$HOME/Library/Application Support/xdive/signing-keychain.pass"

# The user's keychain search list, one path per line, without the quotes
# `security list-keychains` prints around each.
keychains() { security list-keychains -d user | sed -e 's/^[[:space:]]*"//' -e 's/"[[:space:]]*$//'; }
# Set the search list to the paths on stdin, each one argument (never eval).
set_keychains() {
  set --
  while IFS= read -r kc; do
    [ -n "$kc" ] && set -- "$@" "$kc"
  done
  security list-keychains -d user -s "$@"
}

create_local_identity() (
  set -eu
  command -v openssl >/dev/null 2>&1 || { echo "error: openssl is needed to create the local signing identity" >&2; exit 1; }
  WORK="$(mktemp -d)"
  trap 'rm -rf "$WORK"' EXIT
  cat > "$WORK/cs.cnf" <<CNF
[req]
distinguished_name=dn
x509_extensions=ext
prompt=no
[dn]
CN=$LOCAL_NAME
[ext]
basicConstraints=critical,CA:false
keyUsage=critical,digitalSignature
extendedKeyUsage=critical,codeSigning
CNF
  openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -config "$WORK/cs.cnf" \
    -keyout "$WORK/key.pem" -out "$WORK/cert.pem" 2>/dev/null
  P12PASS="$(openssl rand -hex 16)"
  # OpenSSL 3 needs -legacy for a PKCS#12 that `security import` can read; LibreSSL has no such flag.
  LEGACY=""
  case "$(openssl version)" in OpenSSL\ 3*|OpenSSL\ 4*) LEGACY="-legacy" ;; esac
  # shellcheck disable=SC2086
  openssl pkcs12 -export $LEGACY -inkey "$WORK/key.pem" -in "$WORK/cert.pem" -name "$LOCAL_NAME" \
    -out "$WORK/id.p12" -passout "pass:$P12PASS"

  mkdir -p "$(dirname "$LOCAL_PASS")"
  ( umask 077; openssl rand -hex 24 > "$LOCAL_PASS" )
  KCPASS="$(cat "$LOCAL_PASS")"
  security create-keychain -p "$KCPASS" "$LOCAL_KC"
  security set-keychain-settings "$LOCAL_KC"  # no auto-lock timeout
  security unlock-keychain -p "$KCPASS" "$LOCAL_KC"
  security import "$WORK/id.p12" -k "$LOCAL_KC" -P "$P12PASS" -T /usr/bin/codesign >/dev/null
  # Let codesign use the key without a dialog.
  security set-key-partition-list -S apple-tool:,apple: -s -k "$KCPASS" "$LOCAL_KC" >/dev/null
  echo "    created the local signing identity \"$LOCAL_NAME\" in $LOCAL_KC" >&2
)

use_local_identity() {
  # Read before creating: a new keychain adds itself to the list.
  OLD_KCS="$(keychains)"
  trap 'printf "%s\n" "$OLD_KCS" | set_keychains' EXIT
  # Not `create ... || exit`: that would switch off set -e inside it.
  if [ ! -f "$LOCAL_KC" ]; then create_local_identity; fi
  security unlock-keychain -p "$(cat "$LOCAL_PASS")" "$LOCAL_KC" || exit 1
  LOCAL_ID="$(security find-certificate -c "$LOCAL_NAME" -Z "$LOCAL_KC" | awk '/SHA-1/{print $3; exit}')"
  [ -n "$LOCAL_ID" ] || { echo "error: no \"$LOCAL_NAME\" in $LOCAL_KC; run make forget-signing to start over" >&2; exit 1; }
  # codesign only finds identities on the search list; the trap puts the list back.
  printf '%s\n%s\n' "$OLD_KCS" "$LOCAL_KC" | set_keychains
}

forget_local_identity() {
  [ ! -f "$LOCAL_KC" ] || security delete-keychain "$LOCAL_KC"
  rm -f "$LOCAL_PASS"
}
