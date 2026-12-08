#!/usr/bin/env bash
# POC (endpoint design): join this node to the swarm of the bootstrap node.
# 1. Get the worker join token from the join endpoint of the bootstrap node (mTLS).
# 2. Run "docker swarm join" on this node.
# 3. Shred the client key.
# The bootstrap node promotes the nodes that have the role "manager".
# The script never prints the join token.
# Exit code 66 means the endpoint denied the request. The unit does not restart on 66.
set -euo pipefail

ENV_FILE="${JOIN_ENV:-/etc/mke3/join-client/join.env}"
SENTINEL="${SENTINEL:-/var/lib/mke3/endpoint-joined}"
# shellcheck disable=SC1090
. "$ENV_FILE"
: "${BOOTSTRAP_IP:?}" "${REMOTE_PORT:?}" "${NODE_IP:?}" "${TLS_DIR:?}"
WAIT_TIMEOUT="${WAIT_TIMEOUT:-1800}"
JOIN_RETRIES="${JOIN_RETRIES:-120}"
JOIN_INTERVAL="${JOIN_INTERVAL:-10}"
JITTER_MAX="${JITTER_MAX:-10}"

log() { echo "endpoint-join: $*"; }

if [ -f "$SENTINEL" ]; then
  log "sentinel $SENTINEL exists, nothing to do"; exit 0
fi

# wait_for <description> <timeout seconds> <command...>
wait_for() {
  local desc=$1 timeout=$2; shift 2
  local deadline=$(( $(date +%s) + timeout ))
  until "$@" >/dev/null 2>&1; do
    if [ "$(date +%s)" -ge "$deadline" ]; then
      log "ERROR: timeout after ${timeout}s waiting for $desc"; return 1
    fi
    sleep 5
  done
}

# jitter <max seconds>: sleep for a random time.
jitter() { sleep $(( RANDOM % ($1 + 1) )); }

wait_for "local Docker" 300 docker info

state="$(docker info --format '{{.Swarm.LocalNodeState}}')"
case "$state" in
  active) log "already in a swarm" ;;
  inactive)
    # The first request of all nodes would arrive at the same time. Wait for a random time.
    jitter "$JITTER_MAX"
    tokfile="$(mktemp -p /run)"
    trap 'shred -u "$tokfile" 2>/dev/null || rm -f "$tokfile"' EXIT
    token=""
    for attempt in $(seq 1 "$JOIN_RETRIES"); do
      if [ -z "$token" ]; then
        log "request a join token, attempt $attempt/$JOIN_RETRIES"
        code="$(curl -s -m 10 -o "$tokfile" -w '%{http_code}' \
          --cacert "$TLS_DIR/ca.pem" --cert "$TLS_DIR/client-cert.pem" --key "$TLS_DIR/client-key.pem" \
          "https://$BOOTSTRAP_IP:$REMOTE_PORT/v1/worker-token?addr=$NODE_IP" || true)"
        case "$code" in
          200) token="$(cat "$tokfile")" ;;
          403) log "ERROR: the endpoint denied the request"; exit 66 ;;
          *) log "no token yet (http code $code)" ;;
        esac
      fi
      if [ -n "$token" ]; then
        log "swarm join, attempt $attempt/$JOIN_RETRIES"
        if docker swarm join --token "$token" --advertise-addr "$NODE_IP" \
             "$BOOTSTRAP_IP:2377" >/dev/null 2>&1; then
          break
        fi
      fi
      if [ "$attempt" -eq "$JOIN_RETRIES" ]; then
        log "ERROR: failed to join the swarm"; exit 1
      fi
      sleep $(( JOIN_INTERVAL + RANDOM % (JOIN_INTERVAL + 1) ))
    done
    token="" ;;
  *) log "ERROR: swarm state is '$state'"; exit 1 ;;
esac

wait_for "swarm state active" 120 \
  bash -c '[ "$(docker info --format "{{.Swarm.LocalNodeState}}")" = active ]'
log "joined the swarm"

# The node does not need the client credentials any more.
for f in "$TLS_DIR/client-key.pem" "$TLS_DIR/client-cert.pem" "$TLS_DIR/ca.pem" "$ENV_FILE"; do
  shred -u "$f" 2>/dev/null || rm -f "$f"
done
mkdir -p "$(dirname "$SENTINEL")"
date -u +%FT%TZ > "$SENTINEL"
log "done"
