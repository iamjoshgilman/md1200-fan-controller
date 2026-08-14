#!/bin/bash
set -u

CONF="/etc/md1200-fan-controller.conf"
[[ -f "$CONF" ]] && source "$CONF"

SERIAL="${SERIAL:-/dev/ttyS1}"
SES_MATCH="${SES_MATCH:-MD1200}"
LOCKFILE="${LOCKFILE:-/run/lock/md1200-fan-controller.lock}"

DEFAULT="${DEFAULT:-15}"
MIN="${MIN:-30}"
MID="${MID:-50}"
MAX="${MAX:-100}"

THRESH_MIN="${THRESH_MIN:-50}"
THRESH_MID="${THRESH_MID:-60}"
THRESH_MAX="${THRESH_MAX:-70}"

CHECK_INTERVAL="${CHECK_INTERVAL:-60}"

log() { echo "[MD1200 Fan] $*"; }

# Re-resolved on every start (and can drift across reboots as drivers probe
# in a different order) rather than hardcoded, since hwmonN/sgN numbering is
# not stable on this hardware — see README troubleshooting section.
detect_temp_files() {
  local label file
  for label in /sys/class/hwmon/hwmon*/temp1_label; do
    [[ -f "$label" ]] || continue
    if grep -q "^Package id" "$label" 2>/dev/null; then
      file="${label%_label}_input"
      [[ -f "$file" ]] && echo "$file"
    fi
  done
}

detect_ses_device() {
  lsscsi -g 2>/dev/null | awk -v m="$SES_MATCH" '$0 ~ m {print $NF; exit}'
}

read_cpu_temp() {
  local f max=-1 val
  local -a files
  mapfile -t files < <(detect_temp_files)
  if [[ ${#files[@]} -eq 0 ]]; then
    echo 99
    return
  fi
  for f in "${files[@]}"; do
    val=$(( $(cat "$f") / 1000 ))
    (( val > max )) && max=$val
  done
  echo "$max"
}

# Ground truth from the enclosure itself (SES), independent of whether our
# serial command was actually received cleanly — logging this instead of
# trusting "we wrote it to the port" is what catches silent failures/corruption.
read_actual_rpms() {
  local dev="$1"
  [[ -n "$dev" ]] || return 1
  # Only count numbered fan elements — the Cooling section's "Overall
  # descriptor" is a summary line (always 0 rpm) that would otherwise get
  # swept in as a bogus extra reading.
  sg_ses -p es "$dev" 2>/dev/null | awk '
    /Element type: Cooling/ { incool=1; seenelem=0; next }
    incool && /Element type:/ { incool=0 }
    incool && /Element [0-9]+ descriptor:/ { seenelem=1 }
    incool && seenelem && /Actual speed=/ { print }
  ' | grep -oP 'Actual speed=\K[0-9]+(?= rpm)'
}

# Single writer, enforced. Anything else (manual picocom, a second instance)
# touching $SERIAL while this holds the lock will corrupt commands via byte
# interleaving on the shared UART — this is the root cause behind the
# intermittent "sometimes it just takes, sometimes it doesn't" reports.
exec 9>"$LOCKFILE"
if ! flock -n 9; then
  log "ERROR: could not acquire $LOCKFILE — another writer (service instance or manual debug session) is using $SERIAL. Use scripts/serial-console.sh for manual access, never picocom directly while this service runs."
  exit 1
fi

stty -F "$SERIAL" 38400 raw -echo -crtscts -hupcl cs8 -cstopb -parenb
exec 3>"$SERIAL"

send_speed() {
  local target="$1" ses_dev rpms
  ses_dev=$(detect_ses_device)

  local i
  for i in {1..5}; do
    printf 'set_speed %s\r\n' "$target" >&3
    sleep 0.3
  done

  sleep 2
  rpms=$(read_actual_rpms "$ses_dev")
  if [[ -n "$rpms" ]]; then
    log "commanded=${target}% actual=$(echo "$rpms" | paste -sd, -)rpm"
  else
    log "commanded=${target}% actual=unknown (could not read SES device '${ses_dev:-none found}')"
  fi
}

send_speed "$DEFAULT"

while true; do
  CPU_TEMP=$(read_cpu_temp)

  SPEED=$DEFAULT
  if (( CPU_TEMP >= THRESH_MAX )); then
    SPEED=$MAX
  elif (( CPU_TEMP >= THRESH_MID )); then
    SPEED=$MID
  elif (( CPU_TEMP >= THRESH_MIN )); then
    SPEED=$MIN
  fi

  log "CPU Temp: ${CPU_TEMP}°C -> target ${SPEED}%"
  send_speed "$SPEED"

  sleep "$CHECK_INTERVAL"
done
