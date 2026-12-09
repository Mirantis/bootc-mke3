#!/usr/bin/env bash
# mke3-endpoint-join: join this node to the swarm of the bootstrap node.
# The unit mke3-endpoint-join.service runs this script when /etc/mke3/join-client/join.env exists.
# 1. Get the worker join token from the join endpoint of the bootstrap node (mTLS).
# 2. Run "docker swarm join" on this node.
# 3. Shred the client key.
# The bootstrap node promotes the nodes that have the role "manager".
# The script never prints the join token.
# Exit codes: 66 the endpoint denied the request, 69 this node is already in another swarm.
# The unit does not restart on 66 and 69.
# The script keeps the token in a file on tmpfs until the node has joined. A restart of the
# script then does not ask the endpoint again. The endpoint counts the requests of a certificate.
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
TOKEN_CACHE="${TOKEN_CACHE:-/run/mke3/join-token}"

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
# A join that did not finish leaves the node in the state "pending" or "error". The node is in no swarm.
# Leave that state, or every later attempt fails with "already part of a swarm" (found on AWS, scenario N1).
case "$state" in
  pending|error)
    log "swarm state is '$state': leave it and join again"
    docker swarm leave --force >/dev/null 2>&1 || true
    state="$(docker info --format '{{.Swarm.LocalNodeState}}')" ;;
esac
case "$state" in
  active)
    # The node must be in the swarm of the bootstrap node. A node of another swarm is a mistake of the
    # provisioning. The script does not leave that swarm. An operator decides what to do.
    managers="$(docker info --format '{{range .Swarm.RemoteManagers}}{{.Addr}} {{end}}' 2>/dev/null || true)"
    case " $managers " in
      *" $BOOTSTRAP_IP:2377 "*) log "already in the swarm of the bootstrap node" ;;
      *) log "ERROR: this node is in a swarm that does not have the bootstrap node $BOOTSTRAP_IP:2377 as a manager (managers: ${managers:-none}). Run 'docker swarm leave --force' on this node, or provision it again."
         exit 69 ;;
    esac ;;
  inactive)
    # The first request of all nodes would arrive at the same time. Wait for a random time.
    jitter "$JITTER_MAX"
    tokfile="$(mktemp -p /run)"; errfile="$(mktemp -p /run)"
    trap 'shred -u "$tokfile" 2>/dev/null || rm -f "$tokfile"; rm -f "$errfile"' EXIT
    token=""
    install -d -m 0700 "$(dirname "$TOKEN_CACHE")"
    if [ -s "$TOKEN_CACHE" ]; then
      token="$(cat "$TOKEN_CACHE")"; log "use the join token of an earlier run"
    fi
    for attempt in $(seq 1 "$JOIN_RETRIES"); do
      if [ -z "$token" ]; then
        log "request a join token, attempt $attempt/$JOIN_RETRIES"
        rc=0
        code="$(curl -sS -m 10 -o "$tokfile" -w '%{http_code}' \
          --cacert "$TLS_DIR/ca.pem" --cert "$TLS_DIR/client-cert.pem" --key "$TLS_DIR/client-key.pem" \
          "https://$BOOTSTRAP_IP:$REMOTE_PORT/v1/worker-token?addr=$NODE_IP" 2> "$errfile")" || rc=$?
        case "$code" in
          200) token="$(cat "$tokfile")"
               ( umask 077; printf '%s\n' "$token" > "$TOKEN_CACHE" ) ;;
          403) log "ERROR: the endpoint denied the request"; exit 66 ;;
          *) # The text of curl names the reason, for example a certificate that is not valid yet.
             log "no token yet (http code $code, curl exit code $rc: $(tail -n 1 "$errfile" | cut -c1-200))" ;;
        esac
      fi
      if [ -n "$token" ]; then
        log "swarm join, attempt $attempt/$JOIN_RETRIES"
        if docker swarm join --token "$token" --advertise-addr "$NODE_IP" \
             "$BOOTSTRAP_IP:2377" >/dev/null 2> "$errfile"; then
          break
        fi
        # The error text of docker does not contain the token.
        log "swarm join failed: $(tail -n 1 "$errfile" | cut -c1-200)"
        # A failed join can leave the node half joined. Leave before the next attempt.
        docker swarm leave --force >/dev/null 2>&1 || true
      fi
      if [ "$attempt" -eq "$JOIN_RETRIES" ]; then
        # The next run asks for a new token.
        shred -u "$TOKEN_CACHE" 2>/dev/null || rm -f "$TOKEN_CACHE"
        log "ERROR: failed to join the swarm"; exit 1
      fi
      sleep $(( JOIN_INTERVAL + RANDOM % (JOIN_INTERVAL + 1) ))
    done
    token=""
    shred -u "$TOKEN_CACHE" 2>/dev/null || rm -f "$TOKEN_CACHE" ;;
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
