#!/usr/bin/env bash
# shellcheck disable=SC2034  # The sourcing scripts use the variables that this file sets.
# POC: functions for gen-userdata.sh.
# Source this file. The file sets no shell options.
# WARNING: the generated files contain private keys and the MKE admin password.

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
  # The endpoint runs without privileges (no capability CAP_NET_BIND_SERVICE). It cannot bind to a port below 1024.
  gen_check_number REMOTE_PORT "$REMOTE_PORT" 1024 65535 || return 1
  # Swarm listens on these ports of the bootstrap node before the endpoint starts. The endpoint could not bind to them.
  case "$REMOTE_PORT" in
    2377|7946) echo "ERROR: REMOTE_PORT $REMOTE_PORT is a port of Swarm (2377/tcp, 7946/tcp and udp). Use another port." >&2; return 1 ;;
  esac
  gen_check_number CERT_DAYS "$CERT_DAYS" 1 3650 || return 1
  case "$ADMIN_PASS" in *$'\n'*|*$'\r'*) echo "ERROR: ADMIN_PASS must not contain a newline" >&2; return 1 ;; esac
  case "$ADMIN_USER" in ''|*[!A-Za-z0-9._-]*) echo "ERROR: ADMIN_USER must have only letters, digits, dot, underscore and hyphen" >&2; return 1 ;; esac
  umask 077
  mkdir -p "$OUT/ca"
}

# gen_check_number <name> <value> <min> <max>: succeed when the value is an integer in the range.
gen_check_number() {
  # A number with a leading zero is an octal number for the arithmetic of Bash. Refuse it.
  if [[ "$2" =~ ^(0|[1-9][0-9]*)$ ]] && [ "$2" -ge "$3" ] && [ "$2" -le "$4" ]; then return 0; fi
  echo "ERROR: $1 must be a number from $3 to $4. Write it without a leading zero (got '$2')." >&2; return 1
}

# gen_parse_nodes: read "<name> <ip> <bootstrap|manager|worker>" lines from NODES_CONF.
# The function sets the arrays names, ips and roles, the index boot and BOOTSTRAP_IP.
gen_parse_nodes() {
  local name ip role
  names=(); ips=(); roles=(); boot=-1
  # The last line may have no newline. read then fails but still sets the variables.
  while read -r name ip role _ || [ -n "${name:-}" ]; do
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
    # The names "ca" and "workers" are the file names of the CA and of the shared worker certificate.
    # Names are compared without case, because the file system of the operator can ignore case.
    case "${names[$i],,}" in
      ca|workers) echo "ERROR: the node name '${names[$i]}' is reserved. Use another name." >&2; return 1 ;;
    esac
    if [[ ! "${ips[$i]}" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
      echo "ERROR: '${ips[$i]}' of ${names[$i]} is not an IPv4 address" >&2; return 1
    fi
    IFS=. read -ra octets <<< "${ips[$i]}"
    for o in "${octets[@]}"; do
      if [ "$((10#$o))" -gt 255 ]; then echo "ERROR: '${ips[$i]}' of ${names[$i]} is not an IPv4 address (octet above 255)" >&2; return 1; fi
      # The endpoint compares the text of the address with the source address of the connection. 10.0.0.01 would never match.
      if [[ ! "$o" =~ ^(0|[1-9][0-9]*)$ ]]; then echo "ERROR: '${ips[$i]}' of ${names[$i]} has an octet with a leading zero. Write the address without leading zeros." >&2; return 1; fi
    done
    for j in "${!names[@]}"; do
      [ "$j" -lt "$i" ] || continue
      if [ "${names[$j],,}" = "${names[$i],,}" ]; then echo "ERROR: the node name '${names[$i]}' is used twice (names are compared without case)" >&2; return 1; fi
      if [ "${ips[$j]}" = "${ips[$i]}" ]; then echo "ERROR: the address ${ips[$i]} is used by ${names[$j]} and ${names[$i]}" >&2; return 1; fi
    done
    if [ "${roles[$i]}" != worker ]; then managers=$(( managers + 1 )); fi
  done
  if [ $(( managers % 2 )) -eq 0 ]; then
    echo "WARNING: the cluster has $managers managers. An even number of managers gives no more fault tolerance than $(( managers - 1 ))." >&2
  fi
}

# gen_ca: create the CA (EC P-256) in $OUT/ca if it does not exist.
# An existing CA must stay valid for JOIN_WINDOW seconds. Otherwise the new certificates fail the TLS check.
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
  elif ! openssl x509 -in "$OUT/ca/ca.pem" -noout -checkend "${JOIN_WINDOW:-0}" >/dev/null; then
    echo "ERROR: the CA in $OUT/ca expires in less than ${JOIN_WINDOW:-0} seconds (the join window), or it has expired. Remove $OUT/ca or use another output directory." >&2
    return 1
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
  # The content is in quotes. An empty file (for example, the allow file of a cluster with one node) gives an empty string and not null.
  printf '  - path: %s\n    permissions: "%s"\n    owner: root:root\n    encoding: %s\n    content: "%s"\n' \
    "$1" "$2" "$enc" "$data"
}

# gen_write_admin_creds: write the admin credentials file.
gen_write_admin_creds() {
  # %q quotes the values. The file is meant to be sourced by a shell.
  printf 'admin_user=%q\nadmin_pass=%q\n' "$ADMIN_USER" "$ADMIN_PASS" > "$OUT/admin-creds.txt"
  echo "admin credentials: $OUT/admin-creds.txt"
}
