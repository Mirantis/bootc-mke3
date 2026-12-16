#!/usr/bin/env bash
# POC (endpoint design): generate the certificates and one kickstart file for each node.
# Use it to install from the generic bootc-mke3 ISO (bare metal, vSphere), where cloud-init does not exist.
# The kickstart file has the same input as the user-data of gen-userdata.sh. It writes the files in the %post section.
#
# Usage:
#   MKE_URL=<url> IMAGE_REF=<oci reference> gen-kickstart.sh <nodes.conf> <output-dir>
#       Install: one kickstart file for each node of nodes.conf (<name>.ks), the CA and admin-creds.txt.
#       nodes.conf is the same file as for gen-userdata.sh: <name> <ip> <bootstrap|manager|worker>
#   SWARM_TOKEN=<worker token> SWARM_MANAGER=<address:2377> IMAGE_REF=<oci reference> gen-kickstart.sh day2 <nodes.conf> <output-dir>
#       Day 2: one kickstart file for each node that joins a running cluster with the no-touch join (swarm-join.service).
#       nodes.conf has lines <name> <ip> <manager|worker>. The role manager opens the firewalld services of a manager.
#       The node still joins as a worker. The operator promotes it after the join. The address may be "-" with KS_NETWORK=dhcp.
#
# Settings of the kickstart file (environment):
#   IMAGE_REF            required. OCI reference of the bootc-mke3 image, for example
#                        registry.mirantis.com/bootc-mke3/r9.9-mcr29.9.2-mke3.9.9-bare:<build tag>
#   KS_OSTREE_SOURCE     containers-storage (default) | oci
#                        containers-storage: Anaconda installs IMAGE_REF from the image store of the ISO.
#                        oci: Anaconda installs the image from /run/install/repo/container on the ISO.
#   KS_NETWORK           static (default) | dhcp
#                        static: the node gets the address of nodes.conf. Set KS_PREFIX, KS_GATEWAY and KS_DNS.
#                        dhcp: the node asks DHCP. In an install, the address of nodes.conf must be the address that DHCP gives
#                        (use a reservation), because the endpoint and the certificates use it.
#   KS_PREFIX, KS_GATEWAY, KS_DNS   network prefix length (for example 24), gateway, DNS servers (separated by commas)
#   KS_DOMAIN            domain name that is added to the host name of each node (default: none)
#   KS_FILENAME          name of the kickstart file of each node (default %n.ks). %n is the name of the node.
#                        A name without %n is possible only when the node list has one node, for example KS_FILENAME=ks.cfg.
#   KS_DISK              disk of the node (default sda). The partitioning is for UEFI.
#   KS_ROOT_MB           size of / in MiB (default 20480)
#   KS_SWAP_MB           size of swap in MiB (default 0, no swap)
#   KS_VAR_MB            smallest size of /var in MiB (default 10240). /var takes the rest of the disk.
#   KS_TIMEZONE          time zone (default Etc/UTC)
#   KS_ROOT_PASSWORD_HASH  encrypted root password (for example the output of "openssl passwd -6"). Default: the root account is locked.
#   KS_FINISH            reboot (default) | poweroff. poweroff lets the operator remove the ISOs before the first start.
#   KS_BOOTLOADER_APPEND kernel arguments of the installed system (default "rw")
#   DOCKER_BIP           address of docker0, for example 10.253.0.1/24. Together with DOCKER_POOLS it moves the Docker networks
#   DOCKER_POOLS         default-address-pools of Docker as base/length:size, separated by commas, for example 10.254.0.0/16:24
#                        away from the networks of the clients. MCR uses 172.17.0.0/16 and the next /16 networks.
#                        Both are written to /etc/docker/daemon.json. Default: not set.
#   -c, --config <file>  read settings from a file. Each line is NAME=value. Empty lines and lines that start with # are ignored.
#                        The value can be in single or double quotes. The script does not run the file and does not expand the value.
#                        A variable that is set in the environment keeps its value, so the environment overrides the file.
#                        The file can set every setting of this script, including MKE_URL, IMAGE_REF, ADMIN_PASS and SWARM_TOKEN.
#   FIREWALLD            off (default) | on. The default of gen-userdata.sh is on.
#   DISABLE_SSHD         1 (default) | 0
# The other settings are the settings of gen-userdata.sh (WORKER_CERT, MIN_NODES, ADMIN_PASS and others).
# EXPECTED_NODES and MIN_NODES come from the node list. For a node list with one node, both are 1.
# The image (bootc-mirantis, branch PRODENG-3894 or later) has the scripts and the systemd units.
# WARNING: the kickstart files contain private keys and the MKE admin password. A day-2 file contains the join token.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib-gen.sh
. "$HERE/lib-gen.sh"

die() { echo "ERROR: $*" >&2; exit 1; }

USAGE="usage: MKE_URL=<url> IMAGE_REF=<ref> $0 [-c <settings-file>] <nodes.conf> <output-dir>
       SWARM_TOKEN=<token> SWARM_MANAGER=<address:2377> IMAGE_REF=<ref> $0 [-c <settings-file>] day2 <nodes.conf> <output-dir>"

# The settings that a settings file may set.
SETTINGS=" MKE_URL IMAGE_REF ADMIN_USER ADMIN_PASS REMOTE_PORT CERT_DAYS MKE_FLAGS SWARM_TOKEN SWARM_MANAGER
 KS_OSTREE_SOURCE KS_NETWORK KS_PREFIX KS_GATEWAY KS_DNS KS_DOMAIN KS_FILENAME KS_DISK KS_ROOT_MB KS_SWAP_MB KS_VAR_MB
 KS_TIMEZONE KS_ROOT_PASSWORD_HASH KS_FINISH KS_BOOTLOADER_APPEND DOCKER_BIP DOCKER_POOLS FIREWALLD DISABLE_SSHD
 WORKER_CERT MAX_FETCH JOIN_WINDOW MIN_NODES JOIN_GRACE EXTRA_ALLOW INSTALL_ENV_EXTRA JOIN_ENV_EXTRA "
SETTINGS="${SETTINGS//$'\n'/ }"

# load_settings <file>: read NAME=value lines. A variable that is already set in the environment keeps its value.
# The file is read as text, and the script does not run it. A value ends at the end of the line.
load_settings() {
  local file=$1 line name value n=0 seen=" "
  [ -f "$file" ] || die "the settings file $file does not exist"
  while IFS= read -r line || [ -n "$line" ]; do
    n=$(( n + 1 ))
    line="${line#"${line%%[![:space:]]*}"}"
    case "$line" in ""|"#"*) continue ;; esac
    [[ "$line" =~ ^([A-Z][A-Z0-9_]*)=(.*)$ ]] || die "$file:$n: the line is not NAME=value"
    name="${BASH_REMATCH[1]}"; value="${BASH_REMATCH[2]}"
    case "$SETTINGS" in *" $name "*) ;; *) die "$file:$n: $name is not a setting of this script" ;; esac
    case "$seen" in *" $name "*) die "$file:$n: $name is set twice" ;; esac
    seen="$seen$name "
    if [[ "$value" =~ ^\"(.*)\"$ ]] || [[ "$value" =~ ^\'(.*)\'$ ]]; then value="${BASH_REMATCH[1]}"; fi
    if [ -z "${!name+x}" ]; then printf -v "$name" '%s' "$value"; fi
  done < "$file"
}

settings_file=""
positional=()
while [ $# -gt 0 ]; do
  case "$1" in
    -c|--config) [ $# -ge 2 ] || die "$1 needs a file name"; settings_file="$2"; shift 2 ;;
    *) positional+=("$1"); shift ;;
  esac
done
set -- ${positional[@]+"${positional[@]}"}
[ -z "$settings_file" ] || load_settings "$settings_file"

mode=install
if [ "${1:-}" = day2 ]; then mode=day2; shift; fi

: "${IMAGE_REF:?set IMAGE_REF (the OCI reference of the bootc-mke3 image)}"
KS_OSTREE_SOURCE="${KS_OSTREE_SOURCE:-containers-storage}"
KS_NETWORK="${KS_NETWORK:-static}"
KS_PREFIX="${KS_PREFIX:-}"; KS_GATEWAY="${KS_GATEWAY:-}"; KS_DNS="${KS_DNS:-}"; KS_DOMAIN="${KS_DOMAIN:-}"
KS_FILENAME="${KS_FILENAME:-%n.ks}"
KS_DISK="${KS_DISK:-sda}"
KS_ROOT_MB="${KS_ROOT_MB:-20480}"
KS_SWAP_MB="${KS_SWAP_MB:-0}"
KS_VAR_MB="${KS_VAR_MB:-10240}"
KS_TIMEZONE="${KS_TIMEZONE:-Etc/UTC}"
KS_ROOT_PASSWORD_HASH="${KS_ROOT_PASSWORD_HASH:-}"
KS_FINISH="${KS_FINISH:-reboot}"
FIREWALLD="${FIREWALLD:-off}"
DISABLE_SSHD="${DISABLE_SSHD:-1}"
KS_BOOTLOADER_APPEND="${KS_BOOTLOADER_APPEND:-rw}"
DOCKER_BIP="${DOCKER_BIP:-}"; DOCKER_POOLS="${DOCKER_POOLS:-}"

# ipv4 <text>: succeed when the text is an IPv4 address.
ipv4() {
  local o x
  [[ "$1" =~ ^(0|[1-9][0-9]{0,2})(\.(0|[1-9][0-9]{0,2})){3}$ ]] || return 1
  IFS=. read -ra o <<< "$1"
  for x in "${o[@]}"; do [ "$x" -le 255 ] || return 1; done
}

# prefix_to_netmask <length>: print the netmask of a network prefix length.
prefix_to_netmask() {
  local p=$1 m="" i b
  for i in 1 2 3 4; do
    if [ "$p" -ge 8 ]; then b=255; p=$(( p - 8 ))
    elif [ "$p" -gt 0 ]; then b=$(( 256 - (1 << (8 - p)) )); p=0
    else b=0; fi
    m="$m${m:+.}$b"
  done
  echo "$m"
}

case "$KS_OSTREE_SOURCE" in containers-storage|oci) ;; *) die "KS_OSTREE_SOURCE must be containers-storage or oci" ;; esac
case "$KS_NETWORK" in static|dhcp) ;; *) die "KS_NETWORK must be static or dhcp" ;; esac
case "$KS_FINISH" in poweroff|reboot) ;; *) die "KS_FINISH must be poweroff or reboot" ;; esac
[[ "$IMAGE_REF" =~ ^[A-Za-z0-9._:/@-]+$ ]] || die "IMAGE_REF has characters that an OCI reference does not have"
[[ "$KS_FILENAME" =~ ^[A-Za-z0-9._%-]+$ ]] && [[ "$KS_FILENAME" != .* ]] || die "KS_FILENAME must be a file name (letters, digits, dot, underscore, hyphen and %n), not a path"
case "$KS_FILENAME" in *%*) [[ "${KS_FILENAME//%n/}" != *%* ]] || die "KS_FILENAME can have only the placeholder %n" ;; esac
[[ "$KS_DISK" =~ ^[A-Za-z0-9/_-]+$ ]] || die "KS_DISK is not a valid disk name"
[[ "$KS_TIMEZONE" =~ ^[A-Za-z0-9_/+-]+$ ]] || die "KS_TIMEZONE is not a valid time zone"
[[ "$KS_BOOTLOADER_APPEND" =~ ^[A-Za-z0-9=_.,:/\ -]+$ ]] || die "KS_BOOTLOADER_APPEND has characters that a kernel command line does not need"
[[ "$KS_DOMAIN" =~ ^([A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)*)?$ ]] || die "KS_DOMAIN is not a valid domain name"
[ -z "$KS_ROOT_PASSWORD_HASH" ] || [[ "$KS_ROOT_PASSWORD_HASH" =~ ^\$[0-9a-z]+\$[A-Za-z0-9./\$,=-]+$ ]] || die "KS_ROOT_PASSWORD_HASH is not an encrypted password (use the output of openssl passwd -6)"
gen_check_number KS_ROOT_MB "$KS_ROOT_MB" 2048 10000000 || exit 1
gen_check_number KS_SWAP_MB "$KS_SWAP_MB" 0 10000000 || exit 1
gen_check_number KS_VAR_MB "$KS_VAR_MB" 1024 10000000 || exit 1
if [ "$KS_NETWORK" = static ]; then
  [ -n "$KS_PREFIX" ] && [ -n "$KS_GATEWAY" ] && [ -n "$KS_DNS" ] || die "KS_NETWORK=static needs KS_PREFIX, KS_GATEWAY and KS_DNS. Use KS_NETWORK=dhcp for a DHCP network."
  gen_check_number KS_PREFIX "$KS_PREFIX" 8 30 || exit 1
  ipv4 "$KS_GATEWAY" || die "KS_GATEWAY is not an IPv4 address"
  IFS=, read -ra dns_list <<< "$KS_DNS"
  for d in "${dns_list[@]}"; do ipv4 "$d" || die "KS_DNS has '$d', which is not an IPv4 address"; done
  NETMASK="$(prefix_to_netmask "$KS_PREFIX")"
fi

# docker_daemon_json: print /etc/docker/daemon.json for DOCKER_BIP and DOCKER_POOLS. Print nothing when both are empty.
docker_daemon_json() {
  local items=() pool base size
  [ -n "$DOCKER_BIP" ] || [ -n "$DOCKER_POOLS" ] || return 0
  if [ -n "$DOCKER_BIP" ]; then
    if [[ ! "$DOCKER_BIP" =~ ^[0-9.]+/[0-9]+$ ]] || ! ipv4 "${DOCKER_BIP%/*}"; then
      die "DOCKER_BIP must be an address with a prefix length, for example 10.253.0.1/24"
    fi
    items+=("  \"bip\": \"$DOCKER_BIP\"")
  fi
  if [ -n "$DOCKER_POOLS" ]; then
    local joined=""
    IFS=, read -ra pool_list <<< "$DOCKER_POOLS"
    for pool in "${pool_list[@]}"; do
      base="${pool%%:*}"; size="${pool#*:}"
      if [[ "$pool" != *:* ]] || [[ ! "$base" =~ ^[0-9.]+/[0-9]+$ ]] || ! ipv4 "${base%/*}" || [[ ! "$size" =~ ^[0-9]+$ ]]; then
        die "DOCKER_POOLS must be base/length:size, for example 10.254.0.0/16:24 (got '$pool')"
      fi
      joined="${joined:+$joined, }{\"base\": \"$base\", \"size\": $size}"
    done
    items+=("  \"default-address-pools\": [$joined]")
  fi
  local out="{" i
  for i in "${!items[@]}"; do out="$out"$'\n'"${items[$i]}"; [ "$i" -eq $(( ${#items[@]} - 1 )) ] || out="$out,"; done
  printf '%s\n}\n' "$out"
}

# put <path> <mode>: print the lines that write a file in the %post section. The content comes on stdin.
# The content is in a heredoc with a quoted delimiter, so the shell of the %post section changes nothing in it.
put() {
  local content
  content="$(cat)"
  case $'\n'"$content"$'\n' in *$'\nMKE3_EOF\n'*) die "the content of $1 has a line MKE3_EOF" ;; esac
  printf "put_file %s %s <<'MKE3_EOF'\n" "$1" "$2"
  [ -z "$content" ] || printf '%s\n' "$content"
  echo "MKE3_EOF"
}

# emit_kickstart <name> <address> <role> <payload function>: print the kickstart file of one node.
# The payload function prints the commands of the second %post section.
emit_kickstart() {
  local name=$1 ip=$2 role=$3 payload=$4 host="$1${KS_DOMAIN:+.$KS_DOMAIN}"
  cat <<EOF
# Kickstart file of the node $name ($role), generated by gen-kickstart.sh.
# The file contains secrets (private keys, the MKE admin password or the join token). Do not commit it. Do not share it.

### Basic configuration
lang en_US.UTF-8
keyboard us
timezone $KS_TIMEZONE --utc
EOF
  if [ -n "$KS_ROOT_PASSWORD_HASH" ]; then echo "rootpw --iscrypted $KS_ROOT_PASSWORD_HASH"; else echo "rootpw --lock"; fi
  cat <<EOF
text
$KS_FINISH

### Partitioning (UEFI, one disk)
zerombr
clearpart --all --initlabel --drives=$KS_DISK
part /boot/efi --fstype=efi --size=600
part /boot --fstype=xfs --size=1024
part pv.01 --fstype=lvmpv --ondisk=$KS_DISK --size=1 --grow
volgroup vgroot pv.01
logvol / --vgname=vgroot --name=root --fstype=xfs --size=$KS_ROOT_MB
EOF
  [ "$KS_SWAP_MB" -eq 0 ] || echo "logvol swap --vgname=vgroot --name=swap --fstype=swap --size=$KS_SWAP_MB"
  cat <<EOF
logvol /var --vgname=vgroot --name=var --fstype=xfs --size=$KS_VAR_MB --grow
bootloader --append="$KS_BOOTLOADER_APPEND"

### Network and security
EOF
  if [ "$KS_NETWORK" = static ]; then
    echo "network --device=link --bootproto=static --ip=$ip --netmask=$NETMASK --gateway=$KS_GATEWAY --nameserver=$KS_DNS --hostname=$host --activate --onboot=yes"
  else
    echo "network --device=link --bootproto=dhcp --hostname=$host --activate --onboot=yes"
  fi
  echo "firewall --use-system-defaults"
  echo
  echo "### Payload: the bootc-mke3 image"
  if [ "$KS_OSTREE_SOURCE" = oci ]; then
    echo "ostreecontainer --url=/run/install/repo/container --transport=oci --no-signature-verification"
  else
    echo "ostreecontainer --url=$IMAGE_REF --transport=containers-storage --no-signature-verification"
  fi
  cat <<EOF

### Make the installed system update from the registry, not from the ISO
%post --erroronfail
bootc switch --mutate-in-place --transport registry $IMAGE_REF
%end

### Input of the SSH-free install, firewalld and sshd
%post --erroronfail --log=/root/mke3-no-ssh-post.log
set -eu
umask 077
# put_file <path> <mode>: write stdin to the file. The owner is root.
put_file() {
  install -d -m 0755 "\$(dirname "\$1")"
  cat > "\$1"
  chown root:root "\$1"
  chmod "\$2" "\$1"
}
EOF
  "$payload" "$role" "$name"
  cat <<'EOF'
%end

%post
if [ -c /dev/ttyS0 ]; then
    echo "Install finished" > /dev/ttyS0 || true
fi
%end
EOF
}

# post_common <role>: the commands of the %post section for firewalld, sshd and Docker.
# The install chroot has no running systemd, so the restart of firewalld is left out. firewalld starts at the first boot.
post_common() {
  if [ "$FIREWALLD" = on ]; then
    gen_firewall_cmds "$1" | grep -v '^systemctl restart '
  else
    echo "systemctl disable firewalld"
  fi
  [ "$DISABLE_SSHD" = 0 ] || echo "systemctl mask sshd.service sshd.socket"
  local daemon_json; daemon_json="$(docker_daemon_json)"
  if [ -n "$daemon_json" ]; then printf '%s\n' "$daemon_json" | put /etc/docker/daemon.json 0644; fi
}

# post_install <role> <name>: the files and the commands of a node of an install.
post_install() {
  local i path mode src idx=-1
  for i in "${!names[@]}"; do [ "${names[$i]}" = "$2" ] && idx=$i; done
  while read -r path mode src; do
    put "$path" "$mode" < "$src"
  done < <(gen_node_files "$idx")
  post_common "$1"
}

# post_day2 <role> <name>: the join input and the commands of a node that joins a running cluster.
# The node reads /etc/mke3/swarm-join.env at its first start and removes the file after the join.
post_day2() {
  printf 'SWARM_TOKEN=%s\nSWARM_MANAGER=%s\n' "$SWARM_TOKEN" "$SWARM_MANAGER" | put /etc/mke3/swarm-join.env 0600
  post_common "$1"
}

docker_daemon_json > /dev/null
if [ "$mode" = install ]; then
  gen_init "$USAGE" "${1:-}" "${2:-}"
  gen_prepare
  trap 'rm -rf "$WORK"' EXIT
  payload=post_install
else
  NODES_CONF="${1:?$USAGE}"
  OUT="${2:?$USAGE}"
  : "${SWARM_TOKEN:?set SWARM_TOKEN (the worker join token of the running cluster)}"
  : "${SWARM_MANAGER:?set SWARM_MANAGER (<address of a manager>:2377)}"
  [[ "$SWARM_TOKEN" =~ ^SWMTKN-1-[A-Za-z0-9-]+$ ]] || die "SWARM_TOKEN is not a swarm join token (SWMTKN-1-...)"
  [[ "$SWARM_MANAGER" =~ ^[A-Za-z0-9.-]+:[0-9]{1,5}$ ]] || die "SWARM_MANAGER must be <address>:<port>, for example 10.0.0.10:2377"
  case "$FIREWALLD" in on|off) ;; *) die "FIREWALLD must be on or off" ;; esac
  case "$DISABLE_SSHD" in 0|1) ;; *) die "DISABLE_SSHD must be 0 or 1" ;; esac
  umask 077
  gen_parse_nodes day2
  if [ "$KS_NETWORK" = static ]; then
    for i in "${!names[@]}"; do [ "${ips[$i]}" != - ] || die "KS_NETWORK=static needs an address for ${names[$i]}. Use KS_NETWORK=dhcp for a node without an address."; done
  fi
  mkdir -p "$OUT"
  payload=post_day2
fi

if [[ "$KS_FILENAME" != *%n* ]] && [ "${#names[@]}" -gt 1 ]; then
  die "KS_FILENAME=$KS_FILENAME has no %n, but the node list has ${#names[@]} nodes. Add %n to the name, so that each node gets its own file."
fi
for i in "${!names[@]}"; do
  file="${KS_FILENAME//%n/${names[$i]}}"
  # The output directory also has the CA directory and the admin credentials file.
  case "$file" in ca|admin-creds.txt) die "the kickstart file name '$file' of ${names[$i]} is used by the generator for another file. Use another KS_FILENAME." ;; esac
  f="$OUT/$file"
  emit_kickstart "${names[$i]}" "${ips[$i]}" "${roles[$i]}" "$payload" > "$f"
  echo "wrote $f"
done
[ "$mode" = day2 ] || gen_write_admin_creds
