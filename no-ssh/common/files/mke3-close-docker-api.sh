#!/usr/bin/env bash
# POC: close the remote Docker API on this node.
# The bootstrap node starts this script through mke3-close-docker-api.service.
# The Docker daemon keeps its TCP listener until Docker restarts.
# The script removes the listener and the TLS settings, then restarts Docker.
set -euo pipefail

rm -f /etc/systemd/system/docker.socket.d/10-mke3-remote.conf
rmdir --ignore-fail-on-non-empty /etc/systemd/system/docker.socket.d
rm -f /etc/docker/daemon.json
shred -u /etc/docker/tls/server-key.pem
rm -rf /etc/docker/tls
systemctl daemon-reload

mkdir -p /var/lib/mke3
date -u +%FT%TZ > /var/lib/mke3/docker-api-closed
echo "mke3-close-docker-api: restart Docker without the remote API"
systemctl restart docker.socket docker.service
echo "mke3-close-docker-api: done"
