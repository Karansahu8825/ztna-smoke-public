#!/usr/bin/env bash
#
# smoke-apps.sh — enumerate every application registered in the control plane
# and try to reach each one THROUGH an already-up ZTNA tunnel.
#
# The headless client only brings up the WireGuard tunnel; it does NOT fetch
# the app catalogue or program DNS the way the macOS/Windows clients do. This
# script replicates that behaviour:
#
#   1. GET /api/v1/applications  (nhi_ bearer — read-only is auto-granted to SAs)
#   2. Build /etc/hosts:  HTTP/HTTPS host -> 10.8.0.1 (gateway, Host-routed)
#                         everything else -> its per-app VIP (10.99.0.0/16)
#   3. Probe each app by protocol:
#        HTTP  -> curl, presenting BOTH the client mTLS cert AND the SA bearer
#                 token (the gateway's NHI path only triggers on the token;
#                 without it the request is treated as an anonymous human and
#                 fail-closed to 403).
#        SSH   -> ssh with the provided key (identity resolved by the gateway
#                 from the WireGuard peer's tunnel IP, no token possible on raw TCP)
#        Mongo -> mongosh with the provided URI
#        TCP   -> raw connect test
#
# Prereqs: the tunnel is already up (interface ztna0), and the client has written
# its mTLS bundle to $ZTNA_CONFIG_DIR (client.crt/client.key/ca-chain.pem).
#
# Env:
#   ZTNA_CP_URL      control-plane base URL              (required)
#   ZTNA_SA_TOKEN    nhi_ service-account token          (required)
#   ZTNA_CONFIG_DIR  where the mTLS bundle lives          (default /etc/ztna-client)
#   SSH_USER         login user for SSH apps              (default ubuntu)
#   SSH_KEY_PATH     path to the SSH private key file     (optional; SSH apps skipped if unset)
#   MONGO_URI        full mongodb:// connection string    (optional; mongo probed as generic TCP if unset)
#   GATEWAY_HTTP_IP  gateway WG IP for HTTP apps          (default 10.8.0.1)
set -uo pipefail

CP_URL="${ZTNA_CP_URL:?ZTNA_CP_URL required}"
SA_TOKEN="${ZTNA_SA_TOKEN:?ZTNA_SA_TOKEN required}"
CERT_DIR="${ZTNA_CONFIG_DIR:-/etc/ztna-client}"
SSH_USER="${SSH_USER:-ubuntu}"
SSH_KEY="${SSH_KEY_PATH:-}"
MONGO_URI="${MONGO_URI:-}"
GATEWAY_HTTP_IP="${GATEWAY_HTTP_IP:-10.8.0.1}"

# ── Stage the mTLS bundle so a non-root curl can read the 0600 key ──
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
sudo cp "$CERT_DIR"/client.crt "$CERT_DIR"/client.key "$CERT_DIR"/ca-chain.pem "$WORK"/ 2>/dev/null || true
sudo chown "$(id -u):$(id -g)" "$WORK"/* 2>/dev/null || true
HAVE_CERT=0
[ -s "$WORK/client.crt" ] && [ -s "$WORK/client.key" ] && HAVE_CERT=1
[ "$HAVE_CERT" = 1 ] || echo "!! warning: no client mTLS cert found in $CERT_DIR — HTTP probes will fail the TLS handshake"

# ── 1. Fetch the application catalogue ──
echo "==> Fetching application catalogue from $CP_URL"
# -k: this smoke test runs against a --tofu (unpinned) client, so the CP server
#     cert isn't verified here. Pin with --cacert once you move off --tofu.
RESP="$(curl -sS -k --max-time 20 -H "Authorization: Bearer $SA_TOKEN" \
        "$CP_URL/api/v1/applications?limit=100")"
APPS="$(echo "$RESP" | jq -c '.data // .')"
COUNT="$(echo "$APPS" | jq 'length' 2>/dev/null || echo 0)"
if [ "${COUNT:-0}" -lt 1 ]; then
  echo "!! no applications returned. raw response:"; echo "$RESP"; exit 1
fi
echo "    $COUNT applications"

# Show per-app policy-relevant fields so scope vs policy denials are diagnosable.
echo "==> Catalogue (requiredScope tells us if a deny is scope_missing):"
echo "$APPS" | jq -r '.[] | "    \(.name // .host)\treqScope=\(.requiredScope // "-")\tactive=\(.isActive)\thealthy=\(.isHealthy)"'

# TSV of every app: name  protocol  host  port  virtualIp
TSV="$(echo "$APPS" | jq -r '.[] | [(.name // .host), (.protocol // "HTTPS"), .host, (.port // 443), (.virtualIp // "")] | @tsv')"

# ── 2. Program /etc/hosts ──
echo "==> Programming /etc/hosts"
while IFS=$'\t' read -r name proto host port vip; do
  [ -n "$host" ] || continue
  case "$proto" in
    HTTP|HTTPS) ip="$GATEWAY_HTTP_IP" ;;
    *)          ip="$vip" ;;
  esac
  if [ -z "$ip" ]; then echo "    skip $name ($proto $host): no VIP assigned"; continue; fi
  echo "$ip $host" | sudo tee -a /etc/hosts >/dev/null
  printf '    %-28s -> %s (%s)\n' "$host" "$ip" "$proto"
done <<< "$TSV"

# ── 3. Probe each app ──
echo "==> Probing applications"
FAIL=0
while IFS=$'\t' read -r name proto host port vip; do
  [ -n "$host" ] || continue
  printf '    %-22s %-6s %s:%s ... ' "$name" "$proto" "$host" "$port"
  case "$proto" in
    HTTP|HTTPS)
      cert_args=()
      [ "$HAVE_CERT" = 1 ] && cert_args=(--cert "$WORK/client.crt" --key "$WORK/client.key")
      hdrs="$WORK/hdrs"
      code="$(curl -sS -k --max-time 20 "${cert_args[@]}" \
              -H "Authorization: Bearer $SA_TOKEN" \
              -D "$hdrs" -o /dev/null -w '%{http_code}' "https://$host:$port/" 2>/dev/null || echo 000)"
      if [[ "$code" =~ ^[23] ]]; then
        echo "OK ($code)"
      else
        reason="$(grep -i '^x-ztna-decision-reason:' "$hdrs" 2>/dev/null | sed -E 's/^[^:]*:[[:space:]]*//' | tr -d '\r')"
        dec="$(grep -i '^x-ztna-policy-decision:' "$hdrs" 2>/dev/null | sed -E 's/^[^:]*:[[:space:]]*//' | tr -d '\r')"
        echo "FAIL (http $code${dec:+; decision=$dec}${reason:+; $reason})"; FAIL=1
      fi
      ;;
    SSH)
      if [ -z "$SSH_KEY" ]; then echo "SKIP (no SSH_KEY_PATH)"; continue; fi
      out="$(ssh -i "$SSH_KEY" -o IdentitiesOnly=yes -o StrictHostKeyChecking=no \
             -o UserKnownHostsFile=/dev/null -o BatchMode=yes -o ConnectTimeout=15 \
             "$SSH_USER@$host" 'echo ztna-ssh-ok' 2>&1)"
      if echo "$out" | grep -q ztna-ssh-ok; then
        echo "OK"
      else
        detail="$(echo "$out" | grep -iE 'denied|closed|reset|timed out|refused|unreachable|no route|host key|not accessible' | head -1 | tr -d '\r')"
        echo "FAIL (ssh: ${detail:-$(echo "$out" | tail -1 | tr -d '\r' | cut -c1-90)})"; FAIL=1
      fi
      ;;
    TCP)
      if echo "$name $host" | grep -qi mongo && [ -n "$MONGO_URI" ]; then
        uri="${MONGO_URI%/}/?directConnection=true&serverSelectionTimeoutMS=10000"
        out="$(timeout 25 mongosh "$uri" --quiet --eval 'db.runCommand({ping:1}).ok' 2>&1)"
        if echo "$out" | grep -qE '^[[:space:]]*1[[:space:]]*$'; then
          echo "OK (mongo ping)"
        else
          detail="$(echo "$out" | grep -iE 'error|denied|timed out|refused|auth|econnrefused|serverselection' | head -1 | tr -d '\r' | cut -c1-90)"
          echo "FAIL (mongo: ${detail:-$(echo "$out" | tail -1 | tr -d '\r' | cut -c1-90)})"; FAIL=1
        fi
      elif timeout 10 bash -c "echo > /dev/tcp/$host/$port" 2>/dev/null; then
        echo "OK (tcp connect)"
      else
        echo "FAIL (tcp connect refused/timed out)"; FAIL=1
      fi
      ;;
    *)
      echo "SKIP (unhandled protocol)"
      ;;
  esac
done <<< "$TSV"

echo "==> Done (exit $FAIL)"
exit "$FAIL"
