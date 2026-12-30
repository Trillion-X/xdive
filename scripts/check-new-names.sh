#!/bin/sh
# Keep xDive's service and turn names consistent at every entry point.
set -eu
cd "$(dirname "$0")/.."

scan() {
  status=0
  matches=$(git grep -inE "$@" || status=$?; [ "$status" -le 1 ] || exit "$status")
  [ -z "$matches" ] || printf '%s\n' "$matches"
}

retired_names=$(scan 'xdive[-_]daemon|daemon[_-]op|daemon-tools|turn_epoch|denial_epoch|origin_epoch' -- \
  ':!.gitleaksignore' ':!tools/where-each-tool-comes-from.json' ':!scripts/check-new-names.sh')
service_names=$(scan 'daemon|epoch' -- crates/xdive-service app/Sources app/Tests)

# Accept only the explicit compatibility aliases in this release and Rust's Unix clock constant.
matches=$(printf '%s\n%s\n' "$retired_names" "$service_names" |
  awk '
    /^scripts\/build_native_engines\.sh:[0-9]+:  ln -sfn xdive-service .*\/xdive-daemon"$/ { next }
    /^scripts\/check_dmg\.sh:[0-9]+:\[ .*readlink .*\/xdive-daemon/ { next }
    /^(crates\/xdive-service\/src\/main\.rs|tools\/bootstrap-a-workspace-in-one-step\/do-work\/rust\/src\/main\.rs):.*OP-W5 compatibility for existing scripts\.$/ { next }
    /^crates\/xdive-service\/src\/harness_attach\.rs:.*OP-W5 compatibility for existing callers\.$/ { next }
    /^crates\/xdive-service\/src\/chats\.rs:.*OP-W5 compatibility for running MCP clients\.$/ { next }
    /^crates\/xdive-service\/src\/device_sync\.rs:.*OP-W5 compatibility for previous peers\.$/ { next }
    /^crates\/xdive-service\/src\/state\.rs:.*OP-W5 compatibility for existing callers\.$/ { next }
    /^crates\/xdive-service\/src\/mcp_stdio\.rs:.*OP-W5 catalog migration\.$/ { next }
    {
      gsub(/UNIX_EPOCH/, "")
      if ($0 != "" && tolower($0) ~ /daemon|epoch/) print
    }
  ')
if [ -n "$matches" ]; then
  printf '%s\n' "$matches" >&2
  exit 1
fi
