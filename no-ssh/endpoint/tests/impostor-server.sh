#!/usr/bin/env bash
# Tier 1 test: a false endpoint. The join client (endpoint-join.sh) must not trust a server that is
# not the real endpoint, and it must not join a swarm that such a server names.
# Real TLS and the real curl run in a Rocky 9 container. A stub of docker records the calls.
# Usage: impostor-server.sh [path to endpoint-join.sh]
# The test needs docker and the image mke3-poc-test:rocky9 (see Dockerfile).
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
SCRIPT="${1:-$HERE/../files/endpoint-join.sh}"
IMG=mke3-poc-test:rocky9
T="$(mktemp -d)"; C=imp-$$
pass=0; fail=0
trap 'docker rm -f $C >/dev/null 2>&1; rm -rf "$T"' EXIT

ok()  { pass=$((pass+1)); printf 'PASS  %s\n' "$1"; }
bad() { fail=$((fail+1)); printf 'FAIL  %s -- %s\n' "$1" "$2"; }

# ---- certificates: the real CA, an unrelated CA, and four server certificates ----
newca() { openssl ecparam -name prime256v1 -genkey -noout -out "$T/$1-key.pem"
  openssl req -x509 -new -key "$T/$1-key.pem" -subj "/CN=$1" -days 5 -out "$T/$1.pem" 2>/dev/null; }
# mk <name> <CA name> <CN> <extensions>
mk() { openssl ecparam -name prime256v1 -genkey -noout -out "$T/$1-key.pem"
  openssl req -new -key "$T/$1-key.pem" -subj "/CN=$3" -out "$T/$1.csr"
  printf '%s\n' "$4" > "$T/$1.ext"
  openssl x509 -req -in "$T/$1.csr" -CA "$T/$2.pem" -CAkey "$T/$2-key.pem" -CAcreateserial -days 5 -extfile "$T/$1.ext" -out "$T/$1-cert.pem" 2>/dev/null; }
newca ca; newca evilca
mk node  ca     nodeA  "extendedKeyUsage=clientAuth"
mk good  ca     server "extendedKeyUsage=serverAuth
subjectAltName=IP:127.0.0.1"
mk evil  evilca server "extendedKeyUsage=serverAuth
subjectAltName=IP:127.0.0.1"
mk wrk   ca     nodeB  "extendedKeyUsage=clientAuth
subjectAltName=IP:127.0.0.1"
mk other ca     server "extendedKeyUsage=serverAuth
subjectAltName=IP:10.9.9.9"

# The fake endpoint answers every request with a token. It leaves a mark only when it reads a request line.
cat > "$T/fake.sh" <<'EOF'
#!/bin/bash
IFS= read -r -t 3 first || exit 0
touch /t/handler-called
while IFS= read -r l; do [ "$l" = $'\r' ] || [ -z "$l" ] && break; done
printf 'HTTP/1.0 200 OK\r\nContent-Type: text/plain\r\n\r\nSWMTKN-1-fake\n'
EOF
# A stub of docker: the node is in no swarm until "swarm join" runs.
cat > "$T/docker" <<'EOF'
#!/bin/bash
echo "docker $*" >> /t/docker-calls
case "$*" in
  "swarm join"*) touch /t/joined ;;
  "swarm leave"*) rm -f /t/joined ;;
  "info --format {{.Swarm.LocalNodeState}}") if [ -f /t/joined ]; then echo active; else echo inactive; fi ;;
esac
exit 0
EOF
cp "$SCRIPT" "$T/ej.sh"; chmod 755 "$T/fake.sh" "$T/docker" "$T/ej.sh"
mkdir -p "$T/stub"; mv "$T/docker" "$T/stub/docker"
printf 'BOOTSTRAP_IP=127.0.0.1\nREMOTE_PORT=2378\nNODE_IP=127.0.0.1\nTLS_DIR=/t/tls\n' > "$T/join.env.src"

docker rm -f $C >/dev/null 2>&1
docker run -d --name $C --privileged -v "$T:/t" $IMG sleep 3600 >/dev/null

# serve <server cert name>: start a false or real endpoint with this certificate
serve() {
  docker exec $C sh -c 'for p in $(ls /proc | grep -E "^[0-9]+$"); do [ "$(cat /proc/$p/comm 2>/dev/null)" = socat ] && kill $p; done; sleep 1' >/dev/null 2>&1
  docker exec -d $C sh -c "socat -T10 OPENSSL-LISTEN:2378,bind=127.0.0.1,reuseaddr,fork,verify=0,cert=/t/$1-cert.pem,key=/t/$1-key.pem EXEC:/t/fake.sh 2>/t/err"
  sleep 2
}
# run_client: one run of the real join client. It prints the exit code.
run_client() {
  docker exec $C sh -c 'rm -rf /t/tls /t/tc /t/sent /t/joined /t/docker-calls /t/handler-called /t/log; mkdir -p /t/tls
    cp /t/join.env.src /t/join.env; cp /t/ca.pem /t/tls/ca.pem; cp /t/node-cert.pem /t/tls/client-cert.pem; cp /t/node-key.pem /t/tls/client-key.pem
    PATH=/t/stub:$PATH JOIN_ENV=/t/join.env SENTINEL=/t/sent TOKEN_CACHE=/t/tc JITTER_MAX=0 JOIN_INTERVAL=1 JOIN_RETRIES=2 timeout 60 bash /t/ej.sh > /t/log 2>&1; echo $?'
}
joins() { grep -c '^docker swarm join' "$T/docker-calls" 2>/dev/null || true; }

# case <name> <description> <server cert> <expected rc> <expected joins> [text of the log]
case_() {
  local name=$1 desc=$2 cert=$3 erc=$4 ejoin=$5 elog=${6:-} rc j err=""
  case " ${ONLY:-} " in *" $name "*|"  ") ;; *) return 0 ;; esac
  serve "$cert"
  rc=$(run_client | tail -n 1); j=$(joins); : "${j:=0}"
  [ "$rc" = "$erc" ] || err="$err rc=$rc(expected $erc)"
  [ "$j" = "$ejoin" ] || err="$err swarm-join-calls=$j(expected $ejoin)"
  if [ "$ejoin" = 0 ]; then
    [ -f "$T/handler-called" ] && err="$err the-false-endpoint-got-a-request"
    [ -f "$T/tc" ] && err="$err token-cache-written"
  fi
  [ -z "$elog" ] || grep -q -- "$elog" "$T/log" || err="$err log-lacks('$elog')"
  grep -q 'SWMTKN' "$T/log" && err="$err token-in-the-log"
  if [ -z "$err" ]; then ok "$name $desc"; else bad "$name $desc" "$err"; sed 's/^/        | /' "$T/log" | tail -n 6; fi
}

case_ I0 "control: the real CA, serverAuth, right address: the client joins"                    good  0 1
case_ I1 "a server with a certificate of another CA: no request, no join"                       evil  1 0 "curl exit code 60"
case_ I2 "a worker certificate (clientAuth only, real CA) as server certificate: no join"       wrk   1 0 "curl exit code 60"
case_ I3 "a server certificate of the real CA for another address: no join"                     other 1 0 "curl exit code 60"

echo
echo "$pass passed, $fail failed"
[ "$fail" = 0 ]
