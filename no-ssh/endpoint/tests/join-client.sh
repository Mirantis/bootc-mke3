#!/usr/bin/env bash
# Tier 1 test: faults of the join client (endpoint-join.sh) with a real swarm in Docker-in-Docker.
# A stub of curl replaces the endpoint. Usage: join-client.sh [scenario names...]
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
SCRIPT="${JOINCLIENT:-$HERE/../files/endpoint-join.sh}"
NET=mke3-jt-net; IMG=mke3-poc-dind
pass=0; fail=0
cleanup() { for c in jb jn jo; do docker rm -f "mke3-jt-$c" >/dev/null 2>&1; done; docker network rm $NET >/dev/null 2>&1; }
trap cleanup EXIT; cleanup
docker network create --subnet 172.31.0.0/24 $NET >/dev/null
ipof() { case $1 in jb) echo 10;; jn) echo 11;; jo) echo 12;; esac; }
for c in jb jn jo; do docker run -d --name "mke3-jt-$c" --privileged --network $NET --ip "172.31.0.$(ipof "$c")" -e DOCKER_TLS_CERTDIR= $IMG >/dev/null; done
D() { docker exec "mke3-jt-$1" "${@:2}"; }
for c in jb jn jo; do for _ in $(seq 1 60); do D $c docker info >/dev/null 2>&1 && break; sleep 1; done; done
D jb docker swarm init --advertise-addr 172.31.0.10 >/dev/null
D jo docker swarm init --advertise-addr 172.31.0.12 >/dev/null
GOOD=$(D jb docker swarm join-token -q worker)
D jn sh -c 'mkdir -p /t/stub'
docker cp "$HERE/stubs/join-curl" mke3-jt-jn:/t/stub/curl; docker cp "$HERE/stubs/join-run.sh" mke3-jt-jn:/t/stub/join-run.sh
docker cp "$SCRIPT" mke3-jt-jn:/t/ej.sh; D jn chmod +x /t/stub/curl /t/stub/join-run.sh

# scenario <name> <description> <plan lines (\n separated)> <token> <pre: none|other|boot> <seconds per run> <runs> <expected rc> <expect joined yes|no> <expected curl calls> [log text that must appear]
scenario() {
  local name=$1 desc=$2 plan=$3 token=$4 pre=$5 limit=$6 runs=$7 erc=$8 ejoin=$9 ecalls=${10} elog=${11:-}
  case " ${ONLY:-} " in *" $name "*|"  ") ;; *) return 0 ;; esac
  D jn sh -c 'docker swarm leave --force >/dev/null 2>&1; rm -rf /t/state /t/run /t/log /t/curl-calls /t/final.rc /t/tls; mkdir -p /t/state /t/run /t/tls
    touch /t/tls/ca.pem /t/tls/client-cert.pem /t/tls/client-key.pem
    printf "BOOTSTRAP_IP=172.31.0.10\nREMOTE_PORT=2378\nNODE_IP=172.31.0.11\nTLS_DIR=/t/tls\n" > /t/join.env'
  D jb sh -c 'for id in $(docker node ls -q -f role=worker); do docker node rm --force $id >/dev/null 2>&1; done'
  D jn sh -c "printf '$plan\n' > /t/curl-plan; printf '%s\n' '$token' > /t/token; echo ${JR:-3} > /t/join-retries"
  case $pre in
    other) D jn docker swarm join --token "$(D jo docker swarm join-token -q worker)" --advertise-addr 172.31.0.11 172.31.0.12:2377 >/dev/null 2>&1 ;;
    boot)  D jn docker swarm join --token "$GOOD" --advertise-addr 172.31.0.11 172.31.0.10:2377 >/dev/null 2>&1 ;;
  esac
  local rc joined calls err="" log shredded
  # BLOCK=<seconds>: drop the packets to the swarm port of the bootstrap node for that time (N1 on AWS)
  if [ -n "${BLOCK:-}" ]; then
    D jb iptables -I INPUT -p tcp --dport 2377 -j DROP
    ( sleep "$BLOCK"; D jb iptables -D INPUT -p tcp --dport 2377 -j DROP ) &
  fi
  D jn timeout 240 bash /t/stub/join-run.sh "$limit" "$runs" >/dev/null 2>&1
  [ -z "${BLOCK:-}" ] || { wait; D jb iptables -D INPUT -p tcp --dport 2377 -j DROP 2>/dev/null; }
  rc=$(D jn cat /t/final.rc 2>/dev/null || echo none)
  calls=$(D jn cat /t/curl-calls 2>/dev/null || echo 0)
  [ "$(D jb docker node ls --format '{{.Hostname}}' | wc -l | tr -d ' ')" -ge 2 ] && joined=yes || joined=no
  log=$(D jn cat /t/log 2>/dev/null)
  [ "$rc" = "$erc" ] || err="$err rc=$rc(expected $erc)"
  if [ "$pre" = other ]; then
    # the node must stay in the other swarm
    [ "$(D jo docker node ls --format '{{.Hostname}}' | wc -l | tr -d ' ')" -ge 2 ] || err="$err left-the-other-swarm"
  else
    [ "$joined" = "$ejoin" ] || err="$err joined-bootstrap-swarm=$joined(expected $ejoin)"
  fi
  [ "$calls" = "$ecalls" ] || err="$err curl-calls=$calls(expected $ecalls)"
  if [ -n "$elog" ] && ! grep -qF -- "$elog" <<< "$log"; then err="$err log-lacks('$elog')"; fi
  if [ "$erc" = 0 ]; then
    shredded=$(D jn sh -c 'ls /t/tls/client-key.pem /t/run/join-token 2>/dev/null | wc -l')
    [ "$shredded" = 0 ] || err="$err key-or-token-file-left($shredded)"
    D jn test -f /t/state/joined || err="$err no-sentinel"
  fi
  if grep -q "SWMTKN" <<< "$log"; then err="$err token-in-log"; fi
  if [ -z "$err" ]; then pass=$((pass+1)); printf 'PASS  %-4s %s\n' "$name" "$desc"; else fail=$((fail+1)); printf 'FAIL  %-4s %s --%s\n' "$name" "$desc" "$err"; echo "$log" | tail -n 8 | sed 's/^/        | /'; fi
}

scenario J1 "happy path: one request, the node joins"                           "200"                                         "$GOOD" none  0 3 0  yes 1
scenario J2 "the endpoint answers 403: exit 66, no restart, no join"            "403"                                         "$GOOD" none  0 3 66 no  1 "denied the request"
scenario J3 "three failed handshakes (certificate not yet valid), then 200"     "000 60 SSL certificate problem: certificate is not yet valid\n000 60 SSL certificate problem: certificate is not yet valid\n000 60 SSL certificate problem: certificate is not yet valid\n200" "$GOOD" none 0 3 0 yes 4 "certificate is not yet valid"
scenario J4 "the node is in another swarm (D2): exit 69, it stays there"        "200"                                         "$GOOD" other 0 3 69 no  0 "does not have the bootstrap node"
scenario J5 "the node is already in the swarm of the bootstrap node"            "200"                                         "$GOOD" boot  0 3 0  yes 0 "already in the swarm of the bootstrap node"
JR=100 scenario J6 "the script is killed twice after it got a token (D4): one request" "200"                                         "SWMTKN-1-invalid-invalid" none 6 2 124 no 1 "use the join token of an earlier run"
JR=2 scenario J8 "the retries are used up: the cache is removed and the next run asks again" "200" "SWMTKN-1-invalid-invalid" none 0 2 1 no 2 "failed to join the swarm"
BLOCK=50 JR=8 scenario J9 "port 2377 is blocked for 50 s: a failed join does not break the next attempts (N1)" "200" "$GOOD" none 0 4 0 yes 1 "swarm join failed"
scenario J7 "the endpoint answers 500, then 200"                                "500\n500\n200"                               "$GOOD" none  0 3 0  yes 3 "http code 500"

printf '\n%d passed, %d failed\n' $pass $fail
[ $fail -eq 0 ]
