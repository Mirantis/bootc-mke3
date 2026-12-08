#!/usr/bin/env bash
# Tier 1 test: abuse of the join endpoint handler (join-handler.sh) in a Rocky 9 container.
# Usage: handler-abuse.sh [path to join-handler.sh]
# The test needs docker and the image mke3-poc-test:rocky9 (see Dockerfile).
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
HANDLER="${1:-$HERE/../files/join-handler.sh}"
IMG=mke3-poc-test:rocky9
T="$(mktemp -d)"; C=hab-$$
pass=0; fail=0
trap 'docker rm -f $C >/dev/null 2>&1; rm -rf "$T"' EXIT

ok()   { pass=$((pass+1)); printf 'PASS  %s\n' "$1"; }
bad()  { fail=$((fail+1)); printf 'FAIL  %s -- %s\n' "$1" "$2"; }
check() { # name expected actual
  if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "expected '$2', got '$3'"; fi; }

# ---- certificates ----
openssl ecparam -name prime256v1 -genkey -noout -out $T/ca-key.pem
openssl req -x509 -new -key $T/ca-key.pem -subj /CN=testca -days 5 -out $T/ca.pem 2>/dev/null
mk() { openssl ecparam -name prime256v1 -genkey -noout -out $T/$1-key.pem
  openssl req -new -key $T/$1-key.pem -subj "/CN=$2" -out $T/$1.csr
  printf '%s\n' "$3" > $T/$1.ext
  openssl x509 -req -in $T/$1.csr -CA $T/ca.pem -CAkey $T/ca-key.pem -CAcreateserial -days 5 -extfile $T/$1.ext -out $T/$1-cert.pem 2>/dev/null; }
mk server server "extendedKeyUsage=serverAuth
subjectAltName=IP:127.0.0.1"
mk a nodeA "extendedKeyUsage=clientAuth"
mk b nodeB "extendedKeyUsage=clientAuth"
mk dot a.b "extendedKeyUsage=clientAuth"      # a CN with a dot
mk axb axb "extendedKeyUsage=clientAuth"      # a CN that a pattern "a.b" would match
printf 'nodeA 127.0.0.1 worker 3\nnodeB 127.0.0.1 worker 100\na.b 127.0.0.1 worker 1\naxb 127.0.0.1 worker 1\n' > $T/allow
echo 'SWMTKN-1-test-token' > $T/token
cp "$HANDLER" $T/handler.sh; chmod 755 $T/handler.sh

docker rm -f $C >/dev/null 2>&1
docker run -d --name $C --privileged -v $T:/t $IMG sleep 3600 >/dev/null
start() { # restart socat with a fresh state directory
  docker exec $C sh -c 'for p in $(ls /proc | grep -E "^[0-9]+$"); do [ "$(cat /proc/$p/comm 2>/dev/null)" = socat ] && kill $p; done; sleep 1; rm -rf /s; mkdir -m 700 /s' >/dev/null 2>&1
  docker exec -d $C sh -c 'CREDENTIALS_DIRECTORY=/t STATE_DIRECTORY=/s socat -T10 OPENSSL-LISTEN:2378,bind=127.0.0.1,reuseaddr,fork,max-children=32,verify=1,cafile=/t/ca.pem,cert=/t/server-cert.pem,key=/t/server-key.pem EXEC:/t/handler.sh 2>/t/err'
  sleep 2; }
req() { # cert query
  docker exec $C curl -s -m 15 --cacert /t/ca.pem --cert /t/$1-cert.pem --key /t/$1-key.pem "https://127.0.0.1:2378$2" -o /dev/null -w '%{http_code}'; }
body() { docker exec $C curl -s -m 15 --cacert /t/ca.pem --cert /t/$1-cert.pem --key /t/$1-key.pem "https://127.0.0.1:2378$2"; }
procs() { docker exec $C sh -c 'n=0; for p in $(ls /proc | grep -E "^[0-9]+$"); do tr "\0" " " < /proc/$p/cmdline 2>/dev/null | grep -q "^bash /t/handler.sh" && n=$((n+1)); done; echo $n'; }

start
check "A0 valid request returns the token"            200 "$(req a '/v1/worker-token?addr=127.0.0.1')"

# A1 oversized request line
big=$(head -c 20000 /dev/zero | tr '\0' 'A')
check "A1 oversized request line gives no token"      404 "$(req a "/v1/worker-token?addr=127.0.0.1&x=$big")"

# A2 slow client: send a request line and then nothing. The handler must end by itself.
start
docker exec -d $C sh -c '( printf "GET /v1/worker-token?addr=127.0.0.1 HTTP/1.1\r\nHost: x\r\n"; sleep 60 ) | socat - OPENSSL:127.0.0.1:2378,cafile=/t/ca.pem,cert=/t/a-cert.pem,key=/t/a-key.pem >/dev/null 2>&1'
sleep 2; n1=$(procs); sleep 14; n2=$(procs)
check "A2 stalled client: handler gone after 14 s"    0 "$n2"
[ "$n1" -ge 1 ] || bad "A2 setup" "no handler was running during the stall ($n1)"

# A3 header flood (300 headers) must end and must not serve a request line that came after the cap
start
r=$(docker exec $C sh -c '( printf "GET /v1/worker-token?addr=127.0.0.1 HTTP/1.1\r\n"; for i in $(seq 1 300); do printf "H$i: v\r\n"; done; printf "\r\n" ) | socat - OPENSSL:127.0.0.1:2378,cafile=/t/ca.pem,cert=/t/a-cert.pem,key=/t/a-key.pem 2>/dev/null | head -1')
case "$r" in *"200 OK"*|*"404"*|*"403"*|"") ok "A3 header flood ends ($r)";; *) bad "A3 header flood" "$r";; esac

# A4 malformed addr values
start
for q in 'addr=1.2.3' 'addr=999.1.1.1' 'addr=127.0.0.1%0d%0aX:y' 'addr=127.0.0.1;id' 'addr=' 'addr=127.0.0.1&addr=1.1.1.1'; do
  c=$(req a "/v1/worker-token?$q"); case "$c" in 403|404) ok "A4 query '$q' -> $c";; *) bad "A4 query '$q'" "got $c";; esac; done

# A5 100 parallel requests, limit 3 for nodeA: exactly 3 tokens
start
docker exec $C sh -c 'for i in $(seq 1 100); do (curl -s -m 30 --cacert /t/ca.pem --cert /t/a-cert.pem --key /t/a-key.pem "https://127.0.0.1:2378/v1/worker-token?addr=127.0.0.1" -o /dev/null -w "%{http_code}\n" > /s/par.$i) & done; wait; cat /s/par.* | sort | uniq -c | tr "\n" " "' > $T/par.txt
c200=$(grep -o '[0-9]* 200' $T/par.txt | awk '{print $1}'); c200=${c200:-0}
check "A5 100 parallel requests, limit 3: tokens served" 3 "$c200"
echo "      ($(cat $T/par.txt))"
lines=$(docker exec $C sh -c 'grep -c " nodeA " /s/ledger')
check "A5 ledger lines for nodeA"                     3 "$lines"

# A6 full disk: the ledger cannot be written. The handler must not serve a token.
start
docker exec $C sh -c 'umount /s 2>/dev/null; mount -t tmpfs -o size=4k tmpfs /s && chmod 700 /s && dd if=/dev/zero of=/s/fill bs=1k count=4 2>/dev/null; true'
check "A6 ledger full: no token without a ledger entry" 500 "$(req b '/v1/worker-token?addr=127.0.0.1')"
docker exec $C sh -c 'umount /s 2>/dev/null; true'

# A7 corrupt ledger: lines with too few fields, binary junk
start
docker exec $C sh -c 'printf "garbage\n\n 1 2\n\0\0\n" > /s/ledger'
check "A7 corrupt ledger still serves nodeB"          200 "$(req b '/v1/worker-token?addr=127.0.0.1')"

# A8 a CN with a dot must not count the requests of other certificates (a.b vs axb, limit 1 each)
start
c1=$(req axb '/v1/worker-token?addr=127.0.0.1'); c2=$(req dot '/v1/worker-token?addr=127.0.0.1')
check "A8 cert 'axb' first request"                   200 "$c1"
check "A8 cert 'a.b' is not blocked by the request of cert 'axb'" 200 "$c2"

# A9 the handler never prints the token in its log
start; req a '/v1/worker-token?addr=127.0.0.1' >/dev/null
check "A9 token is not in the handler log"            0 "$(docker exec $C sh -c 'grep -c SWMTKN /t/err')"

# A10 no client certificate: handshake fails, no handler process
start
rc=$(docker exec $C curl -s -m 8 --cacert /t/ca.pem https://127.0.0.1:2378/v1/worker-token?addr=127.0.0.1 -o /dev/null; echo $?)
check "A10 no client certificate: handshake fails (curl exit 56)" 56 "$rc"

printf '\n%d passed, %d failed\n' $pass $fail
[ $fail -eq 0 ]
