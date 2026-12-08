#!/usr/bin/env bash
# POC (pull design): join this node to the swarm of the bootstrap node.
# 1. Call the Docker API of the bootstrap node (mTLS) to get the worker join token.
# 2. Run "docker swarm join" on this node.
# 3. Erase the client key.
# The bootstrap node promotes the nodes that have the role "manager".
# The script never prints the join token.
set -euo pipefail

ENV_FILE="${PULL_ENV:-/etc/mke3/pull/pull.env}"
SENTINEL="${SENTINEL:-/var/lib/mke3/pull-joined}"
# shellcheck disable=SC1090
. "$ENV_FILE"
: "${BOOTSTRAP_IP:?}" "${REMOTE_PORT:?}" "${NODE_IP:?}" "${TLS_DIR:?}"
WAIT_TIMEOUT="${WAIT_TIMEOUT:-1800}"
JOIN_RETRIES="${JOIN_RETRIES:-60}"
JOIN_INTERVAL="${JOIN_INTERVAL:-10}"

log() { echo "pull-join: $*"; }

if [ -f "$SENTINEL" ]; then
  log "sentinel $SENTINEL exists, nothing to do"; exit 0
fi

# Run "docker" against the Docker API of the bootstrap node.
rdocker() {
  docker --tlsverify \
    --tlscacert "$TLS_DIR/ca.pem" \
    --tlscert "$TLS_DIR/client-cert.pem" \
    --tlskey "$TLS_DIR/client-key.pem" \
    -H "tcp://$BOOTSTRAP_IP:$REMOTE_PORT" "$@"
}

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

wait_for "local Docker" 300 docker info

state="$(docker info --format '{{.Swarm.LocalNodeState}}')"
case "$state" in
  active) log "already in a swarm" ;;
  inactive)
    log "waiting for the Docker API of the bootstrap node $BOOTSTRAP_IP"
    wait_for "Docker API of $BOOTSTRAP_IP" "$WAIT_TIMEOUT" rdocker info
    for attempt in $(seq 1 "$JOIN_RETRIES"); do
      log "swarm join, attempt $attempt/$JOIN_RETRIES"
      # The command fails until the bootstrap node has run "docker swarm init".
      if TOKEN="$(rdocker swarm join-token -q worker 2>/dev/null)" &&
         docker swarm join --token "$TOKEN" --advertise-addr "$NODE_IP" \
           "$BOOTSTRAP_IP:2377" >/dev/null 2>&1; then
        unset TOKEN
        break
      fi
      unset TOKEN
      if [ "$attempt" -eq "$JOIN_RETRIES" ]; then
        log "ERROR: failed to join the swarm"; exit 1
      fi
      sleep "$JOIN_INTERVAL"
    done ;;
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
