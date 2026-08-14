#!/bin/bash
# Guided installer for md1200-fan-controller. Detects the serial port, the
# SES enclosure device, and CPU package temp sensors; sends a live test
# command and shows you the enclosure's own reported RPM change before
# writing any config, so "does this actually work" is answered during
# install instead of discovered later by ear.
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONF=/etc/md1200-fan-controller.conf

if [[ $EUID -ne 0 ]]; then
  echo "Run as root (sudo ./install.sh)" >&2
  exit 1
fi

MISSING=()
for bin in whiptail sg_ses lsscsi flock stty picocom; do
  command -v "$bin" >/dev/null 2>&1 || MISSING+=("$bin")
done
if [[ ${#MISSING[@]} -gt 0 ]]; then
  echo "Installing missing dependencies: ${MISSING[*]}"
  apt-get update -qq
  apt-get install -y sg3-utils lsscsi util-linux picocom whiptail >/dev/null
fi

whiptail --title "MD1200 Fan Controller Setup" --msgbox \
"This will:\n\n1. Detect your serial debug port\n2. Detect the MD1200's SES enclosure device\n3. Detect CPU package temperature sensors\n4. Send a live test command and show you the real RPM change\n5. Install and start the systemd service\n\nPress OK to begin." 16 70

# --- 1. Serial port ---
mapfile -t TTY_CANDIDATES < <(ls /dev/ttyS* 2>/dev/null)
if [[ ${#TTY_CANDIDATES[@]} -eq 0 ]]; then
  whiptail --msgbox "No /dev/ttyS* devices found. Is the debug cable connected and the port enabled in BIOS?" 10 60
  exit 1
fi
MENU_ITEMS=()
for t in "${TTY_CANDIDATES[@]}"; do MENU_ITEMS+=("$t" ""); done
SERIAL=$(whiptail --title "Serial Port" --menu "Select the serial port connected to the MD1200 debug cable (top-left RJ45 on the left EMM):" 20 70 10 "${MENU_ITEMS[@]}" 3>&1 1>&2 2>&3)

# --- 2. SES enclosure device ---
mapfile -t SES_LINES < <(lsscsi -g 2>/dev/null | grep -i enclosu)
if [[ ${#SES_LINES[@]} -eq 0 ]]; then
  whiptail --msgbox "No SES enclosure found via lsscsi. RPM verification will be unavailable — the controller will still send commands but can't confirm they took effect. Continuing anyway." 10 70
  SES_MATCH=""
else
  MENU_ITEMS=()
  for i in "${!SES_LINES[@]}"; do MENU_ITEMS+=("$i" "${SES_LINES[$i]}"); done
  IDX=$(whiptail --title "Enclosure" --menu "Select the MD1200 enclosure:" 20 78 10 "${MENU_ITEMS[@]}" 3>&1 1>&2 2>&3)
  SES_LINE="${SES_LINES[$IDX]}"
  SES_DEV=$(awk '{print $NF}' <<<"$SES_LINE")
  # Store a match pattern (the model field), not the raw /dev/sgN, since sg
  # numbering can shift across reboots just like hwmon numbering did. Single
  # field only — lsscsi pads vendor/model with variable whitespace, so a
  # multi-word pattern built here wouldn't reliably match as a regex later.
  SES_MATCH=$(awk '{print $4}' <<<"$SES_LINE")
fi

# --- 3. CPU temp sensors ---
TEMP_FILES=()
for label in /sys/class/hwmon/hwmon*/temp1_label; do
  [[ -f "$label" ]] || continue
  if grep -q "^Package id" "$label" 2>/dev/null; then
    TEMP_FILES+=("${label%_label}_input")
  fi
done
if [[ ${#TEMP_FILES[@]} -eq 0 ]]; then
  whiptail --msgbox "No CPU package temperature sensors found (looked for 'Package id' labels under /sys/class/hwmon). Fan control will fail safe to 100% until this is fixed — install lm-sensors and re-run." 12 70
  exit 1
fi
whiptail --msgbox "Found ${#TEMP_FILES[@]} CPU package sensor(s):\n\n$(printf '%s\n' "${TEMP_FILES[@]}")\n\nThese are re-detected on every service start, so reboots that change hwmon numbering won't break this." 14 70

# --- 4. Live test ---
TEST_SPEED=$(whiptail --inputbox "Enter a fan speed percentage to test (this will actually change fan speed now):" 10 60 15 3>&1 1>&2 2>&3)

stty -F "$SERIAL" 38400 raw -echo -crtscts -hupcl cs8 -cstopb -parenb
exec 3>"$SERIAL"

BEFORE=""
if [[ -n "$SES_MATCH" ]]; then
  SES_DEV_LIVE=$(lsscsi -g 2>/dev/null | awk -v m="$SES_MATCH" '$0 ~ m {print $NF; exit}')
  BEFORE=$(sg_ses -p es "$SES_DEV_LIVE" 2>/dev/null | awk '/Element type: Cooling/{incool=1;seenelem=0;next} incool && /Element type:/{incool=0} incool && /Element [0-9]+ descriptor:/{seenelem=1} incool && seenelem && /Actual speed=/{print}' | grep -oP 'Actual speed=\K[0-9]+(?= rpm)' | paste -sd, -)
fi

for i in {1..5}; do
  printf 'set_speed %s\r\n' "$TEST_SPEED" >&3
  sleep 0.3
done
sleep 3

AFTER=""
if [[ -n "$SES_MATCH" ]]; then
  AFTER=$(sg_ses -p es "$SES_DEV_LIVE" 2>/dev/null | sed -n '/Element type: Cooling/,/Element type:/p' | grep -oP 'Actual speed=\K[0-9]+(?= rpm)' | paste -sd, -)
fi
exec 3>&-

if [[ -n "$SES_MATCH" ]]; then
  RESULT=$(whiptail --title "Test Result" --yesno \
"Sent: set_speed ${TEST_SPEED}\n\nActual RPM before: ${BEFORE:-unknown}\nActual RPM after:  ${AFTER:-unknown}\n\nDid the fans audibly/measurably respond? Continue with this configuration?" 14 70 3>&1 1>&2 2>&3; echo $?)
  if [[ "$RESULT" -ne 0 ]]; then
    whiptail --msgbox "Aborting. Re-run install.sh to try a different serial port or enclosure selection." 10 60
    exit 1
  fi
else
  whiptail --msgbox "Sent set_speed ${TEST_SPEED}. No SES device was selected so RPM couldn't be verified automatically — listen for the fans to confirm before continuing." 10 70
fi

# --- 5. Thresholds ---
if whiptail --yesno "Use default thresholds?\n\n<50C: 15%   50-59C: 30%   60-69C: 50%   70C+: 100%" 12 60; then
  DEFAULT=15; MIN=30; MID=50; MAX=100
  THRESH_MIN=50; THRESH_MID=60; THRESH_MAX=70
else
  DEFAULT=$(whiptail --inputbox "Idle/default speed %:" 10 50 15 3>&1 1>&2 2>&3)
  MIN=$(whiptail --inputbox "Speed % at THRESH_MIN:" 10 50 30 3>&1 1>&2 2>&3)
  MID=$(whiptail --inputbox "Speed % at THRESH_MID:" 10 50 50 3>&1 1>&2 2>&3)
  MAX=$(whiptail --inputbox "Speed % at THRESH_MAX (fail-safe max):" 10 50 100 3>&1 1>&2 2>&3)
  THRESH_MIN=$(whiptail --inputbox "Temp C to trigger MIN speed:" 10 50 50 3>&1 1>&2 2>&3)
  THRESH_MID=$(whiptail --inputbox "Temp C to trigger MID speed:" 10 50 60 3>&1 1>&2 2>&3)
  THRESH_MAX=$(whiptail --inputbox "Temp C to trigger MAX speed:" 10 50 70 3>&1 1>&2 2>&3)
fi
CHECK_INTERVAL=$(whiptail --inputbox "Check interval (seconds):" 10 50 60 3>&1 1>&2 2>&3)

# --- Write config ---
cat > "$CONF" <<EOF
# Generated by install.sh on $(date -Is)
SERIAL="$SERIAL"
SES_MATCH="$SES_MATCH"
LOCKFILE="/run/lock/md1200-fan-controller.lock"
DEFAULT=$DEFAULT
MIN=$MIN
MID=$MID
MAX=$MAX
THRESH_MIN=$THRESH_MIN
THRESH_MID=$THRESH_MID
THRESH_MAX=$THRESH_MAX
CHECK_INTERVAL=$CHECK_INTERVAL
EOF
chmod 644 "$CONF"

# --- Install script + service ---
install -m 755 "$REPO_DIR/md1200-fan-controller.sh" /usr/local/bin/md1200-fan-controller.sh
install -m 755 "$REPO_DIR/scripts/serial-console.sh" /usr/local/bin/md1200-serial-console.sh
install -m 644 "$REPO_DIR/md1200-fan.service" /etc/systemd/system/md1200-fan.service
systemctl daemon-reload
systemctl enable --now md1200-fan.service

whiptail --msgbox \
"Installed and started.\n\nConfig:      $CONF\nLogs:        journalctl -u md1200-fan.service -f\nManual test: sudo md1200-serial-console.sh  (never use raw picocom while the service runs)" \
14 70

echo "Done. journalctl -u md1200-fan.service -f to watch it live."
