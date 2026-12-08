#!/usr/bin/env bash
# POC (pull design): generate the certificates and one cloud-config file for each node.
# Usage: MKE_URL=<url> gen-userdata.sh <nodes.conf> <output-dir>
# WARNING: the files contain private keys and the MKE admin password.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=../common/lib-gen.sh
. "$HERE/../common/lib-gen.sh"
gen_init "usage: MKE_URL=<url> $0 <nodes.conf> <output-dir>" "${1:-}" "${2:-}"
gen_parse_nodes
gen_ca

# The bootstrap node has a server key. Every other node has a client key.
gen_server_cert "$OUT/ca/${names[$boot]}" "${names[$boot]}" "$BOOTSTRAP_IP"
for i in "${!names[@]}"; do
  [ "$i" -eq "$boot" ] && continue
  gen_client_cert "$OUT/ca/${names[$i]}" "${names[$i]}"
done

WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
gen_docker_files "$WORK"
{
  printf '%s=%q\n' BOOTSTRAP_IP "$BOOTSTRAP_IP" REMOTE_PORT "$REMOTE_PORT" \
    MKE_URL "$MKE_URL" ADMIN_USER "$ADMIN_USER" ADMIN_PASS "$ADMIN_PASS" \
    MKE_FLAGS "$MKE_FLAGS"
} > "$WORK/install.env"
for i in "${!names[@]}"; do
  [ "$i" -eq "$boot" ] && continue
  echo "${ips[$i]} ${roles[$i]}"
done > "$WORK/nodes"

for i in "${!names[@]}"; do
  name="${names[$i]}"
  f="$OUT/$name.cloud-config.yaml"
  {
    echo "#cloud-config"
    echo "write_files:"
    if [ "$i" -eq "$boot" ]; then
      gen_docker_entries "$WORK" "$OUT/ca/$name"
      gen_entry /etc/mke3/install/install.env 0600 "$WORK/install.env"
      gen_entry /etc/mke3/install/nodes 0600 "$WORK/nodes"
      gen_entry /etc/mke3/install/pull-install.sh 0700 "$HERE/files/pull-install.sh" gz
      gen_entry /etc/systemd/system/mke3-pull-install.service 0644 "$HERE/files/mke3-pull-install.service"
    else
      printf 'BOOTSTRAP_IP=%q\nREMOTE_PORT=%q\nNODE_IP=%q\nTLS_DIR=/etc/mke3/pull/tls\n' \
        "$BOOTSTRAP_IP" "$REMOTE_PORT" "${ips[$i]}" > "$WORK/pull.env"
      gen_entry /etc/mke3/pull/tls/ca.pem 0644 "$OUT/ca/ca.pem"
      gen_entry /etc/mke3/pull/tls/client-cert.pem 0644 "$OUT/ca/$name-cert.pem"
      gen_entry /etc/mke3/pull/tls/client-key.pem 0600 "$OUT/ca/$name-key.pem"
      gen_entry /etc/mke3/pull/pull.env 0600 "$WORK/pull.env"
      gen_entry /etc/mke3/pull/pull-join.sh 0700 "$HERE/files/pull-join.sh" gz
      gen_entry /etc/systemd/system/mke3-pull-join.service 0644 "$HERE/files/mke3-pull-join.service"
    fi
    echo "runcmd:"
    echo "  - systemctl disable --now firewalld"
    echo "  - systemctl daemon-reload"
    if [ "$i" -eq "$boot" ]; then
      echo "  - systemctl restart docker.socket docker.service"
      echo "  - systemctl enable --now --no-block mke3-pull-install.service"
    else
      echo "  - systemctl enable --now --no-block mke3-pull-join.service"
    fi
  } > "$f"
  echo "wrote $f ($(wc -c < "$f") bytes)"
done
gen_write_admin_creds
