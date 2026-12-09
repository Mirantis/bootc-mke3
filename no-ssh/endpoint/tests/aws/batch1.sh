#!/usr/bin/env bash
# AWS batch 1: faults of the install on a real image. Each scenario runs its own cluster (1 bootstrap node, 2 workers).
#   B1  the bootstrap node reboots in the join window, then reboots again after the install
#   B2  the bootstrap node reboots in the middle of the MKE install
#   W2  a worker stops after it joined (MIN_NODES=2)
#   W8  a worker is already in another swarm
#   N1  port 2377 is blocked for one worker (the endpoint port is open)
#   S1  the client certificates of two workers are swapped
#   D2  day 2: a worker joins after the install with the no-touch join. The token of before the rotation must fail. Port 2378 is probed from inside the VPC.
#   X1  a stolen token: a node joins the swarm with the worker token and not through the endpoint. The controller must stop (exit 65) and rotate the token.
#   P1  baseline with firewalld on and sshd masked. A test unit prints the state of each node. Then all nodes reboot.
# Usage: AMI=ami-... batch1.sh [scenario names...]      (default: all)
# The script delivers the current scripts and units in the user-data (override-userdata.py), so the AMI needs no rebuild.
# With IMAGE_HAS_SCRIPTS=1 the AMI has the current scripts and units, and the user-data holds only the input files.
# It leaves the instances running. Run teardown.sh afterwards.
set -uo pipefail
export AWS_DEFAULT_REGION="${AWS_DEFAULT_REGION:-us-east-2}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
EP="$HERE/../.."
UNITS_DIR="${UNITS_DIR:-$EP/../../../build-join-endpoint/bootc/mke3/static}"
AMI="${AMI:?set AMI}"
OUT="${OUT:-$HERE/out}"
VPC=vpc-0d448a218451dceff; SUBNET=subnet-04d0e9c4008a3e372
MYIP="$(curl -s -m 5 https://checkip.amazonaws.com)"
TAG=PRODENG-3891-poc
mkdir -p "$OUT"; chmod 700 "$OUT"

log() { echo "$(date -u +%T) $*"; }

mk_sg() { # name -> group id
  local id
  id=$(aws ec2 create-security-group --group-name "poc-b1-$1-$$" --description "PRODENG-3894 batch1 $1" --vpc-id $VPC \
    --tag-specifications "ResourceType=security-group,Tags=[{Key=Name,Value=poc-b1-$1},{Key=Owner,Value=rkuzmin},{Key=Purpose,Value=$TAG}]" --query GroupId --output text)
  aws ec2 authorize-security-group-ingress --group-id "$id" --ip-permissions \
    "IpProtocol=-1,UserIdGroupPairs=[{GroupId=$id}]" "IpProtocol=tcp,FromPort=443,ToPort=443,IpRanges=[{CidrIp=$MYIP/32}]" >/dev/null
  echo "$id"
}

launch() { # S name type ip sg userdata-file
  local id
  id=$(aws ec2 run-instances --image-id "$AMI" --instance-type "$3" --subnet-id $SUBNET --private-ip-address "$4" --security-group-ids "$5" \
    --user-data "fileb://$6" --block-device-mappings 'DeviceName=/dev/sda1,Ebs={VolumeSize=100,VolumeType=gp3}' \
    --tag-specifications "ResourceType=instance,Tags=[{Key=Name,Value=poc-$1-$2},{Key=Owner,Value=rkuzmin},{Key=Purpose,Value=$TAG},{Key=Scenario,Value=$1}]" \
    --query 'Instances[0].InstanceId' --output text)
  echo "$2=$id" >> "$OUT/$1/ids"; echo "$id"
}
iid() { grep "^$2=" "$OUT/$1/ids" | tail -1 | cut -d= -f2; }

# console <S> <name>: append the new console lines to out/S/<name>.log and print the file
console() {
  local id; id=$(iid "$1" "$2")
  aws ec2 get-console-output --instance-id "$id" --latest --output text 2>/dev/null \
    | grep -aE 'endpoint-install:|endpoint-join:|swarm-join:|CRASH|mke3-' | sed 's/^\[ *\([0-9.]*\)\] *[a-z0-9-]*\[[0-9]*\]: /\1 /' >> "$OUT/$1/$2.raw"
  awk '!s[$0]++' "$OUT/$1/$2.raw" > "$OUT/$1/$2.log"; cat "$OUT/$1/$2.log"
}
# wait_for_log <S> <name> <regex> <timeout>
wait_for_log() {
  local end=$(( $(date +%s) + $4 )) out
  while [ "$(date +%s)" -lt "$end" ]; do
    out=$(console "$1" "$2"); grep -aEq "$3" <<< "$out" && return 0
    sleep 20
  done
  return 1
}
sleep_until() { while [ $(( $(date +%s) - T0 )) -lt "$1" ]; do sleep 5; done; }

# gen <S> <env settings...>: nodes.conf for the scenario and the user-data (IMAGE_UNITS=1 + override)
gen() {
  local s=$1; shift
  mkdir -p "$OUT/$s"; : > "$OUT/$s/ids"
  printf 'boot 172.31.%s.10 bootstrap\nw1 172.31.%s.11 worker\nw2 172.31.%s.12 worker\n' "$s" "$s" "$s" > "$OUT/$s/nodes.conf"
  env IMAGE_UNITS=1 MKE_URL="172.31.$s.10" "$@" "$EP/gen-userdata.sh" "$OUT/$s/nodes.conf" "$OUT/$s" >/dev/null || return 1
}
override() { # S [extra bootcmd args]
  local s=$1; shift
  "$HERE/override-userdata.py" "$UNITS_DIR" "$EP/files" "$OUT/$s/boot.cloud-config.yaml" "$OUT/$s/w1.cloud-config.yaml" "$OUT/$s/w2.cloud-config.yaml" "$@" ${IMAGE_HAS_SCRIPTS:+--image} >/dev/null
  # EC2 accepts 16 KB of user-data. cloud-init reads gzip user-data, so compress a file that is too large.
  local f; for f in boot w1 w2; do
    if [ "$(wc -c < "$OUT/$s/$f.cloud-config.yaml")" -ge 15000 ]; then
      gzip -9 -n -c "$OUT/$s/$f.cloud-config.yaml" > "$OUT/$s/$f.gz" && mv "$OUT/$s/$f.gz" "$OUT/$s/$f.cloud-config.yaml"
    fi
    [ "$(wc -c < "$OUT/$s/$f.cloud-config.yaml")" -lt 16000 ] || { echo "user-data of $s/$f is too large"; return 1; }
  done
}

# final_check <S> <label>: MKE state through the API
final_check() {
  local ip tok creds admin_user admin_pass
  ip=$(aws ec2 describe-instances --instance-ids "$(iid "$1" boot)" --query 'Reservations[0].Instances[0].PublicIpAddress' --output text)
  # shellcheck disable=SC1090
  . "$OUT/$1/admin-creds.txt"   # sets admin_user and admin_pass
  tok=$(curl -sk -m 15 "https://$ip/auth/login" -d "{\"username\":\"$admin_user\",\"password\":\"$admin_pass\"}" | jq -r .auth_token 2>/dev/null)
  {
    echo "== $2: /_ping $(curl -sk -m 8 "https://$ip/_ping")"
    curl -sk -m 15 -H "Authorization: Bearer $tok" "https://$ip/nodes" | jq -r '.[] | [.Status.Addr,.Spec.Role,.Status.State,.ManagerStatus.Reachability // "-"] | @tsv' 2>/dev/null | sort
  } | tee -a "$OUT/$1/result.txt"
  creds=$?; return $creds
}
report() {
  echo; echo "######## $1 ########"
  grep -v 'missing:\|mke3-postcheck\|mke3-leak' "$OUT/$1/boot.log" 2>/dev/null | tail -n "${2:-25}"
  local w; for w in w1 w2; do echo "-- $w"; grep -v 'mke3-postcheck' "$OUT/$1/$w.log" 2>/dev/null | tail -n 6; done
  for w in boot w1 w2 w3 w4; do grep -h 'mke3-postcheck' "$OUT/$1/$w.log" 2>/dev/null | sed "s/^/[$w] /"; done
  cat "$OUT/$1/result.txt" 2>/dev/null
}

reboot_instance() { aws ec2 reboot-instances --instance-ids "$(iid "$1" "$2")"; log "$1: rebooted $2"; }

scenario_B1() {
  local s=1 sg; sg=$(mk_sg B1); gen $s MIN_NODES=3 JOIN_GRACE=300 JOIN_WINDOW=2400 || return 1; override $s || return 1
  T0=$(date +%s); launch $s boot m6a.2xlarge 172.31.$s.10 "$sg" "$OUT/$s/boot.cloud-config.yaml" >/dev/null; launch $s w1 c6a.xlarge 172.31.$s.11 "$sg" "$OUT/$s/w1.cloud-config.yaml" >/dev/null
  log "B1: boot and w1 launched"
  sleep_until 420; console $s boot >/dev/null; reboot_instance $s boot
  sleep_until 600; launch $s w2 c6a.xlarge 172.31.$s.12 "$sg" "$OUT/$s/w2.cloud-config.yaml" >/dev/null; log "B1: w2 launched"
  wait_for_log $s boot 'endpoint-install: (done|ERROR)' 1500; console $s w1 >/dev/null; console $s w2 >/dev/null
  final_check $s "after the install"
  reboot_instance $s boot; sleep 300; final_check $s "after a second reboot of the bootstrap node"
  console $s boot >/dev/null
}
scenario_B2() {
  local s=2 sg; sg=$(mk_sg B2); gen $s MIN_NODES=3 JOIN_GRACE=300 JOIN_WINDOW=2400 INSTALL_ENV_EXTRA=PING_TIMEOUT=300 || return 1; override $s || return 1
  T0=$(date +%s); for n in boot:m6a.2xlarge:10 w1:c6a.xlarge:11 w2:c6a.xlarge:12; do IFS=: read -r name type h <<< "$n"; launch $s "$name" "$type" 172.31.$s.$h "$sg" "$OUT/$s/$name.cloud-config.yaml" >/dev/null; done
  log "B2: launched"
  if wait_for_log $s boot 'endpoint-install: MKE install' 900; then sleep 70; reboot_instance $s boot; else log "B2: MKE install line not seen"; fi
  wait_for_log $s boot 'endpoint-install: (done|ERROR)' 1500; console $s w1 >/dev/null; console $s w2 >/dev/null
  sleep 120; console $s boot >/dev/null; final_check $s "final"
}
scenario_W2() {
  # w2 joins first and stops. w1 starts when w2 stops. The controller must not wait for the worker that is down.
  # JOIN_GRACE is long, so that the controller still waits when w2 stops and when w1 joins.
  # W2_STOP (seconds after the launch) must be later than the time that w2 needs to join. Set W2_STOP=420 and W2_GRACE=420 on a slow AMI.
  local s=3 sg; sg=$(mk_sg W2); gen $s MIN_NODES=2 JOIN_GRACE="${W2_GRACE:-300}" JOIN_WINDOW=2400 || return 1; override $s || return 1
  T0=$(date +%s); launch $s boot m6a.2xlarge 172.31.$s.10 "$sg" "$OUT/$s/boot.cloud-config.yaml" >/dev/null; launch $s w2 c6a.xlarge 172.31.$s.12 "$sg" "$OUT/$s/w2.cloud-config.yaml" >/dev/null
  log "W2: boot and w2 launched"
  sleep_until "${W2_STOP:-270}"; aws ec2 stop-instances --instance-ids "$(iid $s w2)" >/dev/null; log "W2: w2 stopped"
  launch $s w1 c6a.xlarge 172.31.$s.11 "$sg" "$OUT/$s/w1.cloud-config.yaml" >/dev/null; log "W2: w1 launched"
  wait_for_log $s boot 'endpoint-install: (done|ERROR)' 1800; console $s w1 >/dev/null; console $s w2 >/dev/null
  sleep 60; final_check $s "final"
}
scenario_W8() {
  local s=4 sg script b64; sg=$(mk_sg W8); gen $s MIN_NODES=2 JOIN_GRACE=120 JOIN_WINDOW=2400 || return 1
  script=$(printf '#!/bin/bash\nfor i in $(seq 1 90); do docker info >/dev/null 2>&1 && break; sleep 2; done\ndocker swarm init --advertise-addr 172.31.%s.12 >/dev/null 2>&1 || true\n' "$s")
  b64=$(printf '%s\n' "$script" | base64 | tr -d '\n')
  override $s "--extra-bootcmd=w2::mkdir -p /etc/systemd/system/mke3-endpoint-join.service.d /etc/mke3 && echo $b64 | base64 -d > /etc/mke3/other-swarm.sh && printf '[Service]\\nExecStartPre=/bin/bash /etc/mke3/other-swarm.sh\\n' > /etc/systemd/system/mke3-endpoint-join.service.d/10-other.conf" || return 1
  T0=$(date +%s); for n in boot:m6a.2xlarge:10 w1:c6a.xlarge:11 w2:c6a.xlarge:12; do IFS=: read -r name type h <<< "$n"; launch $s "$name" "$type" 172.31.$s.$h "$sg" "$OUT/$s/$name.cloud-config.yaml" >/dev/null; done
  log "W8: launched"
  wait_for_log $s boot 'endpoint-install: (done|ERROR)' 1500; console $s w1 >/dev/null; console $s w2 >/dev/null
  sleep 60; console $s w2 >/dev/null; final_check $s "final"
}
scenario_N1() {
  local s=5 sg sgw; sg=$(mk_sg N1-main); sgw=$(mk_sg N1-w2)
  # w2 may reach everything on the bootstrap node except 2377/tcp. Everyone may reach w2.
  aws ec2 authorize-security-group-ingress --group-id "$sg" --ip-permissions \
    "IpProtocol=tcp,FromPort=0,ToPort=2376,UserIdGroupPairs=[{GroupId=$sgw}]" "IpProtocol=tcp,FromPort=2378,ToPort=65535,UserIdGroupPairs=[{GroupId=$sgw}]" \
    "IpProtocol=udp,FromPort=0,ToPort=65535,UserIdGroupPairs=[{GroupId=$sgw}]" >/dev/null
  aws ec2 authorize-security-group-ingress --group-id "$sgw" --ip-permissions "IpProtocol=-1,UserIdGroupPairs=[{GroupId=$sg}]" >/dev/null
  gen $s MIN_NODES=2 JOIN_GRACE=120 JOIN_WINDOW=2400 JOIN_ENV_EXTRA=$'JOIN_RETRIES=6\nJOIN_INTERVAL=5' || return 1; override $s || return 1
  T0=$(date +%s); launch $s boot m6a.2xlarge 172.31.$s.10 "$sg" "$OUT/$s/boot.cloud-config.yaml" >/dev/null; launch $s w1 c6a.xlarge 172.31.$s.11 "$sg" "$OUT/$s/w1.cloud-config.yaml" >/dev/null
  launch $s w2 c6a.xlarge 172.31.$s.12 "$sgw" "$OUT/$s/w2.cloud-config.yaml" >/dev/null
  log "N1: launched"
  wait_for_log $s boot 'endpoint-install: (done|ERROR)' 1500; console $s w1 >/dev/null; console $s w2 >/dev/null
  sleep 240; console $s w2 >/dev/null; final_check $s "final"
}

scenario_S1() {
  # The client certificates of w1 and w2 are swapped. The endpoint checks the source address, so it must refuse both.
  local s=6 sg; sg=$(mk_sg S1); gen $s MIN_NODES=1 JOIN_GRACE=120 JOIN_WINDOW=2400 || return 1
  python3 - "$OUT/$s" <<'PY'
import sys, yaml, base64
d = sys.argv[1]
y1 = yaml.safe_load(open(d + '/w1.cloud-config.yaml')); y2 = yaml.safe_load(open(d + '/w2.cloud-config.yaml'))
for name in ('/etc/mke3/join-client/tls/client-cert.pem', '/etc/mke3/join-client/tls/client-key.pem'):
    a = [w for w in y1['write_files'] if w['path'] == name][0]; b = [w for w in y2['write_files'] if w['path'] == name][0]
    a['content'], b['content'] = b['content'], a['content']
open(d + '/w1.cloud-config.yaml', 'w').write('#cloud-config\n' + yaml.safe_dump(y1, width=10**9))
open(d + '/w2.cloud-config.yaml', 'w').write('#cloud-config\n' + yaml.safe_dump(y2, width=10**9))
PY
  override $s || return 1
  T0=$(date +%s); for n in boot:m6a.2xlarge:10 w1:c6a.xlarge:11 w2:c6a.xlarge:12; do IFS=: read -r name type h <<< "$n"; launch $s "$name" "$type" 172.31.$s.$h "$sg" "$OUT/$s/$name.cloud-config.yaml" >/dev/null; done
  log "S1: launched"
  wait_for_log $s boot 'endpoint-install: (done|ERROR)' 1500; console $s w1 >/dev/null; console $s w2 >/dev/null
  sleep 30; console $s w1 >/dev/null; final_check $s "final"
}


# mk_day2 <S> <name> <token> <manager ip> <host:port probes> <postcheck wait in 10 s steps>: user-data of a node for the no-touch join (swarm-join.service)
mk_day2() {
  python3 - "$OUT/$1/$2.cloud-config.yaml" "$3" "$4" <<'PY'
import sys, yaml
path, token, mgr = sys.argv[1:4]
y = {'write_files': [{'path': '/run/mke3/swarm-join.env', 'permissions': '0600', 'owner': 'root:root',
                      'content': 'SWARM_TOKEN=%s\nSWARM_MANAGER=%s:2377\n' % (token, mgr)}],
     'bootcmd': ['firewall-offline-cmd --zone=trusted --add-interface=lo',
                 'firewall-offline-cmd --zone=public --add-service=mke_worker_internal',
                 'firewall-offline-cmd --zone=trusted --add-service=mke_worker_self',
                 'systemctl enable firewalld', 'systemctl restart firewalld'],
     'runcmd': ['systemctl mask --now sshd.service sshd.socket']}
open(path, 'w').write('#cloud-config\n' + yaml.safe_dump(y, width=10**9))
PY
  "$HERE/override-userdata.py" "$UNITS_DIR" "$EP/files" "$OUT/$1/$2.cloud-config.yaml" "--postcheck-env=$2::PROBES=\"$5\";POSTCHECK_WAIT=$6" --image >/dev/null
}
# worker_token <S>: the current worker token from the MKE API (the operator needs no SSH)
worker_token() {
  local ip tok admin_user admin_pass
  ip=$(aws ec2 describe-instances --instance-ids "$(iid "$1" boot)" --query 'Reservations[0].Instances[0].PublicIpAddress' --output text)
  # shellcheck disable=SC1090
  . "$OUT/$1/admin-creds.txt"
  tok=$(curl -sk -m 15 "https://$ip/auth/login" -d "{\"username\":\"$admin_user\",\"password\":\"$admin_pass\"}" | jq -r .auth_token 2>/dev/null)
  curl -sk -m 15 -H "Authorization: Bearer $tok" "https://$ip/swarm" | jq -r '.JoinTokens.Worker // empty' 2>/dev/null
}
# stolen_token <S>: the token that the leak unit printed to the console of the bootstrap node
stolen_token() { grep -ao 'SWMTKN-1-[A-Za-z0-9-]*' "$OUT/$1/boot.raw" | head -n 1; }

scenario_P1() {
  # The default user-data: firewalld on, sshd masked. The test unit prints the state of each node after the install and after a reboot of all nodes.
  local s=7 sg n name type h; sg=$(mk_sg P1); gen $s MIN_NODES=3 JOIN_GRACE=300 JOIN_WINDOW=2400 || return 1; override $s || return 1
  T0=$(date +%s); for n in boot:m6a.2xlarge:10 w1:c6a.xlarge:11 w2:c6a.xlarge:12; do IFS=: read -r name type h <<< "$n"; launch $s "$name" "$type" 172.31.$s.$h "$sg" "$OUT/$s/$name.cloud-config.yaml" >/dev/null; done
  log "P1: launched"
  wait_for_log $s boot 'endpoint-install: (done|ERROR)' 1500
  for n in boot w1 w2; do wait_for_log $s $n 'mke3-postcheck: end' 400 || log "P1: no postcheck output of $n"; done
  final_check $s "after the install"
  for n in boot w1 w2; do reboot_instance $s $n; done
  sleep 480; for n in boot w1 w2; do console $s $n >/dev/null; done
  final_check $s "after a reboot of all nodes"
}

scenario_D2() {
  local s=8 sg old new; sg=$(mk_sg D2); gen $s MIN_NODES=3 JOIN_GRACE=300 JOIN_WINDOW=2400 || return 1; override $s --leak-token || return 1
  T0=$(date +%s); for n in boot:m6a.2xlarge:10 w1:c6a.xlarge:11 w2:c6a.xlarge:12; do IFS=: read -r name type h <<< "$n"; launch $s "$name" "$type" 172.31.$s.$h "$sg" "$OUT/$s/$name.cloud-config.yaml" >/dev/null; done
  log "D2: launched"
  wait_for_log $s boot 'mke3-leak: TOKEN' 900 || { log "D2: no token line"; return 1; }
  old=$(stolen_token $s)
  wait_for_log $s boot 'endpoint-install: (done|ERROR)' 1500; console $s w1 >/dev/null; console $s w2 >/dev/null
  final_check $s "after the install"
  new=$(worker_token $s)
  [ -n "$new" ] || { log "D2: could not read the worker token from the MKE API"; return 1; }
  [ "$new" != "$old" ] || log "D2: ERROR the token did not change"
  log "D2: the new token has $(printf %s "$new" | wc -c) characters"
  mk_day2 $s w3 "$old" 172.31.$s.10 "172.31.$s.10:2378 172.31.$s.10:2377" 9 || return 1
  mk_day2 $s w4 "$new" 172.31.$s.10 "172.31.$s.10:2378 172.31.$s.10:2377" 36 || return 1
  launch $s w3 c6a.xlarge 172.31.$s.13 "$sg" "$OUT/$s/w3.cloud-config.yaml" >/dev/null; launch $s w4 c6a.xlarge 172.31.$s.14 "$sg" "$OUT/$s/w4.cloud-config.yaml" >/dev/null
  log "D2: day-2 nodes launched (w3 with the old token, w4 with the new token)"
  for n in w3 w4; do wait_for_log $s $n 'mke3-postcheck: end' 900 || log "D2: no postcheck output of $n"; done
  sleep 60; final_check $s "after the day-2 joins"
}
scenario_X1() {
  local s=9 sg stolen; sg=$(mk_sg X1); gen $s MIN_NODES=3 JOIN_GRACE=600 JOIN_WINDOW=2400 || return 1; override $s --leak-token --postcheck-env=boot::POSTCHECK_WAIT=30 || return 1
  T0=$(date +%s); launch $s boot m6a.2xlarge 172.31.$s.10 "$sg" "$OUT/$s/boot.cloud-config.yaml" >/dev/null; launch $s w1 c6a.xlarge 172.31.$s.11 "$sg" "$OUT/$s/w1.cloud-config.yaml" >/dev/null
  log "X1: boot and w1 launched (w2 never starts)"
  wait_for_log $s boot 'mke3-leak: TOKEN' 900 || { log "X1: no token line"; return 1; }
  stolen=$(stolen_token $s)
  mk_day2 $s w3 "$stolen" 172.31.$s.10 "" 9 || return 1
  launch $s w3 c6a.xlarge 172.31.$s.13 "$sg" "$OUT/$s/w3.cloud-config.yaml" >/dev/null; log "X1: w3 launched with the stolen token"
  wait_for_log $s boot 'endpoint-install: ERROR' 900 || log "X1: the controller did not stop"
  sleep 20; console $s boot >/dev/null
  mk_day2 $s w4 "$stolen" 172.31.$s.10 "172.31.$s.10:2377" 9 || return 1
  launch $s w4 c6a.xlarge 172.31.$s.14 "$sg" "$OUT/$s/w4.cloud-config.yaml" >/dev/null; log "X1: w4 launched with the same token after the stop"
  for n in w4 boot; do wait_for_log $s $n 'mke3-postcheck: end' 900 || log "X1: no postcheck output of $n"; done
  console $s w1 >/dev/null; console $s w3 >/dev/null
}

main() {
  local want="${*:-B1 B2 W2 W8 N1 S1 P1}" sc
  local old; old=$(aws ec2 describe-instances --filters "Name=tag:Purpose,Values=$TAG" Name=instance-state-name,Values=pending,running,stopping,stopped --query 'Reservations[].Instances[].InstanceId' --output text)
  [ -z "$old" ] || { echo "ERROR: instances of an earlier run exist ($old). Run teardown.sh first."; exit 1; }
  for sc in $want; do
    mkdir -p "$OUT"
    ( "scenario_$sc" ) > "$OUT/run-$sc.log" 2>&1 &
  done
  wait
  for sc in $want; do
    case $sc in B1) s=1;; B2) s=2;; W2) s=3;; W8) s=4;; N1) s=5;; S1) s=6;; P1) s=7;; D2) s=8;; X1) s=9;; esac
    report $s
  done
}
# Run main only when the file is executed. A test can source the file and call single functions.
if [ "${BASH_SOURCE[0]}" = "$0" ]; then main "$@"; fi
