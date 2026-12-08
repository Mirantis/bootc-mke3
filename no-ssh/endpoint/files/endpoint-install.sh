#!/usr/bin/env bash
# POC (endpoint design): no-SSH cluster install, run on the bootstrap manager.
# 1. Run "docker swarm init".
# 2. Start the join endpoint. It serves the worker join token over mTLS.
# 3. Promote the nodes that the endpoint served with the role "manager".
# 4. Wait until the nodes have joined. Check that no unknown node joined.
#    If MIN_NODES is lower than EXPECTED_NODES, the script continues without
#    the missing workers after no new node joined for JOIN_GRACE seconds.
# 5. Stop the join endpoint, shred its key and rotate the worker token.
# 6. Install MKE.
# Docker does not restart on this node. The script never prints the token or the password.
# Exit codes: 64 "mke install" failed, 65 an unknown node joined, 67 too few nodes
# joined in time. The unit does not restart on 64, 65 and 67.
set -euo pipefail

CONF="${INSTALL_CONF:-/etc/mke3/install/install.env}"
JOIN_DIR="${JOIN_DIR:-/etc/mke3/join}"
TOKEN_FILE="${TOKEN_FILE:-/run/mke3/join-api/token}"
LEDGER="${LEDGER:-/var/lib/private/mke3-join/ledger}"
SENTINEL="${SENTINEL:-/var/lib/mke3/install-done}"
NODES_DONE="${NODES_DONE:-/var/lib/mke3/nodes-done}"
CLOSED="${CLOSED:-/var/lib/mke3/endpoint-closed}"
MKE_VERSION_FILE="${MKE_VERSION_FILE:-/usr/run/mke.version}"
# shellcheck disable=SC1090
. "$CONF"
: "${BOOTSTRAP_IP:?}" "${REMOTE_PORT:?}" "${MKE_URL:?}" "${ADMIN_USER:?}" "${ADMIN_PASS:?}" "${EXPECTED_NODES:?}"
MKE_FLAGS="${MKE_FLAGS:-}"
MIN_NODES="${MIN_NODES:-$EXPECTED_NODES}"
JOIN_TIMEOUT="${JOIN_TIMEOUT:-3600}"
JOIN_GRACE="${JOIN_GRACE:-300}"
REPORT_INTERVAL="${REPORT_INTERVAL:-60}"
REPORT_MAX_LINES="${REPORT_MAX_LINES:-20}"
POLL_INTERVAL="${POLL_INTERVAL:-5}"

log() { echo "endpoint-install: $*"; }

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

# snapshot: read the swarm with two Docker calls. The function sets NODES to one line
# for each node: "<id> <addr> <role> <state> <reachability>".
NODES=""
snapshot() {
  local ids
  ids="$(docker node ls -q)" || return 1
  if [ -z "$ids" ]; then NODES=""; return 0; fi
  # shellcheck disable=SC2086
  NODES="$(docker node inspect $ids --format \
    '{{.ID}} {{.Status.Addr}} {{.Spec.Role}} {{.Status.State}} {{if .ManagerStatus}}{{.ManagerStatus.Reachability}}{{else}}-{{end}}')"
}

count_nodes() { awk 'NF { n++ } END { print n + 0 }' <<< "$NODES"; }
count_managers() { awk '$3 == "manager" { n++ } END { print n + 0 }' <<< "$NODES"; }

# unhealthy_nodes: print the lines of NODES for nodes that are not healthy.
# A node is healthy when it is Ready. A manager must also be Reachable.
unhealthy_nodes() { awk 'NF && !($4 == "ready" && ($3 != "manager" || $5 == "reachable"))' <<< "$NODES"; }

# node_healthy_now <node id>: read the swarm and check one node.
node_healthy_now() {
  snapshot || return 1
  awk -v id="$1" '$1 == id && $4 == "ready" && ($3 != "manager" || $5 == "reachable") { f = 1 } END { exit !f }' <<< "$NODES"
}

# want_managers: the managers in the allow file, and the bootstrap node.
want_managers() { awk '$3 == "manager" { n++ } END { print n + 1 }' "$JOIN_DIR/allow"; }

# ledger_managers: print the addresses of the managers that the endpoint served.
ledger_managers() {
  [ -f "$LEDGER" ] || return 0
  awk '$5 == "manager" { print $4 }' "$LEDGER" | sort -u
}

# promote_managers: promote each ledger manager that has joined. One manager after the other.
# The function reads the swarm again after a promotion.
promote_managers() {
  local addr id role
  for addr in $(ledger_managers); do
    read -r id _ role _ < <(awk -v a="$addr" '$2 == a' <<< "$NODES") || true
    [ -n "${id:-}" ] || continue
    if [ "$role" != manager ]; then
      log "promote node $addr to manager"
      docker node promote "$id" >/dev/null
      # A promoted manager joins the raft group of the swarm. The next step must wait for it.
      wait_for "node $addr to be healthy" 300 node_healthy_now "$id" || return 1
    fi
  done
}

# full_state: all expected nodes joined and are healthy.
full_state() {
  [ "$(count_nodes)" -eq "$EXPECTED_NODES" ] &&
    [ "$(count_managers)" -eq "$(want_managers)" ] &&
    [ -z "$(unhealthy_nodes)" ]
}

# partial_state: at least MIN_NODES joined and are healthy. All managers joined.
partial_state() {
  [ "$(count_nodes)" -ge "$MIN_NODES" ] &&
    [ "$(count_managers)" -eq "$(want_managers)" ] &&
    [ -z "$(unhealthy_nodes)" ]
}

# missing_nodes: print one line for each node of the allow file that is not in the swarm.
missing_nodes() {
  local cn ips role _max ip state
  while read -r cn ips role _max; do
    { [ -n "$cn" ] && [ "$role" != test ]; } || continue
    for ip in ${ips//,/ }; do
      if awk -v a="$ip" '$2 == a { f = 1 } END { exit !f }' <<< "$NODES"; then continue; fi
      if [ -f "$LEDGER" ] && awk -v a="$ip" '$4 == a { f = 1 } END { exit !f }' "$LEDGER"; then
        state="got the token, has not joined"
      else
        state="has not asked for the token"
      fi
      echo "$cn@$ip ($role): $state"
    done
  done < "$JOIN_DIR/allow"
}

# log_waiting: log the nodes that are missing and the nodes that are not healthy.
log_waiting() {
  local lines total
  lines="$(missing_nodes)"
  total="$(awk 'NF { n++ } END { print n + 0 }' <<< "$lines")"
  if [ "$total" -gt 0 ]; then
    head -n "$REPORT_MAX_LINES" <<< "$lines" | while read -r line; do log "  missing: $line"; done
    [ "$total" -le "$REPORT_MAX_LINES" ] || log "  missing: and $(( total - REPORT_MAX_LINES )) more"
  fi
  unhealthy_nodes | while read -r _ addr role state reach; do
    log "  not healthy: $addr ($role) state=$state reachability=$reach"
  done
}

# unknown_nodes: print the addresses of swarm nodes that the endpoint never served.
unknown_nodes() {
  local addr
  awk 'NF { print $2 }' <<< "$NODES" | while read -r addr; do
    [ "$addr" = "$BOOTSTRAP_IP" ] && continue
    { [ -f "$LEDGER" ] && awk -v a="$addr" '$4 == a { f = 1 } END { exit !f }' "$LEDGER"; } || echo "$addr"
  done
}

api_open() { timeout 5 bash -c 'exec 3<>"/dev/tcp/$0/$1"' "$BOOTSTRAP_IP" "$REMOTE_PORT"; }

stop_endpoint() {
  systemctl stop mke3-join-api.service || true
  for f in "$JOIN_DIR/server-key.pem" "$JOIN_DIR/server-cert.pem" "$JOIN_DIR/ca.pem" "$TOKEN_FILE"; do
    shred -u "$f" 2>/dev/null || rm -f "$f"
  done
}

# wait_for_nodes: wait until the nodes have joined. The function returns when
#   - all EXPECTED_NODES nodes joined and are healthy, or
#   - at least MIN_NODES nodes joined and no new node joined for JOIN_GRACE seconds, or
#   - JOIN_TIMEOUT passed and at least MIN_NODES nodes joined.
# In every other case it stops the endpoint and exits with the code 65 or 67.
wait_for_nodes() {
  local now deadline last_total=-1 last_change next_report=0 total
  now="$(date +%s)"; deadline=$(( now + JOIN_TIMEOUT )); last_change=$now
  while true; do
    snapshot
    total="$(count_nodes)"
    if [ "$total" -gt "$EXPECTED_NODES" ]; then
      log "ERROR: the swarm has $total nodes. The install expects $EXPECTED_NODES."
      stop_endpoint; exit 65
    fi
    promote_managers || { log_waiting; stop_endpoint; exit 67; }
    snapshot
    total="$(count_nodes)"
    if full_state; then
      log "all $EXPECTED_NODES nodes joined and are healthy"; return 0
    fi
    now="$(date +%s)"
    if [ "$total" != "$last_total" ]; then last_total=$total; last_change=$now; fi
    if partial_state && [ $(( now - last_change )) -ge "$JOIN_GRACE" ]; then
      log "WARNING: continue with $total of $EXPECTED_NODES nodes (minimum $MIN_NODES). No new node joined for ${JOIN_GRACE}s."
      log_waiting; return 0
    fi
    if [ "$now" -ge "$deadline" ]; then
      if partial_state; then
        log "WARNING: continue with $total of $EXPECTED_NODES nodes (minimum $MIN_NODES). The join time of ${JOIN_TIMEOUT}s is over."
        log_waiting; return 0
      fi
      log "ERROR: $total of $EXPECTED_NODES nodes joined within ${JOIN_TIMEOUT}s. The minimum is $MIN_NODES, and all managers must join."
      log_waiting; stop_endpoint; exit 67
    fi
    if [ "$now" -ge "$next_report" ]; then
      log "$total of $EXPECTED_NODES nodes joined (minimum $MIN_NODES)"
      log_waiting; next_report=$(( now + REPORT_INTERVAL ))
    fi
    sleep "$POLL_INTERVAL"
  done
}

# For tests: load the functions and stop here.
[ "${SOURCE_ONLY:-}" = 1 ] && return 0

MKE_VERSION="$(cat "$MKE_VERSION_FILE")"
log "MKE version $MKE_VERSION"
wait_for "local Docker" 300 docker info
docker_since="$(systemctl show -p ActiveEnterTimestampMonotonic --value docker.service)"

if [ ! -f "$NODES_DONE" ]; then
  if [ "$(docker info --format '{{.Swarm.LocalNodeState}}')" = inactive ]; then
    log "swarm init, advertise address $BOOTSTRAP_IP"
    docker swarm init --advertise-addr "$BOOTSTRAP_IP" >/dev/null
  fi

  log "start the join endpoint on $BOOTSTRAP_IP:$REMOTE_PORT"
  install -d -m 0700 "$(dirname "$TOKEN_FILE")"
  ( umask 077; docker swarm join-token -q worker > "$TOKEN_FILE" )
  systemctl restart mke3-join-api.service
  wait_for "the join endpoint to listen" 30 api_open

  wait_for_nodes

  snapshot
  unknown="$(unknown_nodes)"
  if [ -n "$unknown" ]; then
    log "ERROR: nodes that the endpoint never served joined the swarm: $(echo "$unknown" | tr '\n' ' ')"
    stop_endpoint; exit 65
  fi

  mkdir -p "$(dirname "$NODES_DONE")"
  date -u +%FT%TZ > "$NODES_DONE"
fi

# Close the endpoint. A rerun of this step after a crash is safe.
if [ ! -f "$CLOSED" ]; then
  old_token="$(docker swarm join-token -q worker)"
  stop_endpoint
  docker swarm join-token --rotate worker >/dev/null
  [ "$(docker swarm join-token -q worker)" != "$old_token" ] || { log "ERROR: the token did not change"; exit 1; }
  unset old_token
  mkdir -p "$(dirname "$CLOSED")"
  date -u +%FT%TZ > "$CLOSED"
  log "join endpoint stopped, keys shredded, worker token rotated"
fi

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
healthy_now() { snapshot && [ -z "$(unhealthy_nodes)" ]; }
wait_for "all swarm nodes to be healthy" 300 healthy_now

if [ "$docker_since" = "$(systemctl show -p ActiveEnterTimestampMonotonic --value docker.service)" ]; then
  log "Docker did not restart during the install"
else
  log "Docker restarted during the install"
fi
mkdir -p "$(dirname "$SENTINEL")"
date -u +%FT%TZ > "$SENTINEL"
shred -u "$CONF" 2>/dev/null || rm -f "$CONF"
log "done"
