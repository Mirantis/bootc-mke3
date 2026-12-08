#!/bin/bash
# Runner: starts the controller like systemd does, with the rules of mke3-endpoint-install.service.
export PATH=/t/stub:$PATH
export INSTALL_CONF=/t/install.env JOIN_DIR=/t/join TOKEN_FILE=/t/run/token LEDGER=/t/ledger
export SENTINEL=/t/state/install-done NODES_DONE=/t/state/nodes-done CLOSED=/t/state/endpoint-closed
export ABORT_MARKER=/t/state/install-aborted MKE_DONE=/t/state/mke-installed PROMOTE_TIMEOUT=15
export MKE_VERSION_FILE=/t/mke.version POLL_INTERVAL=1 REPORT_INTERVAL=5 REMOTE_PORT=2378 BOOTSTRAP_IP=172.30.0.10
export PING_TIMEOUT="${PING_TIMEOUT:-25}" HEALTH_TIMEOUT="${HEALTH_TIMEOUT:-25}"
tries=0; rc=0
while [ $tries -lt 6 ]; do
  # ConditionPathExists=/etc/mke3/install/install.env and ConditionPathExists=!/var/lib/mke3/install-done
  if [ ! -f /t/install.env ] || [ -f "$SENTINEL" ]; then echo "RUNNER condition not met, unit skipped" >> /t/log; break; fi
  tries=$((tries+1))
  bash /t/ei.sh >> /t/log 2>&1 &
  echo $! > /t/ctl.pid; wait $!; rc=$?
  echo "RUNNER try=$tries rc=$rc" >> /t/log
  # RestartPreventExitStatus=64 65 67 68
  case $rc in 0|64|65|67|68) break ;; esac
  sleep 2
done
echo $rc > /t/final.rc
