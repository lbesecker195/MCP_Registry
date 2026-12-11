#!/bin/sh
# One-time (and idempotent) host setup, run as root over SSH by deploy/deploy.sh.
# Arguments: HOST "PORT [PORT...]" [APEX_HOST] [ADSENSE_PUBLISHER_ID]
#
# Brings a host up the way production runs: one `mcp-registry@<port>` instance
# per port, each with its own env file, an nginx upstream balancing over them,
# and a health-check timer per instance. One system user, one database and role,
# the release receiver, and one nginx site with its certificate. It never stops
# nginx or edits other sites, and reloads nginx only after `nginx -t` passes.
# Installing releases is left to /usr/local/sbin/mcp-registry-receive.
#
# Given APEX_HOST it also installs a second site redirecting the bare domain
# and its www to HOST, with its own certificate, and serves ads.txt there when
# ADSENSE_PUBLISHER_ID is set. Both are optional: without APEX_HOST nothing
# about the apex is touched.
#
# The per-instance env files are derived from the port list, so a rerun rewrites
# them: hand edits there do not survive. Everything else is additive.
set -eu

# The port list is word-split deliberately, so pin IFS to its default: an
# exported, edited IFS in the calling shell would otherwise fold the whole list
# into one word and quietly produce a single nginx server line holding every
# port.
IFS=$(printf ' \t\n')

host="$1"; ports="$2"; apex="${3:-}"; adsense_id="${4:-}"
base=/opt/mcp-registry
say() { printf '\n==> %s\n' "$*"; }
fail() { printf '\nERROR: %s\n' "$*" >&2; exit 1; }

# Instances of mcp-registry@.service, named for the ports they serve. When a
# host has them, nginx balances over them and the single mcp-registry service is
# retired: this script must neither reinstall nor re-enable it, and must not
# read an instance's own listener as a stranger holding the port.
instances=$(
  {
    for link in /etc/systemd/system/multi-user.target.wants/mcp-registry@*.service; do
      if [ -e "$link" ]; then basename "$link"; fi
    done
    systemctl list-units --no-legend --all 'mcp-registry@*.service' 2>/dev/null |
      sed 's/^[^A-Za-z0-9]*//' | awk '{print $1}'
  } | sed -n 's/^mcp-registry@\([0-9][0-9]*\)\.service$/\1/p' | sort -nu
)

say "Preflight"
for tool in nginx certbot psql curl systemctl runuser flock ss; do
  command -v "$tool" >/dev/null 2>&1 || fail "$tool is not installed on this server"
done
runuser -u postgres -- psql -tAc 'SELECT 1' >/dev/null 2>&1 || fail "PostgreSQL is not running or not reachable as the postgres user"
# The first port is the primary: it is what the shared env file's PORT= holds
# (each instance overrides it) and which instance owns the registry scheduler.
# Split on any whitespace rather than spaces alone, so a tab-separated list
# does not silently yield an empty primary.
# shellcheck disable=SC2086  # word splitting is the point: $ports is a list
set -- $ports
primary_port="${1:-}"
[ -n "$primary_port" ] || fail "no ports were given; set APP_PORTS in deploy/.env"
for p in $ports; do
  case "$p" in
    *[!0-9]*|'') fail "APP_PORTS must be whitespace-separated port numbers; got '$ports'" ;;
  esac
done

# The apex is a server_name, so reject anything that is not a bare hostname
# before it reaches the config. Sharing a name with the app host would give two
# sites the same server_name, and nginx would serve whichever loaded first.
if [ -n "$apex" ]; then
  case "$apex" in
    *[!a-zA-Z0-9.-]*|''|.*|*.|*..*)
      fail "APEX_HOST must be a bare domain name; got '$apex'" ;;
  esac
  case "$apex" in
    *.*) : ;;
    *) fail "APEX_HOST must contain a dot; got '$apex'" ;;
  esac
  [ "$apex" != "$host" ] ||
    fail "APEX_HOST and PHX_HOST are both '$apex'; the apex must be a different name"
  [ "$apex" != "www.$host" ] && [ "www.$apex" != "$host" ] ||
    fail "APEX_HOST '$apex' and PHX_HOST '$host' differ only by www; they would collide"
fi
if [ -n "$adsense_id" ]; then
  [ -n "$apex" ] ||
    fail "ADSENSE_PUBLISHER_ID is set but APEX_HOST is not; ads.txt is served from the apex"
  case "$adsense_id" in
    pub-[0-9][0-9]*) : ;;
    *) fail "ADSENSE_PUBLISHER_ID must look like pub-0000000000000000; got '$adsense_id'" ;;
  esac
fi
for p in $ports; do
  if ss -ltnH "sport = :$p" | grep -q . &&
     ! systemctl is-active --quiet mcp-registry &&
     ! echo "$instances" | grep -qx "$p"; then
    fail "port $p is already used by another process; change APP_PORTS in deploy/.env"
  fi
done
for f in mcp-registry.env mcp-registry@.service mcp-registry-nginx.conf mcp-registry-receive \
         mcp-registry-healthcheck mcp-registry-healthcheck@.service \
         mcp-registry-healthcheck@.timer; do
  [ -f "/tmp/$f" ] || fail "/tmp/$f was not uploaded"
done
if [ -n "$apex" ]; then
  [ -f /tmp/mcp-registry-nginx-apex.conf ] ||
    fail "/tmp/mcp-registry-nginx-apex.conf was not uploaded"
fi

say "System user and directories"
id mcp_registry >/dev/null 2>&1 ||
  useradd --system --home-dir "$base" --shell /usr/sbin/nologin mcp_registry
mkdir -p "$base/releases" "$base/tmp"
chown mcp_registry:mcp_registry "$base" "$base/releases" "$base/tmp"
install -m 600 -o root -g root /tmp/mcp-registry.env /etc/mcp-registry.env
rm -f /tmp/mcp-registry.env

say "Database"
db_password=$(sed -n 's/^DB_PASSWORD=//p' /etc/mcp-registry.env)
[ -n "$db_password" ] || fail "DB_PASSWORD missing from env file"
runuser -u postgres -- psql -v ON_ERROR_STOP=1 -v pw="$db_password" -q <<'SQL'
SELECT format('CREATE ROLE mcp_registry LOGIN PASSWORD %L', :'pw')
WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'mcp_registry') \gexec
SELECT 'CREATE DATABASE mcp_registry OWNER mcp_registry'
WHERE NOT EXISTS (SELECT 1 FROM pg_database WHERE datname = 'mcp_registry') \gexec
SQL

say "systemd units and release receiver"
install -m 755 /tmp/mcp-registry-receive /usr/local/sbin/mcp-registry-receive
install -m 644 /tmp/mcp-registry@.service /etc/systemd/system/mcp-registry@.service
install -m 755 /tmp/mcp-registry-healthcheck /usr/local/bin/mcp-registry-healthcheck
install -m 644 /tmp/mcp-registry-healthcheck@.service /etc/systemd/system/
install -m 644 /tmp/mcp-registry-healthcheck@.timer /etc/systemd/system/
rm -f /tmp/mcp-registry-receive /tmp/mcp-registry@.service /tmp/mcp-registry-healthcheck \
      /tmp/mcp-registry-healthcheck@.service /tmp/mcp-registry-healthcheck@.timer
systemctl daemon-reload

# The retired single-instance unit takes PORT from the shared env file, which is
# one of the instance ports, so it and that instance fight over the listener and
# the loser crash-loops. That is what broke the deploy after #98. It must never
# run alongside instances, so retire it rather than leaving it merely stopped.
if [ -e /etc/systemd/system/mcp-registry.service ] &&
   { systemctl is-active --quiet mcp-registry ||
     [ "$(systemctl is-enabled mcp-registry 2>/dev/null)" = enabled ]; }; then
  echo "retiring the single-instance mcp-registry service"
  systemctl disable --now mcp-registry
fi

say "Instances"
for p in $ports; do
  # The first port owns the registry scheduler; the rest serve HTTP only.
  if [ "$p" = "$primary_port" ]; then sync=true; else sync=false; fi

  envtmp=$(mktemp)
  cat > "$envtmp" <<ENV
# Per-instance overrides for the MCP Registry instance on port $p.
#
# Generated by deploy/remote-install.sh from APP_PORTS. A rerun rewrites this
# file, so do not hand-edit it.
#
# Loaded by mcp-registry@.service AFTER /etc/mcp-registry.env. Of two
# EnvironmentFile= lines the later one wins, which is why these cannot be
# Environment= lines in the unit: EnvironmentFile= always beats Environment=
# whatever order the two appear in, so every instance would bind one port.
PORT=$p
# Two releases sharing one -sname collide in epmd and the second refuses to
# boot, so each instance needs a node name of its own.
RELEASE_NODE=mcp_registry_$p
RELEASE_TMP=/run/mcp-registry-$p
# Only one instance may run McpRegistry.OfficialRegistry.Scheduler: it is a
# plain GenServer with no leader election, so every instance that starts it
# ticks and calls sync. Its schedule comes from the last successful run, but
# two instances can still both read "due" in the same moment and sync twice.
OFFICIAL_REGISTRY_SYNC=$sync
ENV
  install -m 644 -o root -g root "$envtmp" "/etc/mcp-registry-$p.env"
  rm -f "$envtmp"

  # Enabled, not started: on a new host there is no release to run yet, and on
  # an existing one an instance already running keeps the env it booted with
  # until the next release restarts it. The receiver does both.
  systemctl enable --quiet "mcp-registry@$p"
  systemctl enable --quiet --now "mcp-registry-healthcheck@$p.timer"
  echo "  mcp-registry@$p enabled (scheduler: $sync), health-check timer running"
done

# An instance left over from an earlier, longer APP_PORTS would still come back
# on reboot and claim a port nothing balances over. Its /etc/mcp-registry-<port>.env
# is left in place deliberately: it is inert once the instance is disabled, and
# keeping it means re-adding the port does not lose how it was configured.
for old_port in $instances; do
  # shellcheck disable=SC2086  # word splitting is the point: one port per line
  if ! printf '%s\n' $ports | grep -qx "$old_port"; then
    echo "  mcp-registry@$old_port is no longer in APP_PORTS; stopping and disabling it"
    systemctl disable --now "mcp-registry@$old_port" || true
    systemctl disable --now "mcp-registry-healthcheck@$old_port.timer" 2>/dev/null || true
  fi
done

if [ -f /tmp/mcp-registry-ci.pub ]; then
  say "CI deploy key (restricted to the release receiver)"
  key=$(awk '{print $1" "$2" "$3}' /tmp/mcp-registry-ci.pub)
  material=$(awk '{print $2}' /tmp/mcp-registry-ci.pub)
  install -d -m 700 /root/.ssh
  touch /root/.ssh/authorized_keys && chmod 600 /root/.ssh/authorized_keys
  if grep -q "$material" /root/.ssh/authorized_keys; then
    echo "already authorized"
  else
    printf 'restrict,command="/usr/local/sbin/mcp-registry-receive" %s\n' "$key" >> /root/.ssh/authorized_keys
    echo "authorized"
  fi
  rm -f /tmp/mcp-registry-ci.pub
fi

if [ ! -e "/etc/nginx/sites-available/$host" ]; then
  say "nginx site for $host"
  upstreams=$(mktemp)
  for p in $ports; do
    printf '    server 127.0.0.1:%s max_fails=3 fail_timeout=10s;\n' "$p" >> "$upstreams"
  done
  # `r` queues the generated lines after the placeholder, `d` then drops the
  # placeholder itself; the queued read still reaches the output.
  sed -e "s/__HOST__/$host/g" \
      -e "/__UPSTREAM_SERVERS__/r $upstreams" \
      -e "/__UPSTREAM_SERVERS__/d" \
      /tmp/mcp-registry-nginx.conf > "/etc/nginx/sites-available/$host"
  rm -f "$upstreams"
  ln -sfn "/etc/nginx/sites-available/$host" "/etc/nginx/sites-enabled/$host"
  if ! nginx -t; then
    rm -f "/etc/nginx/sites-enabled/$host"
    fail "nginx config test failed; the new site was disabled and nginx was not reloaded"
  fi
  systemctl reload nginx
else
  say "nginx site for $host already exists; leaving it unchanged"
  echo "certbot owns this file now. Check its upstream lists every instance:"
  for p in $ports; do
    if grep -q "127.0.0.1:$p" "/etc/nginx/sites-available/$host"; then
      echo "  127.0.0.1:$p present"
    else
      echo "  127.0.0.1:$p MISSING - add it to the upstream by hand, or that instance gets no traffic"
    fi
  done
fi
rm -f /tmp/mcp-registry-nginx.conf

if [ ! -d "/etc/letsencrypt/live/$host" ]; then
  say "HTTPS certificate for $host"
  certbot --nginx -d "$host" --non-interactive --redirect ||
    fail "certbot could not issue a certificate for $host"
fi

# --- Apex redirect site -------------------------------------------------------
# Optional and separate from the app's own site: a bare domain that redirects
# still needs its own server_name, certificate and document root.
if [ -n "$apex" ]; then
  if [ ! -e "/etc/nginx/sites-available/$apex" ]; then
    say "nginx site for $apex (301 to $host)"
    sed -e "s/__APEX__/$apex/g" -e "s/__HOST__/$host/g" \
        /tmp/mcp-registry-nginx-apex.conf > "/etc/nginx/sites-available/$apex"
    ln -sfn "/etc/nginx/sites-available/$apex" "/etc/nginx/sites-enabled/$apex"
    if ! nginx -t; then
      rm -f "/etc/nginx/sites-enabled/$apex"
      fail "nginx config test failed; the apex site was disabled and nginx was not reloaded"
    fi
    systemctl reload nginx
  else
    say "nginx site for $apex already exists; leaving it unchanged"
    echo "certbot owns this file now; change it on the server by hand."
  fi

  # ads.txt is public by design, so it belongs in a document root rather than an
  # env file. Written only with an ID to hand: a placeholder or empty file is
  # worse than a 404, because AdSense reads it and rejects the domain.
  if [ -n "$adsense_id" ]; then
    say "ads.txt for $apex"
    mkdir -p "/var/www/$apex"
    printf 'google.com, %s, DIRECT, f08c47fec0942fa0\n' "$adsense_id" \
      > "/var/www/$apex/ads.txt"
    chmod 644 "/var/www/$apex/ads.txt"
    echo "serving: google.com, $adsense_id, DIRECT, f08c47fec0942fa0"
  else
    echo "ADSENSE_PUBLISHER_ID is unset, so https://$apex/ads.txt will 404."
    echo "  Set it in deploy/.env and rerun to serve it."
  fi

  # The certificate needs @ and www already pointing here, which is a manual step
  # at the registrar. A failure must not fail the run: the app's own site is live
  # by now and the apex vhost is in place, ready for a retry.
  #
  # No --redirect, unlike the app's site: the port-80 block here already sends
  # everything straight to $host, so certbot's own http->https rewrite would turn
  # one redirect into two.
  if [ ! -d "/etc/letsencrypt/live/$apex" ]; then
    say "HTTPS certificate for $apex"
    if certbot --nginx -d "$apex" -d "www.$apex" --non-interactive --no-redirect; then
      :
    elif certbot --nginx -d "$apex" --non-interactive --no-redirect; then
      echo "note: issued for $apex alone - www.$apex does not resolve here yet."
    else
      echo "WARNING: certbot could not issue a certificate for $apex."
      echo "  Point the @ and www records at this server, let them propagate,"
      echo "  then rerun this script, or just:"
      echo "    certbot --nginx -d $apex -d www.$apex --no-redirect"
      echo "  Until then https://$apex refuses the TLS handshake, because"
      echo "  000-tls-guard owns default_server on 443."
    fi
  fi
fi
rm -f /tmp/mcp-registry-nginx-apex.conf

say "Host setup complete"
