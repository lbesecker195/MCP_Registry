#!/bin/sh
# Installs an MCP Registry release read from stdin, then restarts every instance
# serving it, one at a time.
#
# Installed on the server as /usr/local/sbin/mcp-registry-receive. It is also
# the forced command for the GitHub Actions deploy key, so that key can install
# a release and do nothing else. Any command the client asks for is ignored.
#
#     ssh root@host /usr/local/sbin/mcp-registry-receive < mcp_registry.tar.gz
#
# nginx round-robins over the mcp-registry@<port> instances (deploy/nginx-site.conf),
# so the restart is rolling: one instance at a time, each proven on its own port
# before the next is touched, and nginx's passive health checks skip whichever is
# down. A host that predates the template unit has no instances and falls back to
# the single mcp-registry service.
set -eu

base=/opt/mcp-registry
max_bytes=209715200 # 200 MB
say() { printf '==> %s\n' "$*"; }
fail() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

[ "$(id -u)" = 0 ] || fail "must run as root"
[ -f /etc/mcp-registry.env ] || fail "this host is not set up yet; run deploy/deploy.sh once first"
host=$(sed -n 's/^PHX_HOST=//p' /etc/mcp-registry.env)

# The instances to restart, as their ports: an instance of mcp-registry@.service
# is named for the port it serves, so one list gives both the units and the
# ports to health-check. Enabled instances (what comes back after a reboot) and
# loaded ones (what is running now), so an instance that is enabled but stopped
# is still brought onto the new release. list-units marks a failed unit with a
# leading bullet, hence the strip.
instances=$(
  {
    for link in /etc/systemd/system/multi-user.target.wants/mcp-registry@*.service; do
      if [ -e "$link" ]; then basename "$link"; fi
    done
    systemctl list-units --no-legend --all 'mcp-registry@*.service' 2>/dev/null |
      sed 's/^[^A-Za-z0-9]*//' | awk '{print $1}'
  } | sed -n 's/^mcp-registry@\([0-9][0-9]*\)\.service$/\1/p' | sort -nu
)

single=0
if [ -z "$instances" ]; then
  single=1
  instances=$(sed -n 's/^PORT=//p' /etc/mcp-registry.env)
  [ -n "$instances" ] || fail "no mcp-registry@ instances and no PORT in /etc/mcp-registry.env"
  say "No load-balanced instances; using the single mcp-registry service on port $instances"
else
  say "Instances to restart: $(echo "$instances" | tr '\n' ' ')"
  # The exact failure this script was changed to prevent. The retired unit takes
  # PORT from the shared env file, which is one of the instance ports, so it and
  # that instance fight over the listener: whichever loses crash-loops, and a
  # health check on the port passes either way because the winner answers it.
  if systemctl is-active --quiet mcp-registry; then
    fail "the retired single-instance mcp-registry service is running and holds an instance port; run 'systemctl disable --now mcp-registry' and deploy again"
  fi
fi

unit_for() { if [ "$single" = 1 ]; then echo mcp-registry; else echo "mcp-registry@$1"; fi; }

healthy() {
  tries=60
  while [ "$tries" -gt 0 ]; do
    code=$(curl -s -o /dev/null -w '%{http_code}' -H "Host: $host" \
      -H 'X-Forwarded-Proto: https' "http://127.0.0.1:$1/" || true)
    [ "$code" = 200 ] && return 0
    tries=$((tries - 1))
    sleep 2
  done
  return 1
}

# Returns non-zero as soon as one instance will not come up, leaving the rest
# untouched: a release that cannot boot takes down one instance, not the site.
restart_each() {
  for port in $instances; do
    unit=$(unit_for "$port")
    say "Restarting $unit"
    systemctl restart "$unit" || return 1
    if ! healthy "$port"; then
      journalctl -u "$unit" -n 30 --no-pager -o cat >&2 || true
      return 1
    fi
    say "$unit is serving on 127.0.0.1:$port"
  done
}

# One deploy at a time.
exec 9>/run/mcp-registry-deploy.lock
flock -n 9 || fail "another deploy is already running"

tmp=$(mktemp /tmp/mcp-registry-release.XXXXXX)
trap 'rm -f "$tmp"' EXIT

say "Receiving release"
head -c "$max_bytes" > "$tmp"
size=$(wc -c < "$tmp")
[ "$size" -gt 0 ] || fail "no release was sent on stdin"
[ "$size" -lt "$max_bytes" ] || fail "release is larger than 200 MB"
if ! tar -tzf "$tmp" 2>/dev/null | grep -qx './bin/server'; then
  fail "input is not an mcp_registry release tarball"
fi

release="$base/releases/$(date -u +%Y%m%d%H%M%S)"
say "Installing $release"
mkdir -p "$release"
tar -xzf "$tmp" -C "$release" --no-same-owner
chown -R mcp_registry:mcp_registry "$release"

previous=$(readlink "$base/current" 2>/dev/null || true)
ln -sfn "$release" "$base/current"

if ! restart_each; then
  if [ -n "$previous" ] && [ -d "$previous" ]; then
    say "Rolling back to $(basename "$previous")"
    ln -sfn "$previous" "$base/current"
    restart_each || true
    rm -rf "$release"
    fail "new release did not come up; rolled back to $(basename "$previous")"
  fi
  fail "release did not come up"
fi

say "Pruning old releases"
current=$(readlink "$base/current")
ls -1dt "$base"/releases/* | tail -n +4 | while read -r old; do
  [ "$old" = "$current" ] || [ "$old" = "$previous" ] || rm -rf "$old"
done

say "Live: https://$host ($(basename "$release"))"
