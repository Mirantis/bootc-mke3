#!/bin/bash
# Runner for endpoint-join.sh with the rules of mke3-endpoint-join.service.
# Usage: join-run.sh <seconds per run, 0 = no limit> <maximum number of runs>
export PATH=/t/stub:$PATH
export JOIN_ENV=/t/join.env SENTINEL=/t/state/joined TOKEN_CACHE=/t/run/join-token JITTER_MAX=0 JOIN_INTERVAL=1
JOIN_RETRIES="$(cat /t/join-retries 2>/dev/null || echo 3)"; export JOIN_RETRIES
limit=${1:-0}; max=${2:-4}; tries=0; rc=0
while [ $tries -lt "$max" ]; do
  if [ ! -f /t/join.env ] || [ -f "$SENTINEL" ]; then echo "RUNNER condition not met, unit skipped" >> /t/log; break; fi
  tries=$((tries+1))
  if [ "$limit" -gt 0 ]; then timeout "$limit" bash /t/ej.sh >> /t/log 2>&1; rc=$?; else bash /t/ej.sh >> /t/log 2>&1; rc=$?; fi
  echo "RUNNER try=$tries rc=$rc" >> /t/log
  case $rc in 0|66|69) break ;; esac     # RestartPreventExitStatus=66 69
  sleep 1
done
echo $rc > /t/final.rc
