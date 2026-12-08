#!/usr/bin/env bash
# POC (pull design): no-SSH cluster install, run on the bootstrap manager.
# The Docker daemon of this node has a TLS listener. Each other node joins by itself.
# 1. Run "docker swarm init".
# 2. Wait for each node of the node list. Promote the nodes that have the role "manager".
# 3. Close the TLS listener. Docker restarts on this node.
# 4. Install MKE.
# The script never prints the join token or the admin password.
# Exit code 64 means "mke install" failed. The unit does not restart on 64.
set -euo pipefail

CONF="${INSTALL_CONF:-/etc/mke3/install/install.env}"
NODES_FILE="${NODES_FILE:-/etc/mke3/install/nodes}"
SENTINEL="${SENTINEL:-/var/lib/mke3/install-done}"
NODES_DONE="${NODES_DONE:-/var/lib/mke3/nodes-done}"
MKE_VERSION_FILE="${MKE_VERSION_FILE:-/usr/run/mke.version}"
# shellcheck disable=SC1090
. "$CONF"
: "${BOOTSTRAP_IP:?}" "${REMOTE_PORT:?}" "${MKE_URL:?}" "${ADMIN_USER:?}" "${ADMIN_PASS:?}"
MKE_FLAGS="${MKE_FLAGS:-}"
WAIT_TIMEOUT="${WAIT_TIMEOUT:-1800}"

log() { echo "pull-install: $*"; }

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

node_ready() { [ "$(docker node inspect "$1" --format '{{.Status.State}}')" = ready ]; }

# node_healthy <node id>: the node is Ready. A manager is also Reachable.
node_healthy() {
  node_ready "$1" || return 1
  [ "$(docker node inspect "$1" --format '{{.Spec.Role}}')" != manager ] ||
    [ "$(docker node inspect "$1" --format '{{if .ManagerStatus}}{{.ManagerStatus.Reachability}}{{end}}')" = reachable ]
}

# all_healthy: every node of the swarm is healthy.
all_healthy() {
  local id
  for id in $(docker node ls -q); do node_healthy "$id" || return 1; done
}

# node_id_by_addr <ip>: print the swarm node ID of the node with the address <ip>.
node_id_by_addr() {
  local id
  for id in $(docker node ls -q); do
    [ "$(docker node inspect "$id" --format '{{.Status.Addr}}')" = "$1" ] && { echo "$id"; return 0; }
  done
  return 1
}

# register_node <ip> <role>: wait for the node to join, then promote it if needed.
register_node() {
  local ip=$1 role=$2 id
  log "node $ip ($role): waiting for the node to join"
  wait_for "node $ip to join" "$WAIT_TIMEOUT" node_id_by_addr "$ip"
  id="$(node_id_by_addr "$ip")"
  wait_for "node $ip ($id) to be ready" 300 node_ready "$id"
  if [ "$role" = manager ] && [ "$(docker node inspect "$id" --format '{{.Spec.Role}}')" != manager ]; then
    log "node $ip: promote to manager"
    docker node promote "$id" >/dev/null
  fi
  # A promoted manager joins the raft group of the swarm.
  # Docker must not restart on a node before the manager is Reachable.
  wait_for "node $ip ($id) to be healthy" 300 node_healthy "$id"
}

# api_open <ip>: succeeds when the TLS listener port accepts connections.
api_open() { timeout 5 bash -c 'exec 3<>"/dev/tcp/$0/$1"' "$1" "$REMOTE_PORT"; }
api_closed() { ! api_open "$1"; }

MKE_VERSION="$(cat "$MKE_VERSION_FILE")"
log "MKE version $MKE_VERSION"
wait_for "local Docker" 300 docker info

if [ ! -f "$NODES_DONE" ]; then
  if [ "$(docker info --format '{{.Swarm.LocalNodeState}}')" = inactive ]; then
    log "swarm init, advertise address $BOOTSTRAP_IP"
    docker swarm init --advertise-addr "$BOOTSTRAP_IP" >/dev/null
  fi

  # Register the nodes one after the other. The swarm keeps its quorum.
  while read -r ip role _; do
    case "$ip" in ''|'#'*) continue ;; esac
    register_node "$ip" "$role"
  done < "$NODES_FILE"

  # The close unit waits for mke-images.service, removes the listener settings
  # and restarts Docker. This unit has "Wants" and no "Requires" for Docker,
  # so the restart does not stop this script.
  log "close the TLS listener of this node"
  systemctl start mke3-close-docker-api.service
  wait_for "local Docker" 300 docker info
  # Wait for the nodes to notice the restart, then wait for a healthy swarm.
  sleep 20
  wait_for "all swarm nodes to be healthy" 600 all_healthy
  wait_for "the TLS listener to close" 60 api_closed 127.0.0.1

  mkdir -p "$(dirname "$NODES_DONE")"
  date -u +%FT%TZ > "$NODES_DONE"
  log "nodes joined, TLS listener closed"
fi

wait_for "all swarm nodes to be healthy" 300 all_healthy

# The restart of Docker also restarts mke-images.service. The unit loads the
# images again. Wait until the unit has finished.
mke_images_done() { [ "$(systemctl show -p ActiveState --value mke-images.service)" = active ]; }
wait_for "mke-images.service to finish" 900 mke_images_done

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
wait_for "all swarm nodes to be healthy" 300 all_healthy

mkdir -p "$(dirname "$SENTINEL")"
date -u +%FT%TZ > "$SENTINEL"
shred -u "$CONF" 2>/dev/null || rm -f "$CONF"
log "done"
