# sys_health_report.sh

A dependency-light Bash script that collects system health data — CPU, memory, disk, load, top processes, logged-in users, failed logins, network, and pending package updates — and writes it to a timestamped log file, with an optional machine-readable JSON summary.

Works out of the box on Debian/Ubuntu, RHEL/Fedora, Arch, openSUSE, and Alpine, with graceful fallbacks when a tool (`mpstat`, `iostat`, `ss`, etc.) isn't installed.

## Features

- **Timestamped reports** — every run produces its own `health_YYYY-MM-DD_HH-MM-SS.log` file, so nothing gets overwritten.
- **Status summary** — each report opens with an `OK` / `WARN` / `CRIT` verdict and the specific reasons why, based on configurable disk, memory, and load thresholds.
- **Exit codes reflect status** — `0` (OK), `1` (WARN), `2` (CRIT), `3` (script/argument error) — so cron or a monitoring wrapper can react without parsing the log.
- **OS-aware** — detects the distro via `/etc/os-release` and uses the right package manager (`apt`, `dnf`, `yum`, `pacman`, `zypper`, `apk`) for the update-check section.
- **Root-aware** — notes in the report when it's running unprivileged and which sections (auth log, port owners) may be incomplete as a result.
- **Optional JSON output** (`-j`) — a companion `.json` file with hostname, OS, status, reasons, and key metrics, ready to feed into a dashboard or trend script.
- **Log retention** (`-r`) — automatically deletes reports older than N days.
- **Fails soft, not hard** — a missing tool or an empty `grep` match never crashes the script; it's logged as "no data" and the report continues.

## Requirements

- Bash 4+
- Standard coreutils (`df`, `ps`, `free`, `uptime`, `awk`)
- Optional, used when available: `mpstat`, `iostat` (from `sysstat`), `ip`/`ifconfig`, `ss`/`netstat`, `journalctl`

No non-standard packages are required to run the script; missing optional tools just reduce what a given section reports.

## Usage

```bash
./sys_health_report.sh [-d log_directory] [-r retention_days] [-j] [-h]
```

| Flag | Description | Default |
|------|-------------|---------|
| `-d` | Directory to write reports to | `~/sys_health_logs` |
| `-r` | Delete reports older than N days | disabled (keep everything) |
| `-j` | Also write a JSON summary (`health_<timestamp>.json`) | disabled |
| `-h` | Show usage | — |

### Examples

Run with defaults:
```bash
./sys_health_report.sh
```

Write reports to a custom directory, keep only the last 14 days, and emit JSON:
```bash
./sys_health_report.sh -d /var/log/sys_health -r 14 -j
```

Run with full visibility into the auth log and port owners:
```bash
sudo ./sys_health_report.sh -d /var/log/sys_health -j
```

## Configuring thresholds

Thresholds live as variables near the top of the script:

```bash
DISK_WARN=80
DISK_CRIT=90
MEM_WARN=80
MEM_CRIT=90
LOAD_WARN_MULT="0.80"   # x number of CPU cores
LOAD_CRIT_MULT="1.00"   # x number of CPU cores
```

Edit these directly to match your environment.

## Report sections

- Uptime & load average
- CPU usage
- Memory usage
- Disk usage
- Disk I/O (if `iostat` is available)
- Top 5 processes by CPU
- Top 5 processes by memory
- Logged-in users
- Recent failed login attempts (last 10)
- Network interfaces
- Listening ports
- Available package updates