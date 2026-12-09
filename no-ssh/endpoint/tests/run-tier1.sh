#!/usr/bin/env bash
# Run all Tier 1 tests of the endpoint design. They need docker and no cloud access.
# Build the test images first: docker build -t mke3-poc-test:rocky9 . ; docker build -f Dockerfile.dind -t mke3-poc-dind .
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
rc=0
for t in generator-input.sh handler-abuse.sh impostor-server.sh controller-faults.sh join-client.sh; do
  echo "=========== $t"
  "$HERE/$t" 2>&1 | grep -v ' Killed '
  [ "${PIPESTATUS[0]}" = 0 ] || rc=1
done
exit $rc
