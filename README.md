# 🌀 MD1200 Fan Controller (Proxmox-native)

This lightweight script runs directly on a Linux host (such as Proxmox) and dynamically controls **Dell MD1200** fan speed using a serial debug cable. It monitors **real CPU temperatures** and sends `set_speed` commands to a serial port to quiet your disk shelf while keeping it safe under load.

It runs as a plain `systemd` service on the host — not in a container or VM — because fan control depends on a physical serial cable, SES (SCSI Enclosure Services) queries, and the host's real CPU package temperature sensors, none of which pass through cleanly to a VM.

---

## ✅ Features

- 🧠 Dual-CPU socket support, auto-detected (no more hardcoded `hwmonN` paths)
- 🌀 Serial-based fan control (no iDRAC)
- 🔒 Lock-protected serial access — a manual debug session can't collide with the running service and corrupt commands
- 📈 Commanded-vs-actual RPM logging, verified against the enclosure's own SES telemetry — not just "we wrote it to the port"
- 📈 Temperature-aware logic with thresholds
- 🔧 Native `systemd` service for startup + logging
- 🧙 Guided `whiptail` installer that tests the real hardware before writing any config

---

## 📈 How It Works

The script checks the temperature of every detected CPU package (`Package id N` under `/sys/class/hwmon`) and uses the highest value to determine fan speed. Sensor and enclosure device paths are re-detected on every service start rather than hardcoded, since `hwmonN`/`sgN` numbering can shift across reboots depending on driver probe order.

| CPU Temp Range | Fan Speed Sent |
|----------------|----------------|
| < 50°C         | 15%            |
| 50–59°C        | 30%            |
| 60–69°C        | 50%            |
| 70°C+          | 100% (fail-safe)|

(All thresholds and speeds are configurable in `/etc/md1200-fan-controller.conf`.)

After each command, it reads back the enclosure's actual reported RPM via `sg_ses` and logs both:

```
[MD1200 Fan] CPU Temp: 38°C -> target 15%
[MD1200 Fan] commanded=15% actual=3070,3040,3070,3070rpm
```

It runs every 60 seconds (configurable) and writes output to the system journal for easy logging and troubleshooting.

---

## 🚀 Installation

```bash
git clone https://github.com/iamjoshgilman/md1200-fan-controller.git
cd md1200-fan-controller
sudo ./install.sh
```

The installer will:

1. Install dependencies (`sg3-utils`, `lsscsi`, `picocom`, `whiptail`) if missing
2. Let you pick the serial port from detected `/dev/ttyS*` candidates
3. Let you pick the MD1200's SES enclosure device (via `lsscsi`)
4. Confirm CPU package temp sensors were found
5. Send a **live test command** and show you the enclosure's actual RPM change before/after — so you know it works before it's installed as a service
6. Let you customize thresholds or accept the defaults
7. Write `/etc/md1200-fan-controller.conf`, install the systemd unit, and start it

No manual editing of `hwmonX` paths required — that's the whole point of the auto-detection.

### Confirm the serial port manually (optional, pre-install)

```bash
ls /dev/ttyS*
echo -ne "set_speed 15\r\n" > /dev/ttyS1
```

If the fans spin down, you're good to go. **Don't do this while the service is running** — see Troubleshooting below.

---

## 🧠 Troubleshooting

### Intermittent / "sometimes it just takes, sometimes it doesn't"

This was the root cause of the original flaky behavior (and a [community-reported issue](https://github.com/iamjoshgilman/md1200-fan-controller/issues) with the same symptom): opening a second connection to the serial port (e.g. running `picocom` by hand) **while the service is also writing to it** causes both writers' bytes to interleave on the shared UART. The enclosure can end up interpreting the garbled result as a command nobody actually sent — including things like an unexplained `set_speed 100`.

**Fix:** never open the serial port manually while the service is running. Use the bundled wrapper instead — it takes the same lock the service uses and will refuse to run if the service is active:

```bash
sudo systemctl stop md1200-fan.service   # or just use the wrapper, it'll tell you to
sudo md1200-serial-console.sh
```

### Fan speed looks "wrong" even though the log says it's correct

Don't trust it by ear — check the enclosure's own reported RPM:

```bash
sg_ses -p es /dev/sgX   # find X via: lsscsi -g | grep -i enclosu
```

The service already logs `commanded=X% actual=Yrpm` on every cycle for exactly this reason. What counts as "lowest speed" is defined by the enclosure's own firmware and isn't necessarily what you'd guess from the percentage alone.

### No temperature detected?

You may need `lm-sensors`:

```bash
sudo apt install lm-sensors
sudo sensors-detect
```

If package temp sensors still aren't found, the script fails safe to 100% (better loud than overheating) rather than guessing.

### Write error on serial port?

- Double check the port with `ls /dev/ttyS*` and re-run `install.sh` if the cable moved
- Confirm the cable is plugged into the MD1200 debug port (top-left RJ45 on the left EMM)

---

## 📦 Future Goals

- [x] Auto-detect CPU temp files
- [x] Guided install/test flow
- [ ] Export Prometheus metrics
- [ ] Alerts on full-speed fan triggers
