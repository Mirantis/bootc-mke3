#!/usr/bin/env bash
# POC (endpoint design): generate the certificates and one cloud-config file for each node.
# This script is a convenience helper. It is not a fully supported piece of code.
# Usage: MKE_URL=<url> gen-userdata.sh [-c <settings-file>] <nodes.conf> <output-dir>
# nodes.conf: one line for each node: <name> <ip> <bootstrap|manager|worker>
#   Each node needs its IPv4 address. The endpoint accepts a request only from that address.
# Day 2: SWARM_TOKEN=<worker token> SWARM_MANAGER=<address:2377> gen-userdata.sh [-c <settings-file>] day2 <nodes.conf> <output-dir>
#   One cloud-config file for each node that joins a running cluster with the no-touch join (swarm-join.service).
#   It needs no MKE_URL, no certificates and no admin credentials.
#   nodes.conf has lines <name> <ip> <manager|worker>. The role manager opens the firewalld services of a manager.
#   The node still joins as a worker. The operator promotes it after the join.
#   The address has no use in this mode, because the cloud gives the address. It may be "-".
# Settings (environment, or a file with the option -c <file> or --config <file>):
#   -c, --config  read settings from a file. Each line is NAME=value. Empty lines and lines that start with # are ignored.
#                 The value can be in single or double quotes. The script does not run the file and does not expand the value.
#                 A variable that is set in the environment keeps its value, so the environment overrides the file.
#   WORKER_CERT=per-node (default) | shared
#     per-node: each node has its own client certificate.
#     shared:   all workers share one client certificate and key. The files of the workers differ in the node address. Managers keep their own.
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
#   USERDATA_WARN_BYTES  the generator warns when a file is larger than this (default 16384, the limit of user-data in AWS EC2)
# The image (bootc-mirantis, branch PRODENG-3894 or later) has the scripts and the systemd units.
# The user-data holds only certificates, keys, env files and the firewalld and sshd commands.
# WARNING: the files contain private keys and the MKE admin password.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib-gen.sh
. "$HERE/lib-gen.sh"
gen_args "$GEN_COMMON_SETTINGS SWARM_TOKEN SWARM_MANAGER USERDATA_WARN_BYTES" "$@"
set -- ${GEN_ARGS[@]+"${GEN_ARGS[@]}"}
USERDATA_WARN_BYTES="${USERDATA_WARN_BYTES:-16384}"
USAGE="usage: MKE_URL=<url> $0 [-c <settings-file>] <nodes.conf> <output-dir>
       SWARM_TOKEN=<token> SWARM_MANAGER=<address:2377> $0 [-c <settings-file>] day2 <nodes.conf> <output-dir>"
mode=install
if [ "${1:-}" = day2 ]; then mode=day2; shift; fi
if [ "$mode" = install ]; then
  gen_init "$USAGE" "${1:-}" "${2:-}"
  gen_prepare
else
  FIREWALLD="${FIREWALLD:-on}"
  DISABLE_SSHD="${DISABLE_SSHD:-1}"
  gen_day2_init "$USAGE" "${1:-}" "${2:-}" || exit 1
  WORK="$(mktemp -d)"
  printf 'SWARM_TOKEN=%s\nSWARM_MANAGER=%s\n' "$SWARM_TOKEN" "$SWARM_MANAGER" > "$WORK/swarm-join.env"
fi
trap 'rm -rf "$WORK"' EXIT

for i in "${!names[@]}"; do
  name="${names[$i]}"
  f="$OUT/$name.cloud-config.yaml"
  {
    echo "#cloud-config"
    echo "write_files:"
    if [ "$mode" = install ]; then
      while read -r path file_mode src; do
        gen_entry "$path" "$file_mode" "$src"
      done < <(gen_node_files "$i")
    else
      # The file is on tmpfs, so the token never reaches the disk of the node.
      gen_entry /run/mke3/swarm-join.env 0600 "$WORK/swarm-join.env"
    fi
    [ "$FIREWALLD" = off ] || { echo "bootcmd:"; gen_firewall_bootcmd "${roles[$i]}"; }
    run=()
    [ "$FIREWALLD" = on ] || run+=("systemctl disable --now firewalld")
    [ "$DISABLE_SSHD" = 0 ] || run+=("systemctl mask --now sshd.service sshd.socket")
    if [ "${#run[@]}" -gt 0 ]; then
      echo "runcmd:"
      printf '  - %s\n' "${run[@]}"
    fi
  } > "$f"
  size="$(wc -c < "$f")"
  echo "wrote $f ($size bytes)"
  if [ "$size" -gt "$USERDATA_WARN_BYTES" ]; then
    echo "WARNING: $f is larger than $USERDATA_WARN_BYTES bytes. AWS EC2 refuses user-data above 16384 bytes. cloud-init reads gzip data, so you can compress the file (gzip -9 -n) and pass it with fileb://." >&2
  fi
done
[ "$mode" = day2 ] || gen_write_admin_creds
