#!/bin/bash
# Test only. The harness (override-userdata.py) puts this script on each node.
# It waits until the node has finished the install. Then it prints the state of the node to the console.
# It prints names and states. It never prints the content of a file.
p() { echo "mke3-postcheck: $*"; }
# Optional settings: POSTCHECK_WAIT (loops of 10 s), PROBES (host:port list). A day-2 node has this file.
[ -f /etc/mke3/postcheck.env ] && . /etc/mke3/postcheck.env
for _ in $(seq 1 "${POSTCHECK_WAIT:-360}"); do
  if [ -f /var/lib/mke3/install-done ] || [ -f /var/lib/mke3/endpoint-joined ] || [ -f /var/lib/mke3/joined ]; then break; fi
  sleep 10
done
sleep "${POSTCHECK_DELAY:-90}"
role=worker; [ -f /var/lib/mke3/install-done ] && role=bootstrap; [ -f /var/lib/mke3/joined ] && role=day2
p "boot $(cut -c1-8 /proc/sys/kernel/random/boot_id) $(hostname) role=$role"
p "firewalld state=$(firewall-cmd --state 2>&1 | head -n 1) enabled=$(systemctl is-enabled firewalld 2>&1)"
p "firewalld public: $(firewall-cmd --zone=public --list-services 2>&1) | trusted: $(firewall-cmd --zone=trusted --list-services 2>&1)"
p "sshd service=$(systemctl is-enabled sshd.service 2>&1)/$(systemctl is-active sshd.service 2>&1) socket=$(systemctl is-enabled sshd.socket 2>&1)/$(systemctl is-active sshd.socket 2>&1)"
p "listening tcp ports: $(ss -ltnH | awk '{n=split($4,a,":"); print a[n]}' | sort -un | tr '\n' ' ')"
p "endpoint unit=$(systemctl is-active mke3-join-api.service 2>&1) listening-on-2378=$(ss -ltnH | grep -c ':2378 ')"
# The keys are in the user-data as gzip and base64 text. A search for "PRIVATE KEY" cannot find them.
# The paths of the write_files items are plain text. A copy of the user-data that names a key file holds that key.
for f in $(find /var/lib/cloud /run/cloud-init -maxdepth 3 -type f 2>/dev/null | grep -E 'user-data|cloud-config|scripts/'); do
  p "cloud-init file $f mode=$(stat -c %a "$f") size=$(stat -c %s "$f") names-server-key=$(grep -c 'join/server-key.pem' "$f") names-client-key=$(grep -c 'join-client/tls/client-key.pem' "$f") names-install-env=$(grep -c 'install/install.env' "$f") names-swarm-token=$(grep -c 'swarm-join.env' "$f")"
done
for f in /etc/mke3/join/server-key.pem /etc/mke3/join/server-cert.pem /etc/mke3/join/ca.pem /etc/mke3/join/allow /etc/mke3/install/install.env /etc/mke3/join-client/tls/client-key.pem /etc/mke3/join-client/join.env /run/mke3/join-api/token /run/mke3/join-token; do
  [ -e "$f" ] && p "left on the node: $f"
done
p "marker files: $(ls /var/lib/mke3 2>/dev/null | tr '\n' ' ')"
p "swarm state=$(docker info --format '{{.Swarm.LocalNodeState}}' 2>&1 | head -n 1) managers=$(docker info --format '{{range .Swarm.RemoteManagers}}{{.Addr}} {{end}}' 2>/dev/null)"
p "swarm-join unit: $(journalctl -u swarm-join.service -n 3 --no-pager -o cat 2>/dev/null | tr '\n' '|' | cut -c1-300)"
for hp in $PROBES; do
  if timeout 5 bash -c 'exec 3<>"/dev/tcp/$0/$1"' "${hp%:*}" "${hp#*:}" 2>/dev/null; then p "probe $hp open"; else p "probe $hp closed"; fi
done
p "end"
