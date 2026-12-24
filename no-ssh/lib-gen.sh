#!/usr/bin/env bash
# shellcheck disable=SC2034  # The sourcing scripts use the variables that this file sets.
# POC: functions for gen-userdata.sh and gen-kickstart.sh.
# These scripts are convenience helpers. They are not a fully supported piece of code.
# Source this file. The file sets no shell options.
# WARNING: the generated files contain private keys and the MKE admin password.

# The settings that gen-userdata.sh and gen-kickstart.sh both accept.
GEN_COMMON_SETTINGS="MKE_URL ADMIN_USER ADMIN_PASS REMOTE_PORT CERT_DAYS MKE_FLAGS WORKER_CERT MAX_FETCH JOIN_WINDOW MIN_NODES JOIN_GRACE EXTRA_ALLOW INSTALL_ENV_EXTRA JOIN_ENV_EXTRA FIREWALLD DISABLE_SSHD"

# gen_load_settings <file> <allowed names, separated by spaces>
# Read NAME=value lines. A variable that is already set in the environment keeps its value.
# The function reads the file as text and does not run it. A value ends at the end of the line.
gen_load_settings() {
  local file=$1 allowed=" $2 " line name value n=0 seen=" "
  [ -f "$file" ] || { echo "ERROR: the settings file $file does not exist" >&2; return 1; }
  while IFS= read -r line || [ -n "$line" ]; do
    n=$(( n + 1 ))
    line="${line#"${line%%[![:space:]]*}"}"
    case "$line" in ""|"#"*) continue ;; esac
    [[ "$line" =~ ^([A-Z][A-Z0-9_]*)=(.*)$ ]] || { echo "ERROR: $file:$n: the line is not NAME=value" >&2; return 1; }
    name="${BASH_REMATCH[1]}"; value="${BASH_REMATCH[2]}"
    case "$allowed" in *" $name "*) ;; *) echo "ERROR: $file:$n: $name is not a setting of this script" >&2; return 1 ;; esac
    case "$seen" in *" $name "*) echo "ERROR: $file:$n: $name is set twice" >&2; return 1 ;; esac
    seen="$seen$name "
    if [[ "$value" =~ ^\"(.*)\"$ ]] || [[ "$value" =~ ^\'(.*)\'$ ]]; then value="${BASH_REMATCH[1]}"; fi
    if [ -z "${!name+x}" ]; then printf -v "$name" '%s' "$value"; fi
  done < "$file"
}

# gen_args <allowed names, separated by spaces> <arguments of the script>
# The function takes the option -c <file> (or --config <file>) out of the arguments and loads the settings of the file.
# It sets the array GEN_ARGS to the other arguments.
gen_args() {
  local allowed=$1 file=""
  shift
  GEN_ARGS=()
  while [ $# -gt 0 ]; do
    case "$1" in
      -c|--config) [ $# -ge 2 ] || { echo "ERROR: $1 needs a file name" >&2; return 1; }; file="$2"; shift 2 ;;
      *) GEN_ARGS+=("$1"); shift ;;
    esac
  done
  if [ -z "$file" ]; then return 0; fi
  gen_load_settings "$file" "$allowed"
}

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

# gen_day2_init <usage text> <nodes.conf> <output dir>
# The day-2 counterpart of gen_init. It checks the join input (SWARM_TOKEN, SWARM_MANAGER, FIREWALLD, DISABLE_SSHD),
# reads the node list in the day-2 format and makes the output directory. The caller sets the defaults of FIREWALLD
# and DISABLE_SSHD before it calls this function. The function sets NODES_CONF, OUT and the arrays of gen_parse_nodes.
gen_day2_init() {
  local usage=$1
  NODES_CONF="${2:?$usage}"
  OUT="${3:?$usage}"
  : "${SWARM_TOKEN:?set SWARM_TOKEN (the worker join token of the running cluster)}"
  : "${SWARM_MANAGER:?set SWARM_MANAGER (<address of a manager>:2377)}"
  [[ "$SWARM_TOKEN" =~ ^SWMTKN-1-[A-Za-z0-9-]+$ ]] || { echo "ERROR: SWARM_TOKEN is not a swarm join token (SWMTKN-1-...)" >&2; return 1; }
  [[ "$SWARM_MANAGER" =~ ^[A-Za-z0-9.-]+:[0-9]+$ ]] || { echo "ERROR: SWARM_MANAGER must be <address>:<port>, for example 10.0.0.10:2377" >&2; return 1; }
  gen_check_number "the port of SWARM_MANAGER" "${SWARM_MANAGER##*:}" 1 65535 || return 1
  case "$FIREWALLD" in on|off) ;; *) echo "ERROR: FIREWALLD must be on or off" >&2; return 1 ;; esac
  case "$DISABLE_SSHD" in 0|1) ;; *) echo "ERROR: DISABLE_SSHD must be 0 or 1" >&2; return 1 ;; esac
  umask 077
  gen_parse_nodes day2 || return 1
  mkdir -p "$OUT"
}

# gen_check_number <name> <value> <min> <max>: succeed when the value is an integer in the range.
gen_check_number() {
  # A number with a leading zero is an octal number for the arithmetic of Bash. Refuse it.
  if [[ "$2" =~ ^(0|[1-9][0-9]*)$ ]] && [ "$2" -ge "$3" ] && [ "$2" -le "$4" ]; then return 0; fi
  echo "ERROR: $1 must be a number from $3 to $4. Write it without a leading zero (got '$2')." >&2; return 1
}

# gen_parse_nodes [day2]: read "<name> <ip> <bootstrap|manager|worker>" lines from NODES_CONF.
# The function sets the arrays names, ips and roles, the index boot and BOOTSTRAP_IP.
# With the argument day2, the file lists nodes that join a running cluster. It has no bootstrap node.
# The role manager then means a node that the operator promotes after the join.
# The address of such a node may be "-" (the node gets its address from DHCP).
gen_parse_nodes() {
  local mode=${1:-install} name ip role
  names=(); ips=(); roles=(); boot=-1
  # The last line may have no newline. read then fails but still sets the variables.
  while read -r name ip role _ || [ -n "${name:-}" ]; do
    case "$name" in ''|'#'*) continue ;; esac
    case "$role" in
      bootstrap) [ "$mode" = install ] || { echo "ERROR: a day-2 node list has no bootstrap node ($name)" >&2; return 1; }
                 [ "$boot" -eq -1 ] || { echo "ERROR: more than one bootstrap node" >&2; return 1; }
                 boot=${#names[@]} ;;
      manager|worker) ;;
      *) echo "ERROR: bad role '$role' for $name" >&2; return 1 ;;
    esac
    names+=("$name"); ips+=("$ip"); roles+=("$role")
  done < "$NODES_CONF"
  if [ "$mode" = day2 ]; then
    [ "${#names[@]}" -gt 0 ] || { echo "ERROR: no node in $NODES_CONF" >&2; return 1; }
    gen_validate_nodes day2
    return
  fi
  [ "$boot" -ge 0 ] || { echo "ERROR: no bootstrap node in $NODES_CONF" >&2; return 1; }
  BOOTSTRAP_IP="${ips[$boot]}"
  gen_validate_nodes
}

# gen_validate_nodes [day2]: check the names and the addresses in the arrays names and ips.
# A name is used in a file name and as the common name of a certificate.
gen_validate_nodes() {
  local mode=${1:-install} i j o octets managers=0
  for i in "${!names[@]}"; do
    if [[ ! "${names[$i]}" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]{0,61}[A-Za-z0-9])?$ ]]; then
      echo "ERROR: the node name '${names[$i]}' is not valid. Use letters, digits, dot and hyphen (63 characters at most)." >&2; return 1
    fi
    # The names "ca" and "workers" are the file names of the CA and of the shared worker certificate.
    # Names are compared without case, because the file system of the operator can ignore case.
    case "${names[$i],,}" in
      ca|workers) echo "ERROR: the node name '${names[$i]}' is reserved. Use another name." >&2; return 1 ;;
    esac
    for j in "${!names[@]}"; do
      [ "$j" -lt "$i" ] || continue
      if [ "${names[$j],,}" = "${names[$i],,}" ]; then echo "ERROR: the node name '${names[$i]}' is used twice (names are compared without case)" >&2; return 1; fi
    done
    if [ "$mode" = day2 ] && [ "${ips[$i]}" = - ]; then continue; fi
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
      if [ "${ips[$j]}" = "${ips[$i]}" ]; then echo "ERROR: the address ${ips[$i]} is used by ${names[$j]} and ${names[$i]}" >&2; return 1; fi
    done
    if [ "${roles[$i]}" != worker ]; then managers=$(( managers + 1 )); fi
  done
  if [ "$mode" = install ] && [ $(( managers % 2 )) -eq 0 ]; then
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

# gen_firewall_cmds <role>: print the commands that open the MKE ports in firewalld, one for each line.
# They are the firewalld services of the image, in the same zones as the Ansible path
# (ansible/tasks/mke-open-ports-tasks.yml). The bootstrap node and the managers use the manager services.
# The join endpoint port is not in this list. The controller opens it at the start and closes it at the end.
gen_firewall_cmds() {
  local kind=manager
  [ "$1" = worker ] && kind=worker
  echo "firewall-offline-cmd --zone=trusted --add-interface=lo"
  [ "$kind" = manager ] && echo "firewall-offline-cmd --zone=public --add-service=mke_manager_external"
  echo "firewall-offline-cmd --zone=public --add-service=mke_${kind}_internal"
  echo "firewall-offline-cmd --zone=trusted --add-service=mke_${kind}_self"
  echo "systemctl enable firewalld"
  echo "systemctl restart firewalld"
}

# gen_firewall_bootcmd <role>: print the commands of gen_firewall_cmds as cloud-config bootcmd items.
# bootcmd runs before Docker starts. A restart of firewalld then does not remove the rules of Docker.
gen_firewall_bootcmd() {
  gen_firewall_cmds "$1" | sed 's/^/  - /'
}

# gen_prepare: the common part of gen-userdata.sh and gen-kickstart.sh. Call it after gen_init.
# It reads the settings (see gen-userdata.sh), checks them, reads the node list, makes the CA and the certificates,
# and writes the allow file, api.env and install.env to the directory WORK (a new temporary directory).
# The caller removes WORK at its end. The function returns 1 on an error.
gen_prepare() {
  WORKER_CERT="${WORKER_CERT:-per-node}"
  MAX_FETCH="${MAX_FETCH:-5}"
  JOIN_WINDOW="${JOIN_WINDOW:-3600}"
  EXTRA_ALLOW="${EXTRA_ALLOW:-}"
  INSTALL_ENV_EXTRA="${INSTALL_ENV_EXTRA:-}"
  JOIN_ENV_EXTRA="${JOIN_ENV_EXTRA:-}"
  FIREWALLD="${FIREWALLD:-on}"
  DISABLE_SSHD="${DISABLE_SSHD:-1}"
  case "$FIREWALLD" in on|off) ;; *) echo "ERROR: FIREWALLD must be on or off" >&2; return 1 ;; esac
  case "$DISABLE_SSHD" in 0|1) ;; *) echo "ERROR: DISABLE_SSHD must be 0 or 1" >&2; return 1 ;; esac
  case "$WORKER_CERT" in per-node|shared) ;; *) echo "ERROR: WORKER_CERT must be per-node or shared" >&2; return 1 ;; esac
  gen_parse_nodes || return 1
  local i managers=0
  for i in "${!names[@]}"; do
    if [ "${roles[$i]}" = manager ]; then managers=$(( managers + 1 )); fi
  done
  MIN_NODES="${MIN_NODES:-${#names[@]}}"
  JOIN_GRACE="${JOIN_GRACE:-300}"
  gen_check_number MIN_NODES "$MIN_NODES" $(( managers + 1 )) "${#names[@]}" ||
    { echo "ERROR: MIN_NODES is the number of nodes (with the bootstrap node) that must join: from $(( managers + 1 )) (the managers) to ${#names[@]} (all nodes)" >&2; return 1; }
  gen_check_number JOIN_GRACE "$JOIN_GRACE" 1 86400 || return 1
  gen_check_number JOIN_WINDOW "$JOIN_WINDOW" 60 86400 || return 1
  gen_check_number MAX_FETCH "$MAX_FETCH" 1 1000 || return 1
  [ $(( CERT_DAYS * 86400 )) -gt "$JOIN_WINDOW" ] ||
    { echo "ERROR: CERT_DAYS ($CERT_DAYS) is shorter than JOIN_WINDOW ($JOIN_WINDOW seconds)" >&2; return 1; }
  gen_ca || return 1

  # The bootstrap node has the server key. The other nodes have client keys.
  gen_server_cert "$OUT/ca/${names[$boot]}" "${names[$boot]}" "$BOOTSTRAP_IP"
  WORKERS=0
  local worker_ips=""
  for i in "${!names[@]}"; do
    [ "$i" -eq "$boot" ] && continue
    if [ "${roles[$i]}" = worker ]; then WORKERS=$(( WORKERS + 1 )); worker_ips="${worker_ips:+$worker_ips,}${ips[$i]}"; fi
    if [ "$WORKER_CERT" = per-node ] || [ "${roles[$i]}" = manager ]; then
      gen_client_cert "$OUT/ca/${names[$i]}" "${names[$i]}"
    fi
  done
  if [ "$WORKER_CERT" = shared ] && [ "$WORKERS" -gt 0 ]; then
    gen_client_cert "$OUT/ca/workers" "workers"
  fi

  WORK="$(mktemp -d)"

  # Allow file: <common name> <ip[,ip...]> <role> <max requests>
  {
    for i in "${!names[@]}"; do
      [ "$i" -eq "$boot" ] && continue
      if [ "$WORKER_CERT" = shared ] && [ "${roles[$i]}" = worker ]; then continue; fi
      echo "${names[$i]} ${ips[$i]} ${roles[$i]} $MAX_FETCH"
    done
    if [ "$WORKER_CERT" = shared ] && [ "$WORKERS" -gt 0 ]; then
      echo "workers $worker_ips worker $(( WORKERS * MAX_FETCH ))"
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
}

# gen_node_files <index>: print the files of one node, one for each line: <path> <mode> <source file>.
# The source file is the content. The node gets the file at <path>, owned by root. The path of a source file
# can have spaces, so read the last field as the rest of the line.
# Call it after gen_prepare.
gen_node_files() {
  local i=$1 name prefix
  name="${names[$i]}"
  if [ "$i" -eq "$boot" ]; then
    echo "/etc/mke3/join/ca.pem 0644 $OUT/ca/ca.pem"
    echo "/etc/mke3/join/server-cert.pem 0644 $OUT/ca/$name-cert.pem"
    echo "/etc/mke3/join/server-key.pem 0600 $OUT/ca/$name-key.pem"
    echo "/etc/mke3/join/allow 0600 $WORK/allow"
    echo "/etc/mke3/join/api.env 0644 $WORK/api.env"
    echo "/etc/mke3/install/install.env 0600 $WORK/install.env"
  else
    if [ "$WORKER_CERT" = shared ] && [ "${roles[$i]}" = worker ]; then prefix="$OUT/ca/workers"; else prefix="$OUT/ca/$name"; fi
    printf 'BOOTSTRAP_IP=%q\nREMOTE_PORT=%q\nNODE_IP=%q\nTLS_DIR=/etc/mke3/join-client/tls\n' \
      "$BOOTSTRAP_IP" "$REMOTE_PORT" "${ips[$i]}" > "$WORK/join-$name.env"
    [ -z "$JOIN_ENV_EXTRA" ] || printf '%s\n' "$JOIN_ENV_EXTRA" >> "$WORK/join-$name.env"
    echo "/etc/mke3/join-client/tls/ca.pem 0644 $OUT/ca/ca.pem"
    echo "/etc/mke3/join-client/tls/client-cert.pem 0644 $prefix-cert.pem"
    echo "/etc/mke3/join-client/tls/client-key.pem 0600 $prefix-key.pem"
    echo "/etc/mke3/join-client/join.env 0600 $WORK/join-$name.env"
  fi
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
