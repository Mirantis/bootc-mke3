#!/usr/bin/env bash
# shellcheck disable=SC2034  # The sourcing scripts use the variables that this file sets.
# POC: shared functions for push/gen-userdata.sh and pull/gen-userdata.sh.
# Source this file. The file sets no shell options.
# WARNING: the generated files contain private keys and the MKE admin password.

COMMON_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# gen_init <usage text> <nodes.conf> <output dir>
# The function sets NODES_CONF, OUT and the defaults for the other settings.
gen_init() {
  local usage=$1
  NODES_CONF="${2:?$usage}"
  OUT="${3:?$usage}"
  : "${MKE_URL:?set MKE_URL (DNS name or IP of the MKE endpoint)}"
  ADMIN_USER="${ADMIN_USER:-admin}"
  ADMIN_PASS="${ADMIN_PASS:-$(openssl rand -base64 18 | tr '+/' '-_')}"
  REMOTE_PORT="${REMOTE_PORT:-2378}"
  CERT_DAYS="${CERT_DAYS:-30}"
  MKE_FLAGS="${MKE_FLAGS:---default-node-orchestrator=kubernetes --nodeport-range=32768-35535 --force-minimums}"
  gen_check_number REMOTE_PORT "$REMOTE_PORT" 1 65535 || return 1
  gen_check_number CERT_DAYS "$CERT_DAYS" 1 3650 || return 1
  case "$ADMIN_PASS" in *$'\n'*|*$'\r'*) echo "ERROR: ADMIN_PASS must not contain a newline" >&2; return 1 ;; esac
  case "$ADMIN_USER" in ''|*[!A-Za-z0-9._-]*) echo "ERROR: ADMIN_USER must have only letters, digits, dot, underscore and hyphen" >&2; return 1 ;; esac
  umask 077
  mkdir -p "$OUT/ca"
}

# gen_check_number <name> <value> <min> <max>: succeed when the value is an integer in the range.
gen_check_number() {
  if [[ "$2" =~ ^[0-9]+$ ]] && [ "$2" -ge "$3" ] && [ "$2" -le "$4" ]; then return 0; fi
  echo "ERROR: $1 must be a number from $3 to $4 (got '$2')" >&2; return 1
}

# gen_parse_nodes: read "<name> <ip> <bootstrap|manager|worker>" lines from NODES_CONF.
# The function sets the arrays names, ips and roles, the index boot and BOOTSTRAP_IP.
gen_parse_nodes() {
  local name ip role
  names=(); ips=(); roles=(); boot=-1
  while read -r name ip role _; do
    case "$name" in ''|'#'*) continue ;; esac
    case "$role" in
      bootstrap) [ "$boot" -eq -1 ] || { echo "ERROR: more than one bootstrap node" >&2; return 1; }
                 boot=${#names[@]} ;;
      manager|worker) ;;
      *) echo "ERROR: bad role '$role' for $name" >&2; return 1 ;;
    esac
    names+=("$name"); ips+=("$ip"); roles+=("$role")
  done < "$NODES_CONF"
  [ "$boot" -ge 0 ] || { echo "ERROR: no bootstrap node in $NODES_CONF" >&2; return 1; }
  BOOTSTRAP_IP="${ips[$boot]}"
  gen_validate_nodes
}

# gen_validate_nodes: check the names and the addresses in the arrays names and ips.
# A name is used in a file name and as the common name of a certificate.
gen_validate_nodes() {
  local i j o octets managers=0
  for i in "${!names[@]}"; do
    if [[ ! "${names[$i]}" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]{0,61}[A-Za-z0-9])?$ ]]; then
      echo "ERROR: the node name '${names[$i]}' is not valid. Use letters, digits, dot and hyphen (63 characters at most)." >&2; return 1
    fi
    if [[ ! "${ips[$i]}" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
      echo "ERROR: '${ips[$i]}' of ${names[$i]} is not an IPv4 address" >&2; return 1
    fi
    IFS=. read -ra octets <<< "${ips[$i]}"
    for o in "${octets[@]}"; do
      if [ "$((10#$o))" -gt 255 ]; then echo "ERROR: '${ips[$i]}' of ${names[$i]} is not an IPv4 address (octet above 255)" >&2; return 1; fi
    done
    for j in "${!names[@]}"; do
      [ "$j" -lt "$i" ] || continue
      if [ "${names[$j]}" = "${names[$i]}" ]; then echo "ERROR: the node name '${names[$i]}' is used twice" >&2; return 1; fi
      if [ "${ips[$j]}" = "${ips[$i]}" ]; then echo "ERROR: the address ${ips[$i]} is used by ${names[$j]} and ${names[$i]}" >&2; return 1; fi
    done
    if [ "${roles[$i]}" != worker ]; then managers=$(( managers + 1 )); fi
  done
  if [ $(( managers % 2 )) -eq 0 ]; then
    echo "WARNING: the cluster has $managers managers. An even number of managers gives no more fault tolerance than $(( managers - 1 ))." >&2
  fi
}

# gen_ca: create the CA (EC P-256) in $OUT/ca if it does not exist.
gen_ca() {
  cat > "$OUT/ca/ca.cnf" <<CNF
[req]
distinguished_name = dn
prompt = no
[dn]
CN = mke3-poc-ca
[v3_ca]
basicConstraints = critical,CA:TRUE
keyUsage = critical,keyCertSign,cRLSign
subjectKeyIdentifier = hash
CNF
  if [ ! -f "$OUT/ca/ca.pem" ]; then
    openssl ecparam -name prime256v1 -genkey -noout -out "$OUT/ca/ca-key.pem"
    openssl req -x509 -new -key "$OUT/ca/ca-key.pem" -config "$OUT/ca/ca.cnf" \
      -extensions v3_ca -days "$CERT_DAYS" -out "$OUT/ca/ca.pem"
  fi
}

# gen_issue <file prefix> <common name> <extension lines>
# The function writes <prefix>-key.pem and <prefix>-cert.pem.
gen_issue() {
  local prefix=$1 cn=$2 ext=$3
  printf '%s\n' "$ext" > "$prefix.ext"
  openssl ecparam -name prime256v1 -genkey -noout -out "$prefix-key.pem"
  openssl req -new -key "$prefix-key.pem" -subj "/CN=$cn" -out "$prefix.csr"
  openssl x509 -req -in "$prefix.csr" -CA "$OUT/ca/ca.pem" -CAkey "$OUT/ca/ca-key.pem" \
    -CAcreateserial -days "$CERT_DAYS" -sha256 -extfile "$prefix.ext" -out "$prefix-cert.pem" 2>/dev/null
  rm -f "$prefix.csr" "$prefix.ext"
}

# gen_client_cert <file prefix> <common name>
gen_client_cert() {
  gen_issue "$1" "$2" "basicConstraints = CA:FALSE
keyUsage = digitalSignature
extendedKeyUsage = clientAuth"
}

# gen_server_cert <file prefix> <common name> <ip>
gen_server_cert() {
  gen_issue "$1" "$2" "basicConstraints = CA:FALSE
keyUsage = digitalSignature
extendedKeyUsage = serverAuth
subjectAltName = IP:$3"
}

# gen_docker_files <work dir>: write the Docker daemon files for a node with a TLS listener.
gen_docker_files() {
  sed "s/@REMOTE_PORT@/$REMOTE_PORT/" "$COMMON_DIR/files/docker.socket.d-mke3-remote.conf" > "$1/socket-dropin.conf"
  cat > "$1/daemon.json" <<JSON
{
  "tls": true,
  "tlsverify": true,
  "tlscacert": "/etc/docker/tls/ca.pem",
  "tlscert": "/etc/docker/tls/server-cert.pem",
  "tlskey": "/etc/docker/tls/server-key.pem"
}
JSON
}

# gen_firewall_bootcmd <role>: print the bootcmd items that open the MKE ports in firewalld.
# They are the firewalld services of the image, in the same zones as the Ansible path
# (ansible/tasks/mke-open-ports-tasks.yml). The bootstrap node and the managers use the manager services.
# bootcmd runs before Docker starts. A restart of firewalld then does not remove the rules of Docker.
# The join endpoint port is not in this list. The controller opens it at the start and closes it at the end.
gen_firewall_bootcmd() {
  local kind=manager
  [ "$1" = worker ] && kind=worker
  echo "  - firewall-offline-cmd --zone=trusted --add-interface=lo"
  [ "$kind" = manager ] && echo "  - firewall-offline-cmd --zone=public --add-service=mke_manager_external"
  echo "  - firewall-offline-cmd --zone=public --add-service=mke_${kind}_internal"
  echo "  - firewall-offline-cmd --zone=trusted --add-service=mke_${kind}_self"
  echo "  - systemctl enable firewalld"
  echo "  - systemctl restart firewalld"
}

# gen_entry <path> <mode> <source file> [gz]: print one write_files item.
gen_entry() {
  local data enc=b64
  if [ "${4:-}" = gz ]; then enc=gz+b64; data="$(gzip -9n < "$3" | base64 | tr -d '\n')"
  else data="$(base64 < "$3" | tr -d '\n')"; fi
  printf '  - path: %s\n    permissions: "%s"\n    owner: root:root\n    encoding: %s\n    content: %s\n' \
    "$1" "$2" "$enc" "$data"
}

# gen_docker_entries <work dir> <server cert prefix>: print the write_files items
# for a node with a TLS listener, including the close script.
gen_docker_entries() {
  gen_entry /etc/docker/tls/ca.pem 0644 "$OUT/ca/ca.pem"
  gen_entry /etc/docker/tls/server-cert.pem 0644 "$2-cert.pem"
  gen_entry /etc/docker/tls/server-key.pem 0600 "$2-key.pem"
  gen_entry /etc/docker/daemon.json 0644 "$1/daemon.json"
  gen_entry /etc/systemd/system/docker.socket.d/10-mke3-remote.conf 0644 "$1/socket-dropin.conf"
  gen_entry /etc/mke3/close-docker-api.sh 0700 "$COMMON_DIR/files/mke3-close-docker-api.sh" gz
  gen_entry /etc/systemd/system/mke3-close-docker-api.service 0644 "$COMMON_DIR/files/mke3-close-docker-api.service"
}

# gen_write_admin_creds: write the admin credentials file.
gen_write_admin_creds() {
  printf 'admin_user=%s\nadmin_pass=%s\n' "$ADMIN_USER" "$ADMIN_PASS" > "$OUT/admin-creds.txt"
  echo "admin credentials: $OUT/admin-creds.txt"
}
