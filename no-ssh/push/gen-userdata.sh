#!/usr/bin/env bash
# POC (push design): generate the certificates and one cloud-config file for each node.
# Usage: MKE_URL=<url> gen-userdata.sh <nodes.conf> <output-dir>
# WARNING: the files contain private keys and the MKE admin password.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=../common/lib-gen.sh
. "$HERE/../common/lib-gen.sh"
gen_init "usage: MKE_URL=<url> $0 <nodes.conf> <output-dir>" "${1:-}" "${2:-}"
gen_parse_nodes
gen_ca

# The bootstrap node has the client key. Every other node has a server key.
gen_client_cert "$OUT/ca/client" "mke3-bootstrap"
for i in "${!names[@]}"; do
  [ "$i" -eq "$boot" ] && continue
  gen_server_cert "$OUT/ca/${names[$i]}" "${names[$i]}" "${ips[$i]}"
done

WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
gen_docker_files "$WORK"
{
  printf '%s=%q\n' BOOTSTRAP_IP "$BOOTSTRAP_IP" REMOTE_PORT "$REMOTE_PORT" \
    TLS_DIR /etc/mke3/install/tls MKE_URL "$MKE_URL" ADMIN_USER "$ADMIN_USER" \
    ADMIN_PASS "$ADMIN_PASS" MKE_FLAGS "$MKE_FLAGS"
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
      gen_entry /etc/mke3/install/tls/ca.pem 0644 "$OUT/ca/ca.pem"
      gen_entry /etc/mke3/install/tls/client-cert.pem 0644 "$OUT/ca/client-cert.pem"
      gen_entry /etc/mke3/install/tls/client-key.pem 0600 "$OUT/ca/client-key.pem"
      gen_entry /etc/mke3/install/install.env 0600 "$WORK/install.env"
      gen_entry /etc/mke3/install/nodes 0600 "$WORK/nodes"
      gen_entry /etc/mke3/install/bootstrap-install.sh 0700 "$HERE/files/bootstrap-install.sh" gz
      gen_entry /etc/systemd/system/mke3-bootstrap-install.service 0644 "$HERE/files/mke3-bootstrap-install.service"
    else
      gen_docker_entries "$WORK" "$OUT/ca/$name"
    fi
    echo "runcmd:"
    echo "  - systemctl disable --now firewalld"
    echo "  - systemctl daemon-reload"
    if [ "$i" -eq "$boot" ]; then
      echo "  - systemctl enable --now --no-block mke3-bootstrap-install.service"
    else
      echo "  - systemctl restart docker.socket docker.service"
    fi
  } > "$f"
  echo "wrote $f ($(wc -c < "$f") bytes)"
done
gen_write_admin_creds
