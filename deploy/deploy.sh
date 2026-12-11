#!/bin/sh
# Manual deploy, and first-time setup of a new host. Pushes to main deploy
# automatically through .github/workflows/mcp-registry.yml; use this script for
# host setup, config changes in deploy/.env, or when CI is unavailable.
#
#     deploy/deploy.sh root@155.138.220.76
#     APP_PORTS="4610 4611" deploy/deploy.sh root@HOST            # one instance per port
#     SEED=1 deploy/deploy.sh root@HOST                           # new host: also load the catalogue
#     CI_DEPLOY_PUBKEY=key.pub deploy/deploy.sh root@HOST         # also authorize a CI deploy key
#
# Set APEX_HOST in deploy/.env to also serve the bare domain: a 301 to
# PHX_HOST with its own certificate, plus ads.txt when ADSENSE_PUBLISHER_ID
# is set. Both records must already point at the server for the certificate
# to issue; the run reports it and carries on when they do not.
#
# Needs Docker Desktop running locally. The server needs nginx, certbot and
# PostgreSQL; it hosts other sites, and nothing here touches them.
set -eu

# The port list is word-split deliberately, so pin IFS to its default: an
# exported, edited IFS in the calling shell would otherwise fold the whole list
# into one word and quietly produce a single nginx server line holding every
# port.
IFS=$(printf ' \t\n')

target="${1:?usage: deploy/deploy.sh user@host}"
here="$(cd "$(dirname "$0")" && pwd)"

[ -f "$here/.env" ] || { echo "deploy/.env is missing. Copy deploy/.env.example and fill it in." >&2; exit 1; }
set -a; . "$here/.env"; set +a
: "${PHX_HOST:?set PHX_HOST in deploy/.env}"
: "${POSTGRES_PASSWORD:?set POSTGRES_PASSWORD in deploy/.env}"
: "${SECRET_KEY_BASE:?set SECRET_KEY_BASE in deploy/.env}"
: "${MCP_REGISTRY_LICENSE_KEY:?set MCP_REGISTRY_LICENSE_KEY in deploy/.env}"
# APP_PORTS is authoritative: one mcp-registry@<port> instance per port, the
# first of them owning the registry scheduler. A .env that sets only the older
# APP_PORT keeps its single instance rather than being re-shaped into a pair
# behind the operator's back.
if [ -n "${APP_PORTS:-}" ]; then
  app_ports="$APP_PORTS"
elif [ -n "${APP_PORT:-}" ]; then
  app_ports="$APP_PORT"
  echo "note: APP_PORT is set but APP_PORTS is not, so this host gets a single"
  echo "      instance on port $app_ports. Set APP_PORTS=\"4610 4611\" in"
  echo "      deploy/.env for a load-balanced host."
else
  app_ports="4610 4611"
fi
# The shared env file needs one PORT; each instance's own file overrides it.
app_port=$(echo "$app_ports" | tr ' ' '\n' | sed -n '1p')

# This script rewrites /etc/mcp-registry.env wholesale, so anything set on the
# server and not set here is blanked. CI deploys only read that file, which is
# why a value can sit there working for months and then vanish the first time
# somebody runs this script instead.
#
# Analytics is the one that bites: with no account id the tag and the plug both
# no-op silently, so the site keeps working and simply stops being measured.
# Carry forward whatever the host already has unless this run says otherwise.
carry_over() {
  ssh "$target" "sed -n 's/^$1=//p' /etc/mcp-registry.env 2>/dev/null" 2>/dev/null || true
}

SSA_ACCOUNT_ID="${SSA_ACCOUNT_ID:-$(carry_over SSA_ACCOUNT_ID)}"
REGISTRY_PUBLISH_TOKEN="${REGISTRY_PUBLISH_TOKEN:-$(carry_over REGISTRY_PUBLISH_TOKEN)}"

echo "==> Building release"
tarball=$("$here/build-release.sh")

envfile=$(mktemp)
trap 'rm -f "$envfile"' EXIT
chmod 600 "$envfile"
cat > "$envfile" <<ENV
PHX_HOST=$PHX_HOST
PHX_SERVER=true
PHX_IP=127.0.0.1
PORT=$app_port
DATABASE_URL=ecto://mcp_registry:$POSTGRES_PASSWORD@127.0.0.1/mcp_registry
DB_PASSWORD=$POSTGRES_PASSWORD
POOL_SIZE=5
SECRET_KEY_BASE=$SECRET_KEY_BASE
MCP_REGISTRY_LICENSE_KEY=$MCP_REGISTRY_LICENSE_KEY
REGISTRY_PUBLISH_TOKEN=${REGISTRY_PUBLISH_TOKEN:-}
SSA_ACCOUNT_ID=${SSA_ACCOUNT_ID:-}
SSA_PROJECT=${SSA_PROJECT:-mcp-registry}
RELEASE_TMP=/opt/mcp-registry/tmp
ERL_EPMD_ADDRESS=127.0.0.1
LANG=C.UTF-8
ENV

echo "==> Uploading host files to $target"
ssh "$target" "umask 077 && cat > /tmp/mcp-registry.env" < "$envfile"
scp -q "$here/mcp-registry@.service" "$target:/tmp/mcp-registry@.service"
scp -q "$here/nginx-site.conf" "$target:/tmp/mcp-registry-nginx.conf"
scp -q "$here/receive-release.sh" "$target:/tmp/mcp-registry-receive"
scp -q "$here/mcp-registry-healthcheck" "$target:/tmp/mcp-registry-healthcheck"
scp -q "$here/mcp-registry-healthcheck@.service" "$target:/tmp/mcp-registry-healthcheck@.service"
scp -q "$here/mcp-registry-healthcheck@.timer" "$target:/tmp/mcp-registry-healthcheck@.timer"
if [ -n "${APEX_HOST:-}" ]; then
  scp -q "$here/nginx-apex.conf" "$target:/tmp/mcp-registry-nginx-apex.conf"
fi
if [ -n "${CI_DEPLOY_PUBKEY:-}" ]; then
  scp -q "$CI_DEPLOY_PUBKEY" "$target:/tmp/mcp-registry-ci.pub"
fi

echo "==> Setting up host"
ssh "$target" "sh -s -- '$PHX_HOST' '$app_ports' '${APEX_HOST:-}' '${ADSENSE_PUBLISHER_ID:-}'" < "$here/remote-install.sh"

echo "==> Installing release"
ssh "$target" /usr/local/sbin/mcp-registry-receive < "$tarball"

if [ "${SEED:-0}" = "1" ]; then
  echo "==> Loading starter catalogue"
  ssh "$target" "set -a; . /etc/mcp-registry.env; set +a; runuser -u mcp_registry -- /opt/mcp-registry/current/bin/seed"
fi

echo "==> Checking https://$PHX_HOST from here"
curl -s -o /dev/null -w "https://$PHX_HOST/ -> %{http_code}\n" "https://$PHX_HOST/" || true
curl -s -o /dev/null -w "https://$PHX_HOST/api/v0/servers -> %{http_code}\n" "https://$PHX_HOST/api/v0/servers" || true
if [ -n "${APEX_HOST:-}" ]; then
  echo "==> Checking https://$APEX_HOST from here"
  curl -s -o /dev/null -w "https://$APEX_HOST/ -> %{http_code} %{redirect_url}\n" "https://$APEX_HOST/" ||
    echo "https://$APEX_HOST/ did not answer: the DNS or the certificate is not in place yet"
  curl -s -o /dev/null -w "https://$APEX_HOST/ads.txt -> %{http_code}\n" "https://$APEX_HOST/ads.txt" || true
fi
