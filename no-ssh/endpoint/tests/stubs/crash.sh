# shellcheck shell=bash
# crash_point <name>: when CRASH=<name>, kill the controller (SIGKILL) once.
crash_point() {
  if [ "${CRASH:-}" = "$1" ] && [ ! -f /t/crashed ]; then
    touch /t/crashed
    echo "CRASH injected at $1" >> /t/log
    kill -9 "$(cat /t/ctl.pid)" 2>/dev/null
    sleep 3; exit 137
  fi
}
