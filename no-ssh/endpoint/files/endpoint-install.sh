#!/usr/bin/env bash
# mke3-endpoint-install: SSH-free cluster install, run on the bootstrap manager.
# The unit mke3-endpoint-install.service runs this script when /etc/mke3/install/install.env exists.
# 1. Run "docker swarm init".
# 2. Open its port in firewalld (a runtime rule). Start the join endpoint. It serves the worker join token over mTLS.
# 3. Promote the nodes that the endpoint served with the role "manager".
# 4. Wait until the nodes have joined. Check that no unknown node joined.
#    If MIN_NODES is lower than EXPECTED_NODES, the script continues without
#    the missing workers after no new node joined for JOIN_GRACE seconds.
# 5. Stop the join endpoint, close its port, shred its key and rotate the worker token.
# 6. Install MKE.
# Docker does not restart on this node. The script never prints the token or the password.
# Exit codes: 64 "mke install" failed, 65 an unknown node joined or too many nodes joined,
# 67 too few nodes joined in time or a manager is not healthy, 68 the MKE install was
# interrupted and MKE does not answer. The unit does not restart on these codes.
# On 65 and 67 the script stops the endpoint and rotates the worker token first.
# A marker file keeps the exit code over a reboot of the node.
set -euo pipefail

CONF="${INSTALL_CONF:-/etc/mke3/install/install.env}"
JOIN_DIR="${JOIN_DIR:-/etc/mke3/join}"
TOKEN_FILE="${TOKEN_FILE:-/run/mke3/join-api/token}"
LEDGER="${LEDGER:-/var/lib/private/mke3-join/ledger}"
SENTINEL="${SENTINEL:-/var/lib/mke3/install-done}"
NODES_DONE="${NODES_DONE:-/var/lib/mke3/nodes-done}"
CLOSED="${CLOSED:-/var/lib/mke3/endpoint-closed}"
ABORT_MARKER="${ABORT_MARKER:-/var/lib/mke3/install-aborted}"
MKE_DONE="${MKE_DONE:-/var/lib/mke3/mke-installed}"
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
PING_TIMEOUT="${PING_TIMEOUT:-600}"
PROMOTE_TIMEOUT="${PROMOTE_TIMEOUT:-300}"
HEALTH_TIMEOUT="${HEALTH_TIMEOUT:-300}"

log() { echo "endpoint-install: $*"; }

if [ -f "$SENTINEL" ]; then
  log "sentinel $SENTINEL exists, nothing to do"; exit 0
fi

# An earlier run stopped with a final error. Do not run again. Provision the node again,
# or remove the marker after a repair.
if [ -f "$ABORT_MARKER" ]; then
  code="$(cat "$ABORT_MARKER" 2>/dev/null || true)"
  [[ "$code" =~ ^6[4-9]$ ]] || code=67
  log "ERROR: an earlier run of the install stopped with the exit code $code. See $ABORT_MARKER. Provision the node again, or remove the file after a repair."
  exit "$code"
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
      wait_for "node $addr to be healthy" "$PROMOTE_TIMEOUT" node_healthy_now "$id" || return 1
    fi
  done
}

# full_state: all expected nodes joined and are healthy.
full_state() {
  [ "$(count_nodes)" -eq "$EXPECTED_NODES" ] &&
    [ "$(count_managers)" -eq "$(want_managers)" ] &&
    [ -z "$(unhealthy_nodes)" ]
}

# count_healthy: the number of healthy nodes. count_healthy_managers: the number of healthy managers.
count_healthy() {
  awk 'NF && $4 == "ready" && ($3 != "manager" || $5 == "reachable") { n++ } END { print n + 0 }' <<< "$NODES"
}
count_healthy_managers() { awk '$3 == "manager" && $4 == "ready" && $5 == "reachable" { n++ } END { print n + 0 }' <<< "$NODES"; }

# partial_state: at least MIN_NODES nodes are healthy and all managers are healthy.
# A worker that is not healthy (for example, it stopped after it joined) counts as missing.
partial_state() {
  [ "$(count_healthy)" -ge "$MIN_NODES" ] &&
    [ "$(count_healthy_managers)" -eq "$(want_managers)" ]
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

# remove_unhealthy_workers: remove the workers that are not ready from the swarm.
# A worker that is down can make the MKE install wait for it (found on AWS, scenario W2: the install did
# not finish with a worker down). A removed worker can join later with the no-touch join.
remove_unhealthy_workers() {
  local id addr state
  snapshot
  awk '$3 == "worker" && $4 != "ready" { print $1, $2, $4 }' <<< "$NODES" | while read -r id addr state; do
    log "WARNING: remove the worker $addr (state $state) from the swarm"
    docker node rm --force "$id" >/dev/null 2>&1 || log "WARNING: could not remove the worker $addr"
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

# set_join_window: set the maximum run time of the join endpoint in a runtime drop-in.
# The endpoint stops by itself a little after the controller stops waiting.
set_join_window() {
  local dir=/run/systemd/system/mke3-join-api.service.d
  mkdir -p "$dir"
  printf '[Service]\nRuntimeMaxSec=%s\n' "$(( JOIN_TIMEOUT + 60 ))" > "$dir/10-window.conf"
  systemctl daemon-reload
}

api_open() { timeout 5 bash -c 'exec 3<>"/dev/tcp/$0/$1"' "$BOOTSTRAP_IP" "$REMOTE_PORT"; }

# firewalld: the port of the join endpoint is open only while the endpoint runs.
# The runtime rule disappears at a reboot. The controller opens it again when it starts again.
FW_SERVICE="${FW_SERVICE:-mke_join_endpoint}"
fw_active() { command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; }
fw_open() {
  if fw_active; then
    firewall-cmd --zone=public --add-service="$FW_SERVICE" >/dev/null ||
      { log "ERROR: cannot open the port of the join endpoint in firewalld"; exit 1; }
    log "firewalld: port $REMOTE_PORT of the join endpoint is open"
  else
    log "firewalld is not running: the controller does not change its rules"
  fi
}
fw_close() {
  fw_active || return 0
  firewall-cmd --zone=public --remove-service="$FW_SERVICE" >/dev/null 2>&1 || true
  firewall-cmd --permanent --zone=public --remove-service="$FW_SERVICE" >/dev/null 2>&1 || true
  log "firewalld: port $REMOTE_PORT of the join endpoint is closed"
}

stop_endpoint() {
  systemctl stop mke3-join-api.service || true
  fw_close
  for f in "$JOIN_DIR/server-key.pem" "$JOIN_DIR/server-cert.pem" "$JOIN_DIR/ca.pem" "$TOKEN_FILE"; do
    shred -u "$f" 2>/dev/null || rm -f "$f"
  done
}

# fail_final <code> <message>: write the marker and stop with the exit code. The unit does not restart.
fail_final() {
  local code=$1; shift
  log "ERROR: $*"
  mkdir -p "$(dirname "$ABORT_MARKER")"; echo "$code" > "$ABORT_MARKER"
  exit "$code"
}

# abort_install <code> <message>: stop the endpoint, shred its keys, rotate the worker token and stop.
# A node or an attacker that holds the old token cannot join after this.
abort_install() {
  local code=$1; shift
  log "ERROR: $*"
  stop_endpoint
  if docker swarm join-token --rotate worker >/dev/null 2>&1; then log "worker token rotated"; else log "WARNING: the worker token was not rotated"; fi
  mkdir -p "$(dirname "$ABORT_MARKER")"; echo "$code" > "$ABORT_MARKER"
  exit "$code"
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
      abort_install 65 "the swarm has $total nodes. The install expects $EXPECTED_NODES."
    fi
    promote_managers || { log_waiting; abort_install 67 "a promoted manager did not become healthy within ${PROMOTE_TIMEOUT}s"; }
    snapshot
    total="$(count_nodes)"
    if full_state; then
      log "all $EXPECTED_NODES nodes joined and are healthy"; return 0
    fi
    now="$(date +%s)"
    if [ "$total" != "$last_total" ]; then last_total=$total; last_change=$now; fi
    if partial_state && [ $(( now - last_change )) -ge "$JOIN_GRACE" ]; then
      log "WARNING: continue with $(count_healthy) healthy of $EXPECTED_NODES nodes (minimum $MIN_NODES). No new node joined for ${JOIN_GRACE}s."
      log_waiting; return 0
    fi
    if [ "$now" -ge "$deadline" ]; then
      if partial_state; then
        log "WARNING: continue with $(count_healthy) healthy of $EXPECTED_NODES nodes (minimum $MIN_NODES). The join time of ${JOIN_TIMEOUT}s is over."
        log_waiting; return 0
      fi
      log_waiting
      abort_install 67 "$(count_healthy) healthy of $EXPECTED_NODES nodes within ${JOIN_TIMEOUT}s. The minimum is $MIN_NODES, and all managers must be healthy."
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
  set_join_window
  fw_open
  systemctl restart mke3-join-api.service
  wait_for "the join endpoint to listen" 30 api_open

  wait_for_nodes
  remove_unhealthy_workers

  snapshot
  unknown="$(unknown_nodes)"
  if [ -n "$unknown" ]; then
    abort_install 65 "nodes that the endpoint never served joined the swarm: $(echo "$unknown" | tr '\n' ' ')"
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

mke_ping() { curl -skf -m 5 "https://127.0.0.1/_ping"; }
# mke_complete: succeeds when the worker agent service of MKE 3.9 exists. The MKE install creates it at the end.
mke_complete() {
  local names
  names="$(docker service ls --format '{{.Name}}' 2>/dev/null)" || return 1
  grep -qE '^ucp-(worker-)?agent(-x)?$' <<< "$names"
}

# mke_ready: wait until MKE answers. If it does not, the install is not usable and a restart would not help.
mke_ready() {
  wait_for "MKE to answer on /_ping" "$PING_TIMEOUT" mke_ping ||
    fail_final 68 "MKE does not answer on /_ping within ${PING_TIMEOUT}s. The MKE install may be interrupted. Run 'docker run --rm -v /var/run/docker.sock:/var/run/docker.sock mirantis/ucp:$MKE_VERSION uninstall-ucp' and provision the node again."
}

if [ -f "$MKE_DONE" ]; then
  log "MKE is installed, skip install"
elif [ -n "$(docker ps -a -f name=ucp- -q)" ]; then
  # An earlier run started the install and stopped (a crash or a reboot). MKE is usable only if it answers.
  log "MKE containers exist and the install did not finish in this run. Check that MKE is complete."
  mke_ready
  # The ping alone is not enough. After an interrupted install, the manager can answer while the worker
  # agent service does not exist, and MKE shows every worker as down (found on AWS, scenario B2).
  mke_complete || fail_final 68 "MKE answers, but the install is not complete: the worker agent service of MKE does not exist. Run 'docker run --rm -v /var/run/docker.sock:/var/run/docker.sock mirantis/ucp:$MKE_VERSION uninstall-ucp' and provision the node again."
  mkdir -p "$(dirname "$MKE_DONE")"
  date -u +%FT%TZ > "$MKE_DONE"
else
  log "MKE install"
  # MKE_FLAGS is a list of flags. The shell must split it.
  # shellcheck disable=SC2086
  docker run --rm --security-opt label=disable \
    -v /var/run/docker.sock:/var/run/docker.sock \
    "mirantis/ucp:$MKE_VERSION" install \
    --admin-username "$ADMIN_USER" --admin-password "$ADMIN_PASS" \
    --san="$MKE_URL" $MKE_FLAGS || fail_final 64 "mke install failed"
  mke_ready
  mkdir -p "$(dirname "$MKE_DONE")"
  date -u +%FT%TZ > "$MKE_DONE"
fi

# The install may continue with fewer nodes. Check the nodes that count: MIN_NODES healthy nodes and all managers.
healthy_now() { snapshot && partial_state; }
wait_for "the swarm to be healthy" "$HEALTH_TIMEOUT" healthy_now

if [ "$docker_since" = "$(systemctl show -p ActiveEnterTimestampMonotonic --value docker.service)" ]; then
  log "Docker did not restart during the install"
else
  log "Docker restarted during the install"
fi
mkdir -p "$(dirname "$SENTINEL")"
date -u +%FT%TZ > "$SENTINEL"
shred -u "$CONF" 2>/dev/null || rm -f "$CONF"
log "done"
