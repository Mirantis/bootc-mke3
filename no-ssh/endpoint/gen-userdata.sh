#!/usr/bin/env bash
# POC (endpoint design): generate the certificates and one cloud-config file for each node.
# Usage: MKE_URL=<url> gen-userdata.sh <nodes.conf> <output-dir>
# nodes.conf: one line for each node: <name> <ip> <bootstrap|manager|worker>
#   Each node needs its IPv4 address. The endpoint accepts a request only from that address.
# Settings (environment):
#   WORKER_CERT=per-node (default) | shared
#     per-node: each node has its own client certificate.
#     shared:   all workers share one certificate (identical user-data). Managers keep their own.
#   MAX_FETCH     requests that the endpoint accepts for each certificate (default 5)
#   JOIN_WINDOW   seconds until the endpoint stops by itself (default 3600)
#   MIN_NODES     nodes (with the bootstrap node) that must join (default: all nodes).
#                 A lower value lets the install continue without the missing workers.
#                 The value must be at least the number of managers plus one.
#   JOIN_GRACE    seconds without a new node before the install continues with MIN_NODES (default 300)
#   EXTRA_ALLOW   more allow-file lines with the role "test", for tests only
#   INSTALL_ENV_EXTRA, JOIN_ENV_EXTRA  more lines for install.env (bootstrap node) and join.env (other nodes).
#                 Use them to set the tuning variables of the scripts, for example PING_TIMEOUT or JOIN_RETRIES.
#   FIREWALLD     on (default) | off
#                 on:  firewalld stays enabled. bootcmd opens the MKE ports of the node role, like the Ansible path.
#                      The controller opens the port of the join endpoint on the bootstrap node and closes it at the end.
#                 off: bootcmd does not open ports, and runcmd stops and disables firewalld.
#   DISABLE_SSHD  1 (default) | 0
#                 1: runcmd masks sshd.service and sshd.socket. The node then has no SSH, even after a reboot.
#                 0: sshd stays as the image has it. Use 0 when you need SSH for troubleshooting.
#   IMAGE_UNITS   1: the image ships the scripts and units (bootc-mirantis, PRODENG-3891).
#                 The user-data then holds only certificates, keys and env files.
#                 0 (default): the user-data also holds the scripts and the units.
#                 Use 0 with an image that does not have the units.
# WARNING: the files contain private keys and the MKE admin password.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=../common/lib-gen.sh
. "$HERE/../common/lib-gen.sh"
gen_init "usage: MKE_URL=<url> $0 <nodes.conf> <output-dir>" "${1:-}" "${2:-}"
WORKER_CERT="${WORKER_CERT:-per-node}"
MAX_FETCH="${MAX_FETCH:-5}"
JOIN_WINDOW="${JOIN_WINDOW:-3600}"
EXTRA_ALLOW="${EXTRA_ALLOW:-}"
INSTALL_ENV_EXTRA="${INSTALL_ENV_EXTRA:-}"
JOIN_ENV_EXTRA="${JOIN_ENV_EXTRA:-}"
IMAGE_UNITS="${IMAGE_UNITS:-0}"
FIREWALLD="${FIREWALLD:-on}"
DISABLE_SSHD="${DISABLE_SSHD:-1}"
case "$FIREWALLD" in on|off) ;; *) echo "ERROR: FIREWALLD must be on or off" >&2; exit 1 ;; esac
case "$DISABLE_SSHD" in 0|1) ;; *) echo "ERROR: DISABLE_SSHD must be 0 or 1" >&2; exit 1 ;; esac
case "$IMAGE_UNITS" in 0|1) ;; *) echo "ERROR: IMAGE_UNITS must be 0 or 1" >&2; exit 1 ;; esac
case "$WORKER_CERT" in per-node|shared) ;; *) echo "ERROR: WORKER_CERT must be per-node or shared" >&2; exit 1 ;; esac
gen_parse_nodes
managers=0
for i in "${!names[@]}"; do
  if [ "${roles[$i]}" = manager ]; then managers=$(( managers + 1 )); fi
done
MIN_NODES="${MIN_NODES:-${#names[@]}}"
JOIN_GRACE="${JOIN_GRACE:-300}"
gen_check_number MIN_NODES "$MIN_NODES" $(( managers + 1 )) "${#names[@]}" ||
  { echo "ERROR: MIN_NODES is the number of nodes (with the bootstrap node) that must join: from $(( managers + 1 )) (the managers) to ${#names[@]} (all nodes)" >&2; exit 1; }
gen_check_number JOIN_GRACE "$JOIN_GRACE" 1 86400 || exit 1
gen_check_number JOIN_WINDOW "$JOIN_WINDOW" 60 86400 || exit 1
gen_check_number MAX_FETCH "$MAX_FETCH" 1 1000 || exit 1
[ $(( CERT_DAYS * 86400 )) -gt "$JOIN_WINDOW" ] ||
  { echo "ERROR: CERT_DAYS ($CERT_DAYS) is shorter than JOIN_WINDOW ($JOIN_WINDOW seconds)" >&2; exit 1; }
gen_ca

# The bootstrap node has the server key. The other nodes have client keys.
gen_server_cert "$OUT/ca/${names[$boot]}" "${names[$boot]}" "$BOOTSTRAP_IP"
workers=0; worker_ips=""
for i in "${!names[@]}"; do
  [ "$i" -eq "$boot" ] && continue
  if [ "${roles[$i]}" = worker ]; then workers=$(( workers + 1 )); worker_ips="${worker_ips:+$worker_ips,}${ips[$i]}"; fi
  if [ "$WORKER_CERT" = per-node ] || [ "${roles[$i]}" = manager ]; then
    gen_client_cert "$OUT/ca/${names[$i]}" "${names[$i]}"
  fi
done
if [ "$WORKER_CERT" = shared ] && [ "$workers" -gt 0 ]; then
  gen_client_cert "$OUT/ca/workers" "workers"
fi

WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT

# Allow file: <common name> <ip[,ip...]> <role> <max requests>
{
  for i in "${!names[@]}"; do
    [ "$i" -eq "$boot" ] && continue
    if [ "$WORKER_CERT" = shared ] && [ "${roles[$i]}" = worker ]; then continue; fi
    echo "${names[$i]} ${ips[$i]} ${roles[$i]} $MAX_FETCH"
  done
  if [ "$WORKER_CERT" = shared ] && [ "$workers" -gt 0 ]; then
    echo "workers $worker_ips worker $(( workers * MAX_FETCH ))"
  fi
  [ -z "$EXTRA_ALLOW" ] || printf '%s\n' "$EXTRA_ALLOW"
} > "$WORK/allow"

printf '%s=%q\n' BOOTSTRAP_IP "$BOOTSTRAP_IP" REMOTE_PORT "$REMOTE_PORT" > "$WORK/api.env"
{
  printf '%s=%q\n' BOOTSTRAP_IP "$BOOTSTRAP_IP" REMOTE_PORT "$REMOTE_PORT" \
    EXPECTED_NODES "${#names[@]}" MIN_NODES "$MIN_NODES" JOIN_GRACE "$JOIN_GRACE" JOIN_TIMEOUT "$JOIN_WINDOW" \
    MKE_URL "$MKE_URL" ADMIN_USER "$ADMIN_USER" ADMIN_PASS "$ADMIN_PASS" MKE_FLAGS "$MKE_FLAGS"
  [ -z "$INSTALL_ENV_EXTRA" ] || printf '%s\n' "$INSTALL_ENV_EXTRA"
} > "$WORK/install.env"
sed "s/@JOIN_WINDOW@/$JOIN_WINDOW/" "$HERE/files/mke3-join-api.service" > "$WORK/mke3-join-api.service"
# The POC copy of the unit sets RuntimeMaxSec from the generator. The image unit gets it from the controller.

for i in "${!names[@]}"; do
  name="${names[$i]}"
  f="$OUT/$name.cloud-config.yaml"
  {
    echo "#cloud-config"
    echo "write_files:"
    if [ "$i" -eq "$boot" ]; then
      gen_entry /etc/mke3/join/ca.pem 0644 "$OUT/ca/ca.pem"
      gen_entry /etc/mke3/join/server-cert.pem 0644 "$OUT/ca/$name-cert.pem"
      gen_entry /etc/mke3/join/server-key.pem 0600 "$OUT/ca/$name-key.pem"
      gen_entry /etc/mke3/join/allow 0600 "$WORK/allow"
      gen_entry /etc/mke3/join/api.env 0644 "$WORK/api.env"
      gen_entry /etc/mke3/install/install.env 0600 "$WORK/install.env"
      if [ "$IMAGE_UNITS" = 0 ]; then
        gen_entry /etc/mke3/join/join-handler.sh 0755 "$HERE/files/join-handler.sh" gz
        gen_entry /etc/systemd/system/mke3-join-api.service 0644 "$WORK/mke3-join-api.service"
        gen_entry /etc/mke3/install/endpoint-install.sh 0700 "$HERE/files/endpoint-install.sh" gz
        gen_entry /etc/systemd/system/mke3-endpoint-install.service 0644 "$HERE/files/mke3-endpoint-install.service"
      fi
    else
      if [ "$WORKER_CERT" = shared ] && [ "${roles[$i]}" = worker ]; then prefix="$OUT/ca/workers"; else prefix="$OUT/ca/$name"; fi
      printf 'BOOTSTRAP_IP=%q\nREMOTE_PORT=%q\nNODE_IP=%q\nTLS_DIR=/etc/mke3/join-client/tls\n' \
        "$BOOTSTRAP_IP" "$REMOTE_PORT" "${ips[$i]}" > "$WORK/join.env"
      [ -z "$JOIN_ENV_EXTRA" ] || printf '%s\n' "$JOIN_ENV_EXTRA" >> "$WORK/join.env"
      gen_entry /etc/mke3/join-client/tls/ca.pem 0644 "$OUT/ca/ca.pem"
      gen_entry /etc/mke3/join-client/tls/client-cert.pem 0644 "$prefix-cert.pem"
      gen_entry /etc/mke3/join-client/tls/client-key.pem 0600 "$prefix-key.pem"
      gen_entry /etc/mke3/join-client/join.env 0600 "$WORK/join.env"
      if [ "$IMAGE_UNITS" = 0 ]; then
        gen_entry /etc/mke3/join-client/endpoint-join.sh 0700 "$HERE/files/endpoint-join.sh" gz
        gen_entry /etc/systemd/system/mke3-endpoint-join.service 0644 "$HERE/files/mke3-endpoint-join.service"
      fi
    fi
    [ "$FIREWALLD" = off ] || { echo "bootcmd:"; gen_firewall_bootcmd "${roles[$i]}"; }
    run=()
    [ "$FIREWALLD" = on ] || run+=("systemctl disable --now firewalld")
    [ "$DISABLE_SSHD" = 0 ] || run+=("systemctl mask --now sshd.service sshd.socket")
    if [ "$IMAGE_UNITS" = 0 ]; then
      run+=("systemctl daemon-reload")
      if [ "$i" -eq "$boot" ]; then
        run+=("systemctl enable --now --no-block mke3-endpoint-install.service")
      else
        run+=("systemctl enable --now --no-block mke3-endpoint-join.service")
      fi
    fi
    if [ "${#run[@]}" -gt 0 ]; then
      echo "runcmd:"
      printf '  - %s\n' "${run[@]}"
    fi
  } > "$f"
  echo "wrote $f ($(wc -c < "$f") bytes)"
done
gen_write_admin_creds
