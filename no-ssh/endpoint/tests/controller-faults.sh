#!/usr/bin/env bash
# Tier 1 test: faults in the install controller (endpoint-install.sh) on a real swarm in Docker-in-Docker.
# Usage: controller-faults.sh [scenario names...]    (default: all)
# A stub of systemctl, a stub of docker (crash points and a fake MKE install) and a stub of curl
# replace what the controller needs from the image. The swarm, the nodes and the promotions are real.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
SCRIPT="${CONTROLLER:-$HERE/../files/endpoint-install.sh}"
NET=mke3-ft-net; IMG=mke3-poc-dind
BIP=172.30.0.10
pass=0; fail=0
TD="$(mktemp -d)"

cleanup() { for c in cb cm1 cw1 cw2 cx; do docker rm -f "mke3-ft-$c" >/dev/null 2>&1; done; docker network rm $NET >/dev/null 2>&1; rm -rf "$TD"; }
trap cleanup EXIT
cleanup >/dev/null 2>&1; TD="$(mktemp -d)"

docker network create --subnet 172.30.0.0/24 $NET >/dev/null
node_ip() { case $1 in cb) echo 10;; cm1) echo 11;; cw1) echo 12;; cw2) echo 13;; cx) echo 14;; esac; }
for c in cb cm1 cw1 cw2 cx; do
  docker run -d --name "mke3-ft-$c" --privileged --network $NET --ip "172.30.0.$(node_ip "$c")" -e DOCKER_TLS_CERTDIR= $IMG >/dev/null
done
for c in cb cm1 cw1 cw2 cx; do
  for _ in $(seq 1 60); do docker exec "mke3-ft-$c" docker info >/dev/null 2>&1 && break; sleep 1; done
done
D() { docker exec "mke3-ft-$1" "${@:2}"; }
D cb sh -c 'mkdir -p /t/stub; docker pull -q busybox >/dev/null 2>&1; true'
for f in crash.sh systemctl docker curl run.sh firewall-cmd; do docker cp "$HERE/stubs/$f" mke3-ft-cb:/t/stub/$f; done
docker cp "$SCRIPT" mke3-ft-cb:/t/ei.sh
D cb sh -c 'chmod +x /t/stub/*; echo 3.9.9 > /t/mke.version'

# reset: leave every swarm, remove the state
reset() {
  for c in cm1 cw1 cw2 cx; do
    docker start "mke3-ft-$c" >/dev/null 2>&1
    for _ in $(seq 1 60); do D $c docker info >/dev/null 2>&1 && break; sleep 1; done
    D $c docker swarm leave --force >/dev/null 2>&1
  done
  D cb sh -c 'docker service rm ucp-worker-agent-x >/dev/null 2>&1; docker swarm leave --force >/dev/null 2>&1; docker rm -f ucp-controller >/dev/null 2>&1; [ -f /t/api.pid ] && kill $(cat /t/api.pid) 2>/dev/null
              for p in $(ls /proc | grep -E "^[0-9]+$"); do [ "$(cat /proc/$p/comm 2>/dev/null)" = socat ] && kill $p 2>/dev/null; done
              rm -rf /t/state /t/run /t/ledger /t/join /t/log /t/crashed /t/ucp-complete /t/final.rc /t/api.pid /t/install.env /t/fw-calls /t/fw-open; touch /t/fw-running
              mkdir -p /t/state /t/run /t/join; touch /t/join/ca.pem /t/join/server-cert.pem /t/join/server-key.pem; true'
}

# joiner <list>: wait for the swarm of the bootstrap node, then join the nodes like the join clients do.
# <list> is a space separated list of name:role:action. action: join | die (join, then stop the container) | dieslow (die, then wait until swarm marks the node Down) | skip | silent (join, no ledger entry)
joiner() {
  local item c role act ip T
  until [ "$(D cb docker info --format '{{.Swarm.LocalNodeState}}' 2>/dev/null)" = active ]; do sleep 1; done
  T=$(D cb docker swarm join-token -q worker); echo "$T" > "$TD/t0"
  for item in $1; do
    c=${item%%:*}; role=${item#*:}; act=${role#*:}; role=${role%%:*}; ip=172.30.0.$(node_ip "$c")
    [ "$act" = skip ] && continue
    D $c docker swarm join --token "$T" --advertise-addr $ip $BIP:2377 >/dev/null 2>&1
    [ "$act" = silent ] || D cb sh -c "echo \"\$(date +%s) poc-$c $ip $ip $role\" >> /t/ledger"
    if [ "$act" = die ] || [ "$act" = dieslow ]; then sleep 3; docker stop "mke3-ft-$c" >/dev/null 2>&1; fi
    if [ "$act" = dieslow ]; then
      for _ in $(seq 1 60); do [ "$(D cb docker node ls --format '{{.Status}}' 2>/dev/null | grep -c Down)" -ge 1 ] && break; sleep 1; done
    fi
  done
}

# scenario <name> <description> <crash point|-> <joiner list> <env for the controller> <expected rc> <expect installed yes|no|any> <expect token rotated yes|no> [rerun] [expected number of swarm nodes]
scenario() {
  local name=$1 desc=$2 crash=$3 joins=$4 envs=$5 erc=$6 einst=$7 erot=$8 rerun=${9:-} enodes=${10:-}
  case " ${ONLY:-} " in *" $name "*|"  ") ;; *) return 0 ;; esac
  reset
  local mgrs=1 allow="" item c role
  for item in $joins; do
    c=${item%%:*}; role=${item#*:}; role=${role%%:*}
    [ "$role" = manager ] && mgrs=$((mgrs+1))
    allow="$allow
poc-$c 172.30.0.$(node_ip "$c") $role 5"
  done
  # An entry for a node that never joins is in the allow file too (the nodes of the plan).
  case "$name" in F12*|F8*|F14*) allow="$allow
poc-cw2 172.30.0.13 worker 5" ;; esac
  allow=$(printf '%s\n' "$allow" | sort -u | sed '/^$/d')
  case "$name" in F15*) D cb rm -f /t/fw-running ;; esac
  D cb sh -c "printf '%s\n' '$allow' > /t/join/allow
    printf 'BOOTSTRAP_IP=$BIP\nREMOTE_PORT=2378\nMKE_URL=x\nADMIN_USER=a\nADMIN_PASS=b\nEXPECTED_NODES=4\nMIN_NODES=4\nJOIN_GRACE=15\nJOIN_TIMEOUT=45\n$envs' > /t/install.env"
  joiner "$joins" &
  local jpid=$!
  docker exec -e CRASH="$crash" mke3-ft-cb timeout 300 bash /t/stub/run.sh
  wait $jpid 2>/dev/null
  local rerun_note=""
  if [ -n "$rerun" ]; then
    D cb sh -c 'rm -f /t/final.rc; echo "--- second run (a reboot of the node)" >> /t/log'
    docker exec mke3-ft-cb timeout 120 bash /t/stub/run.sh
    rerun_note=$(D cb tail -n 3 /t/log | tr '\n' ' ')
  fi
  local rc inst rot t0 t1 err="" listener leftover prom ucpc nn fwo fwa fwc
  rc=$(D cb cat /t/final.rc 2>/dev/null || echo none)
  D cb test -f /t/ucp-complete && inst=yes || inst=no
  t0=$(cat "$TD/t0" 2>/dev/null); t1=$(D cb docker swarm join-token -q worker 2>/dev/null)
  if [ -n "$t0" ] && [ -n "$t1" ] && [ "$t0" != "$t1" ]; then rot=yes; else rot=no; fi
  listener=$(D cb sh -c 'n=0; for p in $(ls /proc | grep -E "^[0-9]+$"); do [ "$(cat /proc/$p/comm 2>/dev/null)" = socat ] && n=$((n+1)); done; echo $n')
  leftover=$(D cb sh -c 'ls /t/join/server-key.pem /t/join/server-cert.pem /t/join/ca.pem /t/run/token 2>/dev/null | wc -l')
  prom=$(D cb sh -c 'grep -c "^PROMOTED" /t/log' 2>/dev/null)
  ucpc=$(D cb docker ps -a -q -f name=^ucp-controller\$ 2>/dev/null | wc -l | tr -d ' ')
  [ "$rc" = "$erc" ] || err="$err rc=$rc(expected $erc)"
  if [ "$einst" != any ] && [ "$inst" != "$einst" ]; then err="$err installed=$inst(expected $einst)"; fi
  [ "$erot" = any ] || [ "$rot" = "$erot" ] || err="$err token-rotated=$rot(expected $erot)"
  [ "$listener" = 0 ] || err="$err endpoint-still-running($listener)"
  [ "$leftover" = 0 ] || err="$err key-files-left($leftover)"
  [ "${prom:-0}" -le 1 ] || err="$err promoted-$prom-times"
  if [ -n "$rerun" ]; then case "$rerun_note" in *"earlier run"*) ;; *) err="$err second-run-did-not-stop($rerun_note)" ;; esac; fi
  [ "$ucpc" -le 1 ] || err="$err ucp-containers=$ucpc"
  # The port of the endpoint in firewalld: open while the endpoint runs, closed at the end.
  fwo=$(D cb sh -c 'grep -c . /t/fw-open 2>/dev/null; true' | tr -d ' ')
  fwa=$(D cb sh -c 'grep -c -e "--add-service" /t/fw-calls 2>/dev/null; true' | tr -d ' ')
  fwc=$(D cb sh -c 'grep -c -e "--remove-service" /t/fw-calls 2>/dev/null; true' | tr -d ' ')
  if [ "$name" = F15 ]; then
    [ "${fwa:-0}" = 0 ] && [ "${fwc:-0}" = 0 ] || err="$err firewalld-changed-while-not-running(add=$fwa,remove=$fwc)"
  else
    [ "${fwo:-0}" = 0 ] || err="$err endpoint-port-still-open-in-firewalld($fwo)"
    [ "${fwa:-0}" -ge 1 ] || err="$err endpoint-port-never-opened-in-firewalld"
    [ "${fwc:-0}" -ge 1 ] || err="$err endpoint-port-never-closed-in-firewalld"
  fi
  if [ -n "$enodes" ]; then nn=$(D cb docker node ls -q | wc -l | tr -d ' '); [ "$nn" = "$enodes" ] || err="$err swarm-nodes=$nn(expected $enodes)"; fi
  # After a rotation, the token of before the rotation must be refused. The spare node tries it.
  # F0 also joins with the new token: this proves that the spare node can join at all.
  if [ "$rot" = yes ] && [ "$(D cx docker info --format '{{.Swarm.LocalNodeState}}' 2>/dev/null)" = inactive ]; then
    otr=$(D cx docker swarm join --token "$t0" --advertise-addr "172.30.0.$(node_ip cx)" "$BIP:2377" 2>&1); orc=$?
    if [ "$orc" = 0 ]; then
      err="$err old-token-still-valid"
    else
      case "$otr" in *"valid join token"*) ;; *) err="$err old-token-refused-for-another-reason($(printf '%s' "$otr" | tail -n 1 | cut -c1-80))" ;; esac
    fi
    D cx docker swarm leave --force >/dev/null 2>&1
    if [ "$name" = F0 ] && ! D cx docker swarm join --token "$t1" --advertise-addr "172.30.0.$(node_ip cx)" "$BIP:2377" >/dev/null 2>&1; then
      err="$err the-new-token-does-not-work"
    fi
  fi
  # The controller must not report success when the MKE install did not finish.
  if [ "$rc" = 0 ] && [ "$inst" = no ] && [ "$einst" != no ]; then err="$err reported-done-without-MKE"; fi
  if [ -z "$err" ]; then pass=$((pass+1)); printf 'PASS  %-4s %s\n' "$name" "$desc"; else fail=$((fail+1)); printf 'FAIL  %-4s %s --%s\n' "$name" "$desc" "$err"; D cb tail -n 12 /t/log | sed 's/^/        | /'; fi
}

scenario F0  "baseline: all nodes join, install completes"                       -            "cm1:manager:join cw1:worker:join cw2:worker:join" ""    0  yes yes
scenario F1  "controller killed right after swarm init"                          init-post    "cm1:manager:join cw1:worker:join cw2:worker:join" ""    0  yes yes
scenario F2  "controller killed before the first promotion"                      promote-pre  "cm1:manager:join cw1:worker:join cw2:worker:join" ""    0  yes yes
scenario F3  "controller killed right after a promotion"                         promote-post "cm1:manager:join cw1:worker:join cw2:worker:join" ""    0  yes yes
scenario F4  "controller killed before it stops the endpoint"                    stop-pre     "cm1:manager:join cw1:worker:join cw2:worker:join" ""    0  yes yes
scenario F5  "controller killed after it shredded the keys, before the rotation" rotate-pre   "cm1:manager:join cw1:worker:join cw2:worker:join" ""    0  yes yes
scenario F6  "controller killed after the rotation, before the marker"           rotate-post  "cm1:manager:join cw1:worker:join cw2:worker:join" ""    0  yes yes
scenario F7  "controller killed in the middle of the MKE install (D3)"           ucp-mid      "cm1:manager:join cw1:worker:join cw2:worker:join" ""    68 no  yes rerun
scenario F7b "killed after MKE answers, before the worker agent service exists (B2)" ucp-mid-ping "cm1:manager:join cw1:worker:join cw2:worker:join" "" 68 any yes rerun
scenario F7c "killed after the whole MKE install, before the marker is written"   ucp-late     "cm1:manager:join cw1:worker:join cw2:worker:join" "" 0  yes yes
scenario F8  "a worker stopped after it joined (Down), MIN_NODES=3 (D1)"         -            "cw2:worker:dieslow cm1:manager:join cw1:worker:join" "MIN_NODES=3\n" 0 yes yes "" 3
scenario F9  "the manager candidate dies after its promotion (quorum lost)"     -            "cm1:manager:die cw1:worker:join cw2:worker:join"  ""    67 no  any rerun
scenario F11 "a node that the endpoint never served joins (unknown node)"        -            "cm1:manager:join cw1:worker:join cw2:worker:silent" "" 65 no  yes
scenario F12 "too few nodes join (a worker never starts)"                        -            "cm1:manager:join cw1:worker:join cw2:worker:skip" ""   67 no  yes rerun
scenario F13 "more nodes join than expected"                                     -            "cm1:manager:join cw1:worker:join cw2:worker:join cx:worker:join" "" 65 no yes
scenario F14 "a worker never starts, MIN_NODES=3: the install continues"         -            "cm1:manager:join cw1:worker:join cw2:worker:skip" "MIN_NODES=3\n" 0 yes yes "" 3
scenario F15 "firewalld does not run: the controller does not touch the rules"     -            "cm1:manager:join cw1:worker:join cw2:worker:join" ""    0  yes yes

printf '\n%d passed, %d failed\n' $pass $fail
[ $fail -eq 0 ]
