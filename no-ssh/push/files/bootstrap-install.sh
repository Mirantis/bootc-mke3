#!/usr/bin/env bash
# POC: no-SSH cluster install, run on the bootstrap manager.
# 1. Run "docker swarm init".
# 2. Join each other node through its remote Docker API (mTLS).
# 3. Promote the nodes that have the role "manager".
# 4. Close the remote Docker API on each node. Docker restarts on the node.
# 5. Install MKE. The nodes run no MKE containers during the Docker restart.
# The script never prints the join token or the admin password.
# Exit code 64 means "mke install" failed. The unit does not restart on 64.
set -euo pipefail

CONF="${INSTALL_CONF:-/etc/mke3/install/install.env}"
NODES_FILE="${NODES_FILE:-/etc/mke3/install/nodes}"
SENTINEL="${SENTINEL:-/var/lib/mke3/install-done}"
MKE_VERSION_FILE="${MKE_VERSION_FILE:-/usr/run/mke.version}"
# shellcheck disable=SC1090
. "$CONF"
: "${BOOTSTRAP_IP:?}" "${REMOTE_PORT:?}" "${TLS_DIR:?}" "${MKE_URL:?}" "${ADMIN_USER:?}" "${ADMIN_PASS:?}"
MKE_FLAGS="${MKE_FLAGS:-}"
WAIT_TIMEOUT="${WAIT_TIMEOUT:-1800}"
JOIN_RETRIES="${JOIN_RETRIES:-5}"
JOIN_INTERVAL="${JOIN_INTERVAL:-10}"

log() { echo "bootstrap-install: $*"; }

if [ -f "$SENTINEL" ]; then
  log "sentinel $SENTINEL exists, nothing to do"; exit 0
fi

# Run "docker" against the Docker API of the node with the address $1.
rdocker() {
  local ip=$1; shift
  docker --tlsverify \
    --tlscacert "$TLS_DIR/ca.pem" \
    --tlscert "$TLS_DIR/client-cert.pem" \
    --tlskey "$TLS_DIR/client-key.pem" \
    -H "tcp://$ip:$REMOTE_PORT" "$@"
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

node_ready() { [ "$(docker node inspect "$1" --format '{{.Status.State}}')" = ready ]; }

# node_healthy <node id>: the node is Ready. A manager is also Reachable.
node_healthy() {
  node_ready "$1" || return 1
  [ "$(docker node inspect "$1" --format '{{.Spec.Role}}')" != manager ] ||
    [ "$(docker node inspect "$1" --format '{{if .ManagerStatus}}{{.ManagerStatus.Reachability}}{{end}}')" = reachable ]
}

# join_node <ip> <role>: join the node, wait until it is Ready, promote it if needed.
# The function sets NODE_ID[<ip>].
join_node() {
  local ip=$1 role=$2 state id attempt
  log "node $ip ($role): waiting for the remote Docker API"
  wait_for "Docker API on $ip" "$WAIT_TIMEOUT" rdocker "$ip" info
  state="$(rdocker "$ip" info --format '{{.Swarm.LocalNodeState}}')"
  case "$state" in
    active) log "node $ip: already in a swarm" ;;
    inactive)
      for attempt in $(seq 1 "$JOIN_RETRIES"); do
        log "node $ip: swarm join, attempt $attempt/$JOIN_RETRIES"
        if rdocker "$ip" swarm join --token "$TOKEN" \
             --advertise-addr "$ip" "$BOOTSTRAP_IP:2377" >/dev/null; then
          break
        fi
        if [ "$attempt" -eq "$JOIN_RETRIES" ]; then
          log "ERROR: node $ip failed to join"; return 1
        fi
        sleep "$JOIN_INTERVAL"
      done ;;
    *) log "ERROR: node $ip has swarm state '$state'"; return 1 ;;
  esac
  id="$(rdocker "$ip" info --format '{{.Swarm.NodeID}}')"
  wait_for "node $ip ($id) to be ready" 300 node_ready "$id"
  if [ "$role" = manager ] && [ "$(docker node inspect "$id" --format '{{.Spec.Role}}')" != manager ]; then
    log "node $ip: promote to manager"
    docker node promote "$id" >/dev/null
  fi
  # A promoted manager joins the raft group of the swarm. Docker must not
  # restart on the node before the manager is Reachable.
  wait_for "node $ip ($id) to be healthy" 300 node_healthy "$id"
  NODE_ID[$ip]=$id
}

# api_open <ip>: succeeds when the remote Docker API port accepts connections.
api_open() { timeout 5 bash -c 'exec 3<>"/dev/tcp/$0/$1"' "$1" "$REMOTE_PORT"; }
api_closed() { ! api_open "$1"; }

# close_api <ip>: close the remote Docker API of the node.
# The Docker daemon keeps its TCP listener until Docker restarts. The Docker API
# starts a privileged container that runs nsenter. nsenter starts
# mke3-close-docker-api.service in systemd of the host. The service waits for
# mke-images.service, removes the listener settings and restarts Docker.
# The mirantis/ucp image has nsenter. The node loads the image at first boot.
close_api() {
  local ip=$1 id=${NODE_ID[$1]}
  log "node $ip: waiting for the image mirantis/ucp:$MKE_VERSION"
  wait_for "image on $ip" "$WAIT_TIMEOUT" rdocker "$ip" image inspect "mirantis/ucp:$MKE_VERSION"
  log "node $ip: close the remote Docker API"
  rdocker "$ip" run --rm --pull never --privileged --pid=host \
    --entrypoint nsenter "mirantis/ucp:$MKE_VERSION" \
    -t 1 -m -u -i -n -p -- systemctl start --no-block mke3-close-docker-api.service >/dev/null
  wait_for "remote Docker API on $ip to close" "$WAIT_TIMEOUT" api_closed "$ip"
  # Wait for the swarm to notice the restart, then wait for a healthy node.
  sleep 20
  wait_for "node $ip ($id) to be healthy" 600 node_healthy "$id"
  log "node $ip: remote Docker API closed"
}

NODES_DONE="${NODES_DONE:-/var/lib/mke3/nodes-done}"
MKE_VERSION="$(cat "$MKE_VERSION_FILE")"
log "MKE version $MKE_VERSION"
wait_for "local Docker" 300 docker info

if [ ! -f "$NODES_DONE" ]; then
  if [ "$(docker info --format '{{.Swarm.LocalNodeState}}')" = inactive ]; then
    log "swarm init, advertise address $BOOTSTRAP_IP"
    docker swarm init --advertise-addr "$BOOTSTRAP_IP" >/dev/null
  fi
  TOKEN="$(docker swarm join-token -q worker)"

  declare -A NODE_ID
  ips=()
  while read -r ip role _; do
    case "$ip" in ''|'#'*) continue ;; esac
    join_node "$ip" "$role"
    ips+=("$ip")
  done < "$NODES_FILE"
  unset TOKEN

  # Close the nodes one after the other. The swarm keeps its quorum.
  for ip in "${ips[@]}"; do
    close_api "$ip"
  done

  # Erase the client credentials. The nodes no longer have a listener.
  for f in "$TLS_DIR/client-key.pem" "$TLS_DIR/client-cert.pem" "$TLS_DIR/ca.pem" "$NODES_FILE"; do
    shred -u "$f" 2>/dev/null || rm -f "$f"
  done
  mkdir -p "$(dirname "$NODES_DONE")"
  date -u +%FT%TZ > "$NODES_DONE"
  log "nodes joined, remote Docker API closed on all nodes, client key erased"
fi

# shellcheck disable=SC2143
all_ready() { [ -z "$(docker node ls --format '{{.Status}}' | grep -v '^Ready')" ]; }
wait_for "all swarm nodes to be Ready" 300 all_ready

if [ -z "$(docker ps -f name=ucp- -q)" ]; then
  log "MKE install"
  # MKE_FLAGS is a list of flags. The shell must split it.
  # shellcheck disable=SC2086
  docker run --rm --security-opt label=disable \
    -v /var/run/docker.sock:/var/run/docker.sock \
    "mirantis/ucp:$MKE_VERSION" install \
    --admin-username "$ADMIN_USER" --admin-password "$ADMIN_PASS" \
    --san="$MKE_URL" $MKE_FLAGS || { log "ERROR: mke install failed"; exit 64; }
else
  log "MKE containers exist, skip install"
fi

mke_ping() { curl -skf -m 5 "https://127.0.0.1/_ping"; }
wait_for "MKE to answer on /_ping" 600 mke_ping
wait_for "all swarm nodes to be Ready" 300 all_ready

mkdir -p "$(dirname "$SENTINEL")"
date -u +%FT%TZ > "$SENTINEL"
shred -u "$CONF" 2>/dev/null || rm -f "$CONF"
log "done"
