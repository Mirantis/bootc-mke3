#!/usr/bin/env bash
# mke3-join-handler: handler of mke3-join-api.service.
# socat runs this script for each TLS connection. socat has already checked that
# the client certificate has the signature of the install CA.
# The script serves one request: GET /v1/worker-token?addr=<IPv4>
# The script allows the request only when all these conditions are true:
#   1. The common name of the client certificate is in the allow file.
#   2. The source address of the connection is one of the addresses in the allow file.
#   3. The claimed address is the source address.
#   4. The certificate has fewer than "max" earlier requests.
# Allow file format, one line for each client: <common name> <ip[,ip...]> <role> <max>
# A certificate of one node has one address. A certificate that several nodes share has a list.
# The script never reads other client input. It never logs the token.
set -u

CRED="${CREDENTIALS_DIRECTORY:?}"
STATE="${STATE_DIRECTORY:?}"
LEDGER="$STATE/ledger"
umask 077

log() { echo "join-handler: $*" >&2; }

# respond <code> <text> [body]
respond() {
  local body=${3:-}
  printf 'HTTP/1.0 %s %s\r\nContent-Type: text/plain\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s' \
    "$1" "$2" "${#body}" "$body"
}

# Read the request line and drop the header lines. Each read has a time limit.
IFS= read -r -t 5 -n 512 line || exit 0
line=${line%$'\r'}
for _ in $(seq 1 64); do
  IFS= read -r -t 5 -n 512 header || exit 0
  header=${header%$'\r'}
  [ -z "$header" ] && break
done

cn="${SOCAT_OPENSSL_X509_COMMONNAME:-}"
src="${SOCAT_PEERADDR:-}"

re='^GET /v1/worker-token\?addr=([0-9]{1,3}(\.[0-9]{1,3}){3}) HTTP/1\.[01]$'
if [[ ! $line =~ $re ]]; then
  log "cn=$cn src=$src: 404 unknown request"
  respond 404 "Not Found" "not found"; exit 0
fi
addr="${BASH_REMATCH[1]}"

read -r _ allow_ip role max < <(awk -v cn="$cn" '$1 == cn { print; exit }' "$CRED/allow") || true
if [ -z "${role:-}" ]; then
  log "cn=$cn src=$src: 403 common name is not in the allow file"
  respond 403 "Forbidden" "forbidden"; exit 0
fi
allowed=0
IFS=, read -ra allow_ips <<< "$allow_ip"
for a in "${allow_ips[@]}"; do
  [ "$src" = "$a" ] && allowed=1
done
if [ "$allowed" -ne 1 ] || [ "$addr" != "$src" ]; then
  log "cn=$cn src=$src addr=$addr: 403 address does not match the allow file"
  respond 403 "Forbidden" "forbidden"; exit 0
fi

# Count and record the request. The lock stops two handlers from racing.
# The handler serves the token only when it can record the request. If it cannot
# write the state directory (for example, the disk is full), it answers 500.
if ! : 2>/dev/null >> "$STATE/lock"; then
  log "cn=$cn src=$src: 500 cannot write the state directory"
  respond 500 "Internal Server Error" "error"; exit 0
fi
exec 9>>"$STATE/lock"
flock 9
# The count compares the whole common name. A pattern would also match other names (a.b and axb).
used=$(awk -v cn="$cn" '$2 == cn { n++ } END { print n + 0 }' "$LEDGER" 2>/dev/null || true)
used=${used:-0}
if [ "$used" -ge "$max" ]; then
  log "cn=$cn src=$src: 403 limit of $max requests reached"
  respond 403 "Forbidden" "forbidden"; exit 0
fi
if ! printf '%s %s %s %s %s\n' "$(date +%s)" "$cn" "$src" "$addr" "$role" >> "$LEDGER" 2>/dev/null; then
  log "cn=$cn src=$src: 500 cannot write the ledger"
  respond 500 "Internal Server Error" "error"; exit 0
fi
flock -u 9

log "cn=$cn src=$src addr=$addr role=$role: 200 token served ($((used + 1))/$max)"
respond 200 OK "$(cat "$CRED/token")"
