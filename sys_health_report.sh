#!/usr/bin/env bash
#
# sys_health_report.sh
# Collects system health metrics and writes a timestamped report to a log file.
#
# Usage:
#   ./sys_health_report.sh                       # writes to default log dir
#   ./sys_health_report.sh -d /path/to/logs
#   ./sys_health_report.sh -r 14                  # keep only last 14 days of reports
#   ./sys_health_report.sh -j                     # also emit a machine-readable JSON summary
#
# Set up as a cron job for regular reports, e.g. every hour:
#   0 * * * * /path/to/sys_health_report.sh -d /var/log/sys_health -j >> /var/log/sys_health/cron.log 2>&1
#
# Exit codes: 0 = OK, 1 = WARN, 2 = CRIT, 3 = script error (bad args, etc.)

set -uo pipefail
# Note: 'set -e' is intentionally NOT used. This script runs many
# grep/journalctl/etc. pipelines that legitimately return non-zero when
# they simply find nothing to report -- that's not a script failure.
# Every command that can fail is handled explicitly with checks or '|| true'.

# ---------- Defaults ----------
LOG_DIR="${HOME}/sys_health_logs"
RETENTION_DAYS=""     # empty = don't delete old reports
EMIT_JSON=0
TIMESTAMP="$(date '+%Y-%m-%d_%H-%M-%S')"

# Thresholds (percent) -- tune these to taste
DISK_WARN=80
DISK_CRIT=90
MEM_WARN=80
MEM_CRIT=90
# Load average warn/crit are expressed as a multiple of core count
LOAD_WARN_MULT="0.80"
LOAD_CRIT_MULT="1.00"

# ---------- Argument parsing ----------
usage() {
    echo "Usage: $0 [-d log_directory] [-r retention_days] [-j]"
    echo "  -d  Directory to write reports to (default: ~/sys_health_logs)"
    echo "  -r  Delete reports older than N days"
    echo "  -j  Also write a JSON summary file alongside the log"
    exit 3
}

while getopts ":d:r:jh" opt; do
    case "$opt" in
        d) LOG_DIR="$OPTARG" ;;
        r) RETENTION_DAYS="$OPTARG" ;;
        j) EMIT_JSON=1 ;;
        h) usage ;;
        \?) echo "Invalid option: -$OPTARG" >&2; usage ;;
        :) echo "Option -$OPTARG requires an argument." >&2; usage ;;
    esac
done

mkdir -p "$LOG_DIR" || { echo "Cannot create log directory: $LOG_DIR" >&2; exit 3; }
REPORT_FILE="${LOG_DIR}/health_${TIMESTAMP}.log"
JSON_FILE="${LOG_DIR}/health_${TIMESTAMP}.json"

# ---------- Helpers ----------
section() {
    echo -e "\n===== $1 =====" >> "$REPORT_FILE"
}

have_cmd() {
    command -v "$1" >/dev/null 2>&1
}

# Run a command/pipeline, append its output to the report, and never let a
# "no matches" or non-zero exit from grep/journalctl/etc. kill the script.
run_capture() {
    local output
    output="$(eval "$1" 2>/dev/null)"
    if [ -n "$output" ]; then
        echo "$output" >> "$REPORT_FILE"
    else
        echo "${2:-No data returned.}" >> "$REPORT_FILE"
    fi
    return 0
}

is_root() {
    [ "$(id -u)" -eq 0 ]
}

# ---------- OS detection (point 10) ----------
OS_ID="unknown"
OS_NAME="unknown"
PKG_MGR="none"

if [ -f /etc/os-release ]; then
    # shellcheck disable=SC1091
    . /etc/os-release
    OS_ID="${ID:-unknown}"
    OS_NAME="${PRETTY_NAME:-$OS_ID}"
fi

case "$OS_ID" in
    ubuntu|debian|raspbian|linuxmint|pop)
        PKG_MGR="apt" ;;
    rhel|centos|rocky|almalinux|fedora)
        if have_cmd dnf; then PKG_MGR="dnf"; else PKG_MGR="yum"; fi ;;
    arch|manjaro)
        PKG_MGR="pacman" ;;
    opensuse*|sles)
        PKG_MGR="zypper" ;;
    alpine)
        PKG_MGR="apk" ;;
    *)
        # Fall back to detecting whatever's actually installed
        if have_cmd apt; then PKG_MGR="apt"
        elif have_cmd dnf; then PKG_MGR="dnf"
        elif have_cmd yum; then PKG_MGR="yum"
        elif have_cmd pacman; then PKG_MGR="pacman"
        elif have_cmd zypper; then PKG_MGR="zypper"
        elif have_cmd apk; then PKG_MGR="apk"
        fi
        ;;
esac

# ---------- Root/sudo awareness (point 3) ----------
RUNNING_AS_ROOT=0
is_root && RUNNING_AS_ROOT=1
ROOT_NOTE=""
if [ "$RUNNING_AS_ROOT" -eq 0 ]; then
    ROOT_NOTE="Running as non-root ($(whoami)). Some sections (auth log, process owners on ports) may be incomplete. Run with sudo for full visibility."
fi

# ---------- Pre-collect metrics needed for the summary (point 6) ----------

# Load average vs core count
CORES="$(nproc 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null || echo 1)"
LOAD_1MIN="$(cut -d' ' -f1 /proc/loadavg 2>/dev/null || uptime | awk -F'load average:' '{print $2}' | cut -d',' -f1 | tr -d ' ')"
LOAD_1MIN="${LOAD_1MIN:-0}"

# Memory usage percent
if have_cmd free; then
    MEM_PCT="$(free | awk '/^Mem:/ {printf "%.0f", ($3/$2)*100}')"
else
    MEM_PCT=0
fi
MEM_PCT="${MEM_PCT:-0}"

# Disk usage: highest percent used across real filesystems
DISK_PCT=0
DISK_WORST_MOUNT=""
while read -r pct mount; do
    pct="${pct%\%}"
    if [ -n "$pct" ] && [ "$pct" -gt "$DISK_PCT" ] 2>/dev/null; then
        DISK_PCT="$pct"
        DISK_WORST_MOUNT="$mount"
    fi
done < <(df -h -x tmpfs -x devtmpfs -x overlay -x squashfs 2>/dev/null | tail -n +2 | awk '{print $5, $6}')

# ---------- Determine overall status (point 6) ----------
STATUS="OK"
STATUS_REASONS=()

check_threshold() {
    local label="$1" value="$2" warn="$3" crit="$4"
    if awk -v v="$value" -v c="$crit" 'BEGIN{exit !(v>=c)}'; then
        STATUS="CRIT"
        STATUS_REASONS+=("$label at ${value} (>= ${crit} threshold)")
    elif awk -v v="$value" -v w="$warn" 'BEGIN{exit !(v>=w)}'; then
        [ "$STATUS" != "CRIT" ] && STATUS="WARN"
        STATUS_REASONS+=("$label at ${value} (>= ${warn} threshold)")
    fi
}

check_threshold "Disk usage (${DISK_WORST_MOUNT:-unknown})" "$DISK_PCT" "$DISK_WARN" "$DISK_CRIT"
check_threshold "Memory usage" "$MEM_PCT" "$MEM_WARN" "$MEM_CRIT"

LOAD_WARN_ABS="$(awk -v c="$CORES" -v m="$LOAD_WARN_MULT" 'BEGIN{printf "%.2f", c*m}')"
LOAD_CRIT_ABS="$(awk -v c="$CORES" -v m="$LOAD_CRIT_MULT" 'BEGIN{printf "%.2f", c*m}')"
check_threshold "Load average (1min, ${CORES} cores)" "$LOAD_1MIN" "$LOAD_WARN_ABS" "$LOAD_CRIT_ABS"

# ---------- Start report ----------
{
    echo "System Health Report"
    echo "Generated:  $(date '+%Y-%m-%d %H:%M:%S %Z')"
    echo "Hostname:   $(hostname)"
    echo "OS:         $OS_NAME"
    echo "Package mgr: $PKG_MGR"
    echo ""
    echo "STATUS: $STATUS"
    if [ "${#STATUS_REASONS[@]}" -gt 0 ]; then
        for reason in "${STATUS_REASONS[@]}"; do
            echo "  - $reason"
        done
    else
        echo "  - All monitored metrics within normal thresholds."
    fi
    if [ -n "$ROOT_NOTE" ]; then
        echo ""
        echo "NOTE: $ROOT_NOTE"
    fi
} > "$REPORT_FILE"

# ---------- Uptime & load ----------
section "Uptime & Load Average"
run_capture "uptime" "uptime unavailable."

# ---------- CPU usage ----------
section "CPU Usage"
if have_cmd mpstat; then
    run_capture "mpstat 1 1" "mpstat returned no data."
elif have_cmd top; then
    run_capture "top -bn1 | grep -i 'Cpu(s)'" "Could not read CPU line from top."
else
    echo "No CPU stat tool found (mpstat/top)." >> "$REPORT_FILE"
fi

# ---------- Memory usage ----------
section "Memory Usage"
if have_cmd free; then
    run_capture "free -h" "free returned no data."
else
    echo "free command not available." >> "$REPORT_FILE"
fi

# ---------- Disk usage ----------
section "Disk Usage"
run_capture "df -h -x tmpfs -x devtmpfs -x overlay -x squashfs" "df returned no data."

# ---------- Disk I/O (if available) ----------
if have_cmd iostat; then
    section "Disk I/O (iostat)"
    # -y skips the first (boot-average) sample, so a single 1-second sample
    # is the current snapshot -- no need for the old wc -l/tail offset hack.
    if iostat -xzy 1 1 >/dev/null 2>&1; then
        run_capture "iostat -xzy 1 1" "iostat returned no data."
    else
        # -y not supported on this iostat version; fall back to a plain sample
        run_capture "iostat -xz 1 1" "iostat returned no data."
    fi
fi

# ---------- Top processes by CPU ----------
section "Top 5 Processes by CPU"
run_capture "ps -eo pid,ppid,cmd,%cpu,%mem --sort=-%cpu | head -n 6" "ps returned no data."

# ---------- Top processes by Memory ----------
section "Top 5 Processes by Memory"
run_capture "ps -eo pid,ppid,cmd,%cpu,%mem --sort=-%mem | head -n 6" "ps returned no data."

# ---------- Logged in users ----------
section "Logged In Users"
run_capture "who" "No users currently logged in / who unavailable."

# ---------- Failed login attempts ----------
section "Recent Failed Login Attempts (last 10)"
if [ "$RUNNING_AS_ROOT" -eq 0 ] && ! have_cmd journalctl && [ ! -r /var/log/auth.log ]; then
    echo "Skipped: requires root/sudo or journalctl access to read auth logs." >> "$REPORT_FILE"
elif have_cmd journalctl; then
    run_capture "journalctl -u ssh --no-pager 2>/dev/null | grep -i failed | tail -n 10" \
        "No SSH failures found in journal (or journalctl/unit unavailable)."
elif [ -r /var/log/auth.log ]; then
    run_capture "grep -i 'failed password' /var/log/auth.log | tail -n 10" \
        "No failed password entries found."
else
    echo "No accessible auth log source found (need sudo or journalctl)." >> "$REPORT_FILE"
fi

# ---------- Network ----------
section "Network Interfaces"
if have_cmd ip; then
    run_capture "ip -brief addr show" "ip returned no data."
else
    run_capture "ifconfig" "No network tool found (ip/ifconfig)."
fi

section "Listening Ports"
PORT_NOTE=""
[ "$RUNNING_AS_ROOT" -eq 0 ] && PORT_NOTE=" (process/PID column may be blank without root)"
if have_cmd ss; then
    run_capture "ss -tulpn" "ss returned no data.${PORT_NOTE}"
elif have_cmd netstat; then
    run_capture "netstat -tulpn" "netstat returned no data.${PORT_NOTE}"
else
    echo "No socket stat tool found (ss/netstat)." >> "$REPORT_FILE"
fi

# ---------- Package updates (OS-aware, point 10) ----------
section "Available Package Updates"
case "$PKG_MGR" in
    apt)
        run_capture "apt list --upgradable 2>/dev/null | tail -n +2" "No updates available or apt cache not readable." ;;
    dnf)
        run_capture "dnf check-update --quiet 2>/dev/null | grep -v '^\$'" "No updates available." ;;
    yum)
        run_capture "yum check-update --quiet 2>/dev/null | grep -v '^\$'" "No updates available." ;;
    pacman)
        run_capture "pacman -Qu" "No updates available (requires an up-to-date sync db: pacman -Sy)." ;;
    zypper)
        run_capture "zypper -q lu" "No updates available." ;;
    apk)
        run_capture "apk version -l '<'" "No updates available." ;;
    *)
        echo "No supported package manager detected for this OS ($OS_NAME)." >> "$REPORT_FILE" ;;
esac

# ---------- Wrap up ----------
section "Report Complete"
echo "End of report: $(date '+%Y-%m-%d %H:%M:%S %Z')" >> "$REPORT_FILE"

echo "Report written to: $REPORT_FILE"
echo "Status: $STATUS"

# ---------- JSON summary (point 7) ----------
if [ "$EMIT_JSON" -eq 1 ]; then
    # Build a JSON array of reason strings
    reasons_json="[]"
    if [ "${#STATUS_REASONS[@]}" -gt 0 ]; then
        reasons_json="["
        for i in "${!STATUS_REASONS[@]}"; do
            escaped="${STATUS_REASONS[$i]//\"/\\\"}"
            reasons_json+="\"${escaped}\""
            [ "$i" -lt $((${#STATUS_REASONS[@]} - 1)) ] && reasons_json+=","
        done
        reasons_json+="]"
    fi

    cat > "$JSON_FILE" << JSON_EOF
{
  "timestamp": "$(date -u '+%Y-%m-%dT%H:%M:%SZ')",
  "hostname": "$(hostname)",
  "os": "$OS_NAME",
  "os_id": "$OS_ID",
  "package_manager": "$PKG_MGR",
  "status": "$STATUS",
  "reasons": $reasons_json,
  "metrics": {
    "disk_used_pct": $DISK_PCT,
    "disk_worst_mount": "$DISK_WORST_MOUNT",
    "memory_used_pct": $MEM_PCT,
    "load_1min": $LOAD_1MIN,
    "cpu_cores": $CORES
  },
  "running_as_root": $( [ "$RUNNING_AS_ROOT" -eq 1 ] && echo true || echo false ),
  "report_file": "$REPORT_FILE"
}
JSON_EOF
    echo "JSON summary written to: $JSON_FILE"
fi

# ---------- Retention cleanup ----------
if [ -n "$RETENTION_DAYS" ]; then
    find "$LOG_DIR" -maxdepth 1 -name "health_*.log" -mtime "+${RETENTION_DAYS}" -exec rm -f {} \;
    find "$LOG_DIR" -maxdepth 1 -name "health_*.json" -mtime "+${RETENTION_DAYS}" -exec rm -f {} \;
    echo "Cleaned up reports older than ${RETENTION_DAYS} days in $LOG_DIR"
fi

# ---------- Exit code reflects status ----------
case "$STATUS" in
    OK)   exit 0 ;;
    WARN) exit 1 ;;
    CRIT) exit 2 ;;
esac
