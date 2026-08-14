#!/bin/bash
# Safe manual serial access. Takes the same lock as md1200-fan-controller.sh,
# so it will refuse to run (rather than silently corrupt commands via a
# collision) while the service is actively writing to the port.
#
# This exists because opening a raw `picocom` session while the service is
# running causes the two writers' bytes to interleave on the UART, which can
# produce garbage commands the enclosure interprets as something you never
# typed (e.g. a stray `set_speed 100`). Stop the service first, or use this.
set -u

CONF="/etc/md1200-fan-controller.conf"
[[ -f "$CONF" ]] && source "$CONF"

SERIAL="${SERIAL:-/dev/ttyS1}"
LOCKFILE="${LOCKFILE:-/run/lock/md1200-fan-controller.lock}"

exec 9>"$LOCKFILE"
if ! flock -w 5 9; then
  echo "ERROR: md1200-fan-controller.service currently holds the lock on $SERIAL." >&2
  echo "Stop it first:  sudo systemctl stop md1200-fan.service" >&2
  echo "Never run picocom directly against $SERIAL while the service is active." >&2
  exit 1
fi

echo "Lock acquired on $LOCKFILE — safe to send commands."
echo "Exiting picocom (C-a C-x) releases the lock automatically."
exec picocom -b 38400 "$SERIAL"
