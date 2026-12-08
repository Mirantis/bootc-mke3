#!/usr/bin/env bash
# Tier 1 test: bad input to endpoint/gen-userdata.sh. The generator must reject it with a clear error.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
GEN="$HERE/../gen-userdata.sh"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
pass=0; fail=0
run() { # name expect(reject|accept|warn) nodes-content [env...]
  local name=$1 expect=$2 content=$3; shift 3
  printf '%b' "$content" > "$T/n.conf"; rm -rf "$T/out"
  local out rc; out=$(env MKE_URL=1.1.1.1 ADMIN_PASS=x "$@" "$GEN" "$T/n.conf" "$T/out" 2>&1); rc=$?
  case "$expect" in
    reject) if [ $rc -ne 0 ]; then pass=$((pass+1)); printf 'PASS  %s (rejected: %s)\n' "$name" "$(echo "$out" | grep -E 'ERROR' | head -1 | cut -c1-90)"
            else fail=$((fail+1)); printf 'FAIL  %s -- accepted\n' "$name"; fi ;;
    accept) if [ $rc -eq 0 ]; then pass=$((pass+1)); printf 'PASS  %s\n' "$name"
            else fail=$((fail+1)); printf 'FAIL  %s -- rejected: %s\n' "$name" "$(echo "$out" | tail -1)"; fi ;;
    warn)   if [ $rc -eq 0 ] && grep -q WARNING <<< "$out"; then pass=$((pass+1)); printf 'PASS  %s (warning printed)\n' "$name"
            else fail=$((fail+1)); printf 'FAIL  %s -- rc=%s, no warning\n' "$name" "$rc"; fi ;;
  esac
}
B='boot 10.0.0.1 bootstrap\n'
run "G1  valid cluster"                         accept "${B}m1 10.0.0.2 manager\nm2 10.0.0.3 manager\nw1 10.0.0.4 worker\n"
run "G2  duplicate IP address"                  reject "${B}m1 10.0.0.2 manager\nw1 10.0.0.2 worker\n"
run "G3  IP address of the bootstrap node reused" reject "${B}w1 10.0.0.1 worker\n"
run "G4  duplicate node name"                   reject "${B}w1 10.0.0.2 worker\nw1 10.0.0.3 worker\n"
run "G5  two bootstrap nodes"                   reject "${B}b2 10.0.0.2 bootstrap\n"
run "G6  no bootstrap node"                     reject "m1 10.0.0.2 manager\n"
run "G7  unknown role"                          reject "${B}w1 10.0.0.2 leader\n"
run "G8  IP address out of range"               reject "${B}w1 10.0.0.256 worker\n"
run "G9  host name instead of an address"       reject "${B}w1 node1.example.com worker\n"
run "G10 node name with a path separator"       reject "${B}../evil 10.0.0.2 worker\n"
run "G11 node name with spaces cannot exist (extra field ignored)" accept "${B}w1 10.0.0.2 worker extra\n"
run "G12 node name with uppercase and dots"     accept "${B}Node-1.Example.Com 10.0.0.2 worker\n"
run "G13 node name with a shell metacharacter"  reject "${B}w\$1 10.0.0.2 worker\n"
run "G14 empty file"                            reject ""
run "G15 comments and blank lines only"         reject "# nothing\n\n"
run "G16 bootstrap and one manager (two managers)" warn "${B}m1 10.0.0.2 manager\nw1 10.0.0.3 worker\n"
run "G17 MIN_NODES below managers plus one"     reject "${B}m1 10.0.0.2 manager\nm2 10.0.0.3 manager\nw1 10.0.0.4 worker\n" MIN_NODES=2
run "G18 MIN_NODES above the node count"        reject "${B}w1 10.0.0.2 worker\n" MIN_NODES=9
run "G19 MIN_NODES not a number"                reject "${B}w1 10.0.0.2 worker\n" MIN_NODES=abc
run "G20 REMOTE_PORT not a number"              reject "${B}w1 10.0.0.2 worker\n" REMOTE_PORT=abc
run "G21 REMOTE_PORT out of range"              reject "${B}w1 10.0.0.2 worker\n" REMOTE_PORT=70000
run "G22 WORKER_CERT unknown value"             reject "${B}w1 10.0.0.2 worker\n" WORKER_CERT=none
run "G23 JOIN_WINDOW not a number"              reject "${B}w1 10.0.0.2 worker\n" JOIN_WINDOW=soon
run "G24 CERT_DAYS shorter than the join window" reject "${B}w1 10.0.0.2 worker\n" CERT_DAYS=0
run "G25 MKE_URL missing"                       reject "${B}w1 10.0.0.2 worker\n" MKE_URL=
run "G26 ADMIN_PASS with a newline"             reject "${B}w1 10.0.0.2 worker\n" "ADMIN_PASS=a
b"
printf '\n%d passed, %d failed\n' $pass $fail
[ $fail -eq 0 ]
