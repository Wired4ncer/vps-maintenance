#!/usr/bin/env bash
# =============================================================================
#  vps_maintenance.sh -- Monthly Ubuntu VPS Maintenance Script
#
#  Usage:  bash vps_maintenance.sh
#          (will prompt for sudo password once if not run as root)
#
#  Or:     sudo bash vps_maintenance.sh
# =============================================================================

# Strict mode -- but we DON'T use 'set -e' here on purpose, because individual
# checks (grep returning no matches, optional binaries missing, etc.) should
# not abort the entire run. We handle errors per-step with the err()/warn()
# helpers and an explicit ERRORS counter.
set -uo pipefail

# -- Colors (auto-disabled if terminal doesn't support them) ------------------
# Pass --no-color in any argument position to force plain output
NO_COLOR=0
for arg in "$@"; do
    [[ "$arg" == "--no-color" ]] && NO_COLOR=1
done
if (( NO_COLOR )) || [[ "${TERM:-}" == "dumb" ]]; then
    RED=''; YELLOW=''; GREEN=''; CYAN=''; BOLD=''; RESET=''
else
    # Use $'...' so the escape character is stored literally, not as backslash-033
    RED=$'\033[0;31m'
    YELLOW=$'\033[1;33m'
    GREEN=$'\033[0;32m'
    CYAN=$'\033[0;36m'
    BOLD=$'\033[1m'
    RESET=$'\033[0m'
fi

# -- Config --------------------------------------------------------------------
LOG_DIR="/var/log/vps_maintenance"
TIMESTAMP=$(date '+%Y-%m-%d_%H-%M-%S')
LOG_FILE="${LOG_DIR}/maintenance_${TIMESTAMP}.log"
REPORT_FILE="${LOG_DIR}/report_${TIMESTAMP}.txt"
DISK_WARN_PERCENT=80        # warn if disk usage exceeds this
LOAD_WARN_MULTIPLIER=2      # warn if load avg > (cores x multiplier)
MEM_WARN_PERCENT=90         # warn if memory usage exceeds this
SSH_FAIL_WARN=50            # warn if failed SSH attempts > this in 24h

# -- Counters & results --------------------------------------------------------
WARNINGS=0
ERRORS=0
declare -A RESULTS   # task name -> status string
RESULT_ORDER=()      # preserve insertion order for the report

# -- Sudo gate (request once, keep alive) --------------------------------------
if [[ $EUID -ne 0 ]]; then
    if ! command -v sudo &>/dev/null; then
        echo "ERROR: This script needs root privileges, but 'sudo' is not installed."
        echo "       Either install sudo, or run this script as root: su -c 'bash $0'"
        exit 1
    fi

    echo -e "\033[1m[vps_maintenance]\033[0m This script needs sudo access."
    echo "Please enter your sudo password (will be cached for the rest of the run):"
    if ! sudo -v; then
        echo "ERROR: Failed to obtain sudo privileges. Exiting."
        exit 1
    fi

    # Keep sudo timestamp alive in the background so no further prompts appear
    ( while true; do sleep 50; sudo -n true </dev/null >/dev/null 2>&1; done ) &
    SUDO_KEEPALIVE_PID=$!
    trap 'kill $SUDO_KEEPALIVE_PID 2>/dev/null; wait $SUDO_KEEPALIVE_PID 2>/dev/null; stty sane 2>/dev/null; tput cnorm 2>/dev/null' EXIT INT TERM HUP
    SUDO="sudo"
else
    SUDO=""
fi

# Environment for every apt-get call that installs or removes packages.
# Passed through `env` AFTER sudo: a `VAR=x sudo ...` prefix is stripped by sudo's env_reset,
# so apt and its hooks would never see it.
#  - DEBIAN_FRONTEND=noninteractive: no debconf prompts.
#  - NEEDRESTART_MODE=l: needrestart only LISTS services running old libraries; needrestart never
#    restarts them. Unattended restarts can take down services that need a human afterwards (a wallet
#    that must be unlocked, a daemon whose dependants do not come back). Stage 5 reports the list.
#    NOTE: this does NOT stop a package's own maintainer script from restarting ITS service when that
#    package is upgraded (e.g. postgresql, openssh-server, docker). Keep such packages on
#    `apt-mark hold` where a restart is not safe; stage 5 lists held packages with updates waiting.
APT_ENV=(env DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l)

# -- Init log directory (needs root, so do this AFTER the sudo gate) ----------
$SUDO mkdir -p "$LOG_DIR"
$SUDO touch "$LOG_FILE" "$REPORT_FILE"
$SUDO chmod 644 "$LOG_FILE" "$REPORT_FILE"
# Make the log dir writable by the invoking user so we can append from this script
$SUDO chown -R "$(whoami)":"$(id -gn)" "$LOG_DIR" 2>/dev/null || true

# -- Helpers -------------------------------------------------------------------
# Color vars are stored as literal escape chars ($'...'), so no -e/%b needed --
# use %s to avoid interpreting backslashes in dynamic content (pkg/service names).
log()  { printf '%s\n' "$*" | tee -a "$LOG_FILE"; }
info() { log "${CYAN}  >>${RESET}  $*"; }
ok()   { log "${GREEN}  OK${RESET}  $*"; }
warn() { log "${YELLOW}  !!${RESET}  $*"; WARNINGS=$((WARNINGS+1)); }
err()  { log "${RED}  XX${RESET}  $*"; ERRORS=$((ERRORS+1)); }

section() {
    log ""
    log "${BOLD}${CYAN}======================================================${RESET}"
    log "${BOLD}  $*${RESET}"
    log "${BOLD}${CYAN}======================================================${RESET}"
}

# Record a task result (preserves insertion order)
result() {
    local task="$1"; local status="$2"
    if [[ -z "${RESULTS[$task]+x}" ]]; then
        RESULT_ORDER+=("$task")
    fi
    RESULTS["$task"]="$status"
}

# -- Header --------------------------------------------------------------------
log ""
log "${BOLD}+======================================================+${RESET}"
log "${BOLD}|   VPS Monthly Maintenance -- ${TIMESTAMP}    |${RESET}"
log "${BOLD}+======================================================+${RESET}"
log "  Host : $(hostname -f 2>/dev/null || hostname)"
log "  User : $(whoami)"
log "  Log  : ${LOG_FILE}"

# =============================================================================
#  1. SYSTEM HEALTH SNAPSHOT (before)
# =============================================================================
section "1 . System Health Snapshot (before)"

UPTIME_STR=$(uptime -p 2>/dev/null || uptime)
info "Uptime : $UPTIME_STR"

CORES=$(nproc)
LOAD=$(cut -d' ' -f1 /proc/loadavg)
LOAD_THRESH=$((CORES * LOAD_WARN_MULTIPLIER))
info "Load   : $LOAD (cores: $CORES, threshold: $LOAD_THRESH)"
# awk for float comparison (more portable than bc)
if awk "BEGIN{exit !($LOAD > $LOAD_THRESH)}"; then
    warn "High load average detected: $LOAD"
    result "Load Average" "!!  HIGH ($LOAD / threshold ${LOAD_THRESH})"
else
    ok "Load average normal"
    result "Load Average" "OK  OK ($LOAD)"
fi

# Memory
MEM_TOTAL=$(free -m | awk '/^Mem:/{print $2}')
MEM_USED=$(free -m  | awk '/^Mem:/{print $3}')
MEM_PCT=$(awk "BEGIN{printf \"%.0f\", ($MEM_USED/$MEM_TOTAL)*100}")
info "Memory : ${MEM_USED}MB / ${MEM_TOTAL}MB (${MEM_PCT}%)"
if (( MEM_PCT >= MEM_WARN_PERCENT )); then
    warn "High memory usage: ${MEM_PCT}%"
    result "Memory Usage" "!!  HIGH (${MEM_PCT}%)"
else
    ok "Memory usage OK (${MEM_PCT}%)"
    result "Memory Usage" "OK  OK (${MEM_PCT}%)"
fi

# Disk
DISK_ISSUES=0
while IFS= read -r line; do
    PCT=$(echo "$line" | awk '{print $5}' | tr -d '%')
    MNT=$(echo "$line" | awk '{print $6}')
    info "Disk   : $line"
    if [[ "$PCT" =~ ^[0-9]+$ ]] && (( PCT >= DISK_WARN_PERCENT )); then
        warn "Disk usage high on $MNT: ${PCT}%"
        DISK_ISSUES=$((DISK_ISSUES+1))
    fi
done < <(df -h --output=source,size,used,avail,pcent,target -x tmpfs -x devtmpfs 2>/dev/null | tail -n +2)
if (( DISK_ISSUES == 0 )); then
    ok "All disk partitions below ${DISK_WARN_PERCENT}%"
    result "Disk Usage" "OK  All partitions OK"
else
    result "Disk Usage" "!!  $DISK_ISSUES partition(s) above ${DISK_WARN_PERCENT}%"
fi

# =============================================================================
#  2. PACKAGE UPDATES
# =============================================================================
section "2 . Package Updates"

info "Updating apt package index..."
if $SUDO apt-get update 2>&1 | tee -a "$LOG_FILE"; then
    ok "Package index updated"
    result "Package Index" "OK  Updated"
else
    err "apt-get update failed"
    result "Package Index" "XX  FAILED"
fi

info "Checking available upgrades..."
# `apt list --upgradable` outputs the header "Listing..." plus one line per pkg
UPGRADABLE_RAW=$($SUDO apt list --upgradable 2>/dev/null | tail -n +2 | wc -l)
info "$UPGRADABLE_RAW package(s) available to upgrade"

info "Upgrading packages..."
# tee to a temp file (not a $(...) capture) so output streams live to the
# terminal AND we can both parse the summary and check apt's real exit status.
UPGRADE_TMP=$(mktemp)
$SUDO "${APT_ENV[@]}" apt-get upgrade -y \
    -o Dpkg::Options::="--force-confdef" \
    -o Dpkg::Options::="--force-confold" 2>&1 | tee -a "$LOG_FILE" "$UPGRADE_TMP"
UPGRADE_RC=${PIPESTATUS[0]}
UPGRADE_OUT=$(cat "$UPGRADE_TMP"); rm -f "$UPGRADE_TMP"

if (( UPGRADE_RC != 0 )); then
    err "apt-get upgrade failed (exit $UPGRADE_RC) -- check the log above"
    result "Package Upgrades" "XX  FAILED (exit $UPGRADE_RC)"
else
    # Parse the apt summary line: "X upgraded, Y newly installed, Z to remove..."
    UPGRADED=$(echo "$UPGRADE_OUT" | grep -oP '\d+(?= upgraded)' | tail -1)
    NEWLY=$(echo "$UPGRADE_OUT"    | grep -oP '\d+(?= newly installed)' | tail -1)
    UPGRADED=${UPGRADED:-0}
    NEWLY=${NEWLY:-0}
    ok "Package upgrade complete -- ${UPGRADED} upgraded, ${NEWLY} newly installed"
    result "Package Upgrades" "OK  ${UPGRADED} upgraded, ${NEWLY} newly installed"
fi

# =============================================================================
#  3. CLEANUP
# =============================================================================
section "3 . Cleanup"

info "Running autoremove..."
AUTOREMOVE_TMP=$(mktemp)
$SUDO "${APT_ENV[@]}" apt-get autoremove -y 2>&1 \
    | tee -a "$LOG_FILE" "$AUTOREMOVE_TMP"
AUTOREMOVE_RC=${PIPESTATUS[0]}
AUTOREMOVE_OUT=$(cat "$AUTOREMOVE_TMP"); rm -f "$AUTOREMOVE_TMP"

if (( AUTOREMOVE_RC != 0 )); then
    err "apt-get autoremove failed (exit $AUTOREMOVE_RC) -- check the log above"
    result "Autoremove" "XX  FAILED (exit $AUTOREMOVE_RC)"
else
    # autoremove summary line: "X upgraded, Y newly installed, Z to remove..."
    REMOVED_COUNT=$(echo "$AUTOREMOVE_OUT" | grep -oP '\d+(?= to remove)' | tail -1)
    REMOVED_COUNT=${REMOVED_COUNT:-0}
    ok "autoremove complete -- ${REMOVED_COUNT} package(s) removed"
    result "Autoremove" "OK  ${REMOVED_COUNT} package(s) removed"
fi

info "Running autoclean..."
$SUDO apt-get autoclean -y 2>&1 | tee -a "$LOG_FILE"
ok "autoclean complete"
result "Autoclean" "OK  Done"

info "Cleaning apt cache..."
$SUDO apt-get clean 2>&1 | tee -a "$LOG_FILE"
ok "apt cache cleaned"
result "Apt Cache Clean" "OK  Done"

# Old kernels (keep current + 1 previous as safety net)
info "Checking for old kernel images..."
CURRENT_KERNEL=$(uname -r)
info "Current kernel: $CURRENT_KERNEL"
ALL_KERNELS=$(dpkg -l 'linux-image-[0-9]*' 2>/dev/null | awk '/^ii/{print $2}')
if [[ -n "$ALL_KERNELS" ]]; then
    info "Installed kernel images:"
    echo "$ALL_KERNELS" | tee -a "$LOG_FILE"
    # sort -V puts kernels in true version order (alphabetical sort would rank
    # ...-100 before ...-99, risking purge of the newest kernel). Then drop the
    # current kernel and keep the single newest remaining one as a backup.
    OLD_KERNELS=$(echo "$ALL_KERNELS" | grep -vF "$CURRENT_KERNEL" | sort -V | head -n -1 || true)
    if [[ -n "$OLD_KERNELS" ]]; then
        KERNEL_COUNT=$(echo "$OLD_KERNELS" | wc -l)
        info "Removing $KERNEL_COUNT old kernel(s)..."
        echo "$OLD_KERNELS" | xargs $SUDO "${APT_ENV[@]}" apt-get purge -y 2>&1 | tee -a "$LOG_FILE"
        ok "Old kernels removed"
        result "Old Kernels" "OK  $KERNEL_COUNT removed"
    else
        ok "No old kernels to remove (keeping current + 1 backup)"
        result "Old Kernels" "OK  None to remove"
    fi
else
    info "No matching kernel packages detected"
    result "Old Kernels" "OK  None detected"
fi

# Journal logs older than 30 days
info "Vacuuming systemd journal (older than 30 days)..."
JOURNAL_OUT=$($SUDO journalctl --vacuum-time=30d 2>&1)
echo "$JOURNAL_OUT" | tee -a "$LOG_FILE"
JOURNAL_FREED=$(echo "$JOURNAL_OUT" | grep -oE 'freed [0-9.]+[A-Z]+' | tail -1 || true)
ok "Journal vacuumed${JOURNAL_FREED:+ -- $JOURNAL_FREED}"
result "Journal Cleanup" "OK  Vacuumed${JOURNAL_FREED:+ ($JOURNAL_FREED)}"

# Temp files
info "Cleaning /tmp files older than 7 days..."
TMP_COUNT=$($SUDO find /tmp -type f -atime +7 2>/dev/null | wc -l)
$SUDO find /tmp -type f -atime +7 -delete 2>/dev/null || true
ok "/tmp cleaned -- $TMP_COUNT file(s) removed"
result "Temp Files" "OK  $TMP_COUNT file(s) removed"

# =============================================================================
#  4. SECURITY CHECKS
# =============================================================================
section "4 . Security Checks"

# Failed SSH logins.
# Prefer journalctl: its --since gives a reliable 24h window. Fall back to
# auth.log only when journalctl is unavailable -- but there we count the whole
# current (un-rotated) log rather than faking a time filter, because comparing
# raw log lines against a "%b %e" date is not chronological (month names don't
# sort, ISO timestamps don't match) and silently mis-counts.
info "Checking failed SSH login attempts..."
SSH_WINDOW="last 24h"
if command -v journalctl &>/dev/null; then
    FAILED_SSH=$($SUDO journalctl _COMM=sshd --since "24 hours ago" 2>/dev/null \
        | grep -c "Failed password" || true)
    FAILED_SSH=${FAILED_SSH:-0}
elif $SUDO test -r /var/log/auth.log; then
    FAILED_SSH=$($SUDO grep -c "Failed password" /var/log/auth.log 2>/dev/null || true)
    FAILED_SSH=${FAILED_SSH:-0}
    SSH_WINDOW="current auth.log"
else
    FAILED_SSH="N/A"
fi

if [[ "$FAILED_SSH" == "N/A" ]]; then
    info "Could not access SSH logs"
    result "Failed SSH Logins" "-  Not available"
elif (( FAILED_SSH > SSH_FAIL_WARN )); then
    warn "High number of failed SSH logins ($SSH_WINDOW): $FAILED_SSH"
    result "Failed SSH Logins" "!!  $FAILED_SSH attempts ($SSH_WINDOW)"
else
    ok "Failed SSH logins ($SSH_WINDOW): $FAILED_SSH"
    result "Failed SSH Logins" "OK  $FAILED_SSH attempts ($SSH_WINDOW)"
fi

# Users with empty passwords (NOT locked accounts -- that's normal)
info "Checking for accounts with empty passwords..."
EMPTY_PASS=$( $SUDO awk -F: '($2 == "") {print $1}' /etc/shadow \
    2>/dev/null | tr '\n' ',' | sed 's/,$//' )
if [[ -n "$EMPTY_PASS" ]]; then
    warn "Accounts with empty passwords: $EMPTY_PASS"
    result "Empty Passwords" "!!  $EMPTY_PASS"
else
    ok "No accounts with empty passwords"
    result "Empty Passwords" "OK  None found"
fi

# Listening ports
info "Listening TCP/UDP ports:"
if command -v ss &>/dev/null; then
    PORTS_OUT=$($SUDO ss -tlnpu 2>/dev/null)
elif command -v netstat &>/dev/null; then
    PORTS_OUT=$($SUDO netstat -tlnpu 2>/dev/null)
else
    PORTS_OUT="(neither ss nor netstat available)"
fi
echo "$PORTS_OUT" | tee -a "$LOG_FILE"

# UFW firewall
if command -v ufw &>/dev/null; then
    info "Firewall (ufw) status:"
    UFW_OUT=$($SUDO env LC_ALL=C ufw status verbose 2>/dev/null)   # C locale: the status text is translated otherwise
    echo "$UFW_OUT" | tee -a "$LOG_FILE"
    UFW_STATUS=${UFW_OUT%%$'\n'*}            # first line, no pipe (a `| head -1` under pipefail can fail at random)
    UFW_STATUS=${UFW_STATUS%$'\r'}
    # Exact match: a substring test for "active" also matches "Status: inactive".
    if [[ "$UFW_STATUS" == "Status: active" ]]; then
        ok "UFW is active"
        result "Firewall (UFW)" "OK  $UFW_STATUS"

        # ----- Check for orphaned UFW rules (allowed ports with no listener) -----
        info "Checking if UFW-allowed ports have active listeners..."

        # Get all listening ports (TCP + UDP) into a single sorted unique list
        if command -v ss &>/dev/null; then
            LISTENING_PORTS=$($SUDO ss -tlnu 2>/dev/null \
                | awk 'NR>1 {print $5}' \
                | grep -oE '[0-9]+$' \
                | sort -un)
        else
            LISTENING_PORTS=$($SUDO netstat -tlnu 2>/dev/null \
                | awk 'NR>2 {print $4}' \
                | grep -oE '[0-9]+$' \
                | sort -un)
        fi

        # Take only inbound ALLOW rules (an "ALLOW OUT" rule is not an open
        # inbound port and must not be flagged). The "To" column is everything
        # before the Action, so strip "ALLOW IN..." onward to isolate it, then
        # drop the trailing "(v6)" marker (the v6 rule just dups the v4 port).
        UFW_INBOUND_TO=$(echo "$UFW_OUT" \
            | grep -E 'ALLOW[[:space:]]+IN' \
            | sed -E 's/[[:space:]]+ALLOW[[:space:]]+IN.*//' \
            | sed -E 's/[[:space:]]*\(v6\)[[:space:]]*$//')

        # Plain numeric port rules (incl. comma lists like 80,443/tcp). Every
        # port is checked, not just the first.
        UFW_PORT_RULES=$(echo "$UFW_INBOUND_TO" \
            | grep -E '^[0-9]+(,[0-9]+)*(/(tcp|udp))?[[:space:]]*$')
        UFW_ALLOWED_PORTS=$(echo "$UFW_PORT_RULES" | grep -oE '[0-9]+' | sort -un)

        # Anything else -- app profiles (OpenSSH, "Nginx Full") and port ranges
        # (1000:2000/tcp) -- can't be mapped to a single listener, so note them
        # rather than mis-flagging them as orphaned.
        UFW_UNVERIFIABLE=$(echo "$UFW_INBOUND_TO" \
            | grep -vE '^[0-9]+(,[0-9]+)*(/(tcp|udp))?[[:space:]]*$' \
            | grep -vE '^[[:space:]]*$' \
            | grep -viE 'Anywhere' \
            | sed -E 's/[[:space:]]+$//' | sort -u)

        ORPHANED=()
        for port in $UFW_ALLOWED_PORTS; do
            if ! echo "$LISTENING_PORTS" | grep -qx "$port"; then
                ORPHANED+=("$port")
            fi
        done

        if (( ${#ORPHANED[@]} == 0 )); then
            ok "All UFW-allowed numeric ports have active listeners"
            result "UFW Orphaned Rules" "OK  None"
        else
            warn "UFW has ${#ORPHANED[@]} allowed port(s) with no listener: ${ORPHANED[*]}"
            warn "Consider closing unused rules with: sudo ufw delete allow <port>"
            result "UFW Orphaned Rules" "!!  Ports without listener: ${ORPHANED[*]}"
        fi
        if [[ -n "$UFW_UNVERIFIABLE" ]]; then
            UFW_UNVERIFIABLE_LIST=$(echo "$UFW_UNVERIFIABLE" | tr '\n' ',' | sed 's/,$//')
            info "Not checked (app profiles / port ranges): $UFW_UNVERIFIABLE_LIST"
        fi
    else
        warn "UFW is installed but not active (status line: '${UFW_STATUS:-none}')"
        result "Firewall (UFW)" "!!  ${UFW_STATUS:-no output from ufw status}"
    fi
else
    warn "ufw not installed -- no host firewall detected"
    result "Firewall (UFW)" "!!  Not installed"
fi

# Unattended security upgrades
if command -v unattended-upgrades &>/dev/null; then
    ok "unattended-upgrades is installed"
    result "Unattended Upgrades" "OK  Installed"
else
    warn "unattended-upgrades not installed -- consider: apt install unattended-upgrades"
    result "Unattended Upgrades" "!!  Not installed"
fi

# =============================================================================
#  5. SERVICES CHECK
# =============================================================================
section "5 . Services Check"

info "Checking for failed systemd services..."
FAILED_SERVICES=$($SUDO systemctl list-units --state=failed --no-legend 2>/dev/null || true)
if [[ -z "$FAILED_SERVICES" ]]; then
    ok "No failed services"
    result "Failed Services" "OK  None"
else
    echo "$FAILED_SERVICES" | tee -a "$LOG_FILE"
    # The first column is sometimes a status bullet (●), service name is at $1 or $2.
    # Use a more robust parser: pick the field that ends in .service/.socket/.timer/etc.
    FAILED_NAMES=$(echo "$FAILED_SERVICES" \
        | grep -oE '[^[:space:]]+\.(service|socket|timer|target|mount|path|scope|slice|device)' \
        | tr '\n' ' ')
    warn "Failed services detected: $FAILED_NAMES"
    result "Failed Services" "!!  $FAILED_NAMES"
fi

# Reboot required?
if [[ -f /var/run/reboot-required ]]; then
    warn "A system REBOOT is required (kernel or core lib was updated)"
    if [[ -f /var/run/reboot-required.pkgs ]]; then
        REBOOT_PKGS=$(paste -sd ',' /var/run/reboot-required.pkgs 2>/dev/null | sed 's/,/, /g')
        warn "Packages triggering reboot: $REBOOT_PKGS"
    fi
    result "Reboot Required" "!!  YES -- reboot recommended"
else
    ok "No reboot required"
    result "Reboot Required" "OK  No"
fi

# Services still running old libraries (stage 2 ran needrestart in list-only mode, see APT_ENV)
if [[ -x /usr/sbin/needrestart ]] || command -v needrestart &>/dev/null; then
    info "Checking for services running outdated libraries (needrestart, list only)..."
    NR_OUT=$($SUDO env NEEDRESTART_MODE=l /usr/sbin/needrestart -b -r l 2>/dev/null)
    NR_RC=$?
    NR_SVC=$(printf '%s\n' "$NR_OUT" | sed -n 's/^NEEDRESTART-SVC: *//p' | tr '\n' ' ' | sed 's/ *$//')
    if (( NR_RC != 0 )); then
        warn "needrestart -b failed (exit $NR_RC)"
        result "Services On Old Libs" "!!  needrestart failed (exit $NR_RC)"
    elif [[ -n "$NR_SVC" ]]; then
        warn "Services running outdated libraries (NOT restarted by this script): $NR_SVC"
        info "Restart them by hand when it is safe (services that need a human afterwards: follow their runbook)"
        result "Services On Old Libs" "!!  $NR_SVC"
    else
        ok "No service runs outdated libraries"
        result "Services On Old Libs" "OK  None"
    fi
else
    warn "needrestart not installed -- services on outdated libraries NOT checked"
    result "Services On Old Libs" "!!  needrestart not installed (not checked)"
fi

# Held packages: apt-get upgrade skips them, so their updates wait for a manual (runbook) upgrade
HELD=$(apt-mark showhold 2>/dev/null | sort -u)
if [[ -z "$HELD" ]]; then
    result "Held Packages" "OK  None"
else
    UPG_NAMES=$($SUDO apt list --upgradable 2>/dev/null | tail -n +2 | cut -d/ -f1 | sort -u)
    HELD_PENDING=$(comm -12 <(printf '%s\n' "$HELD") <(printf '%s\n' "$UPG_NAMES") | tr '\n' ' ' | sed 's/ *$//')
    HELD_N=$(printf '%s\n' "$HELD" | grep -c .)
    info "Held packages ($HELD_N): $(printf '%s\n' "$HELD" | tr '\n' ' ')"
    if [[ -n "$HELD_PENDING" ]]; then
        warn "Held packages with updates waiting (upgrade by hand, per runbook): $HELD_PENDING"
        result "Held Packages" "!!  updates waiting: $HELD_PENDING"
    else
        result "Held Packages" "OK  $HELD_N held, no updates waiting"
    fi
fi

# =============================================================================
#  6. SSL CERTIFICATE CHECK
# =============================================================================
section "6 . SSL Certificate Check"

CERT_WARN_DAYS=30   # warn if cert expires within this many days
CERT_ISSUES=0
CERT_COUNT=0

# Check via certbot if available
if command -v certbot &>/dev/null; then
    info "Certbot found -- checking certificate status..."

    # Check certbot timer (preferred way to run certbot on Ubuntu)
    if systemctl list-units --type=timer 2>/dev/null | grep -q "certbot.timer"; then
        TIMER_STATUS=$(systemctl is-active certbot.timer 2>/dev/null || echo "unknown")
        if [[ "$TIMER_STATUS" == "active" ]]; then
            ok "certbot.timer is active (auto-renewal is enabled)"
        else
            warn "certbot.timer is not active -- auto-renewal may be disabled"
            CERT_ISSUES=$((CERT_ISSUES+1))
        fi
    fi

    # Run certbot renew dry-run to check if renewal would work
    info "Running certbot renew dry-run..."
    CERTBOT_DRY=$($SUDO certbot renew --dry-run 2>&1)
    echo "$CERTBOT_DRY" | tee -a "$LOG_FILE"
    if echo "$CERTBOT_DRY" | grep -qi "congratulations\|no renewals\|success"; then
        ok "Certbot dry-run passed -- renewals are working"
        result "Certbot Renewal" "OK  Dry-run passed"
    elif echo "$CERTBOT_DRY" | grep -qi "failed\|error"; then
        warn "Certbot dry-run reported errors -- check output above"
        result "Certbot Renewal" "!!  Dry-run errors detected"
        CERT_ISSUES=$((CERT_ISSUES+1))
    else
        ok "Certbot dry-run completed"
        result "Certbot Renewal" "OK  Completed"
    fi

    # List all certs and check expiry dates
    info "Checking certificate expiry dates..."
    CERTBOT_CERTS=$($SUDO certbot certificates 2>/dev/null)
    if [[ -n "$CERTBOT_CERTS" ]]; then
        # Parse each domain and expiry
        while IFS= read -r line; do
            if echo "$line" | grep -q "Domains:"; then
                CURRENT_DOMAIN=$(echo "$line" | awk '{print $2}')
            fi
            if echo "$line" | grep -q "Expiry Date:"; then
                EXPIRY_STR=$(echo "$line" | grep -oP '\d{4}-\d{2}-\d{2}')
                if [[ -n "$EXPIRY_STR" ]]; then
                    EXPIRY_EPOCH=$(date -d "$EXPIRY_STR" +%s 2>/dev/null || echo "0")
                    NOW_EPOCH=$(date +%s)
                    DAYS_LEFT=$(( (EXPIRY_EPOCH - NOW_EPOCH) / 86400 ))
                    CERT_COUNT=$((CERT_COUNT+1))
                    if (( DAYS_LEFT <= 0 )); then
                        err "EXPIRED certificate for ${CURRENT_DOMAIN:-unknown}: expired $EXPIRY_STR"
                        result "Cert: ${CURRENT_DOMAIN:-unknown}" "XX  EXPIRED ($EXPIRY_STR)"
                        CERT_ISSUES=$((CERT_ISSUES+1))
                    elif (( DAYS_LEFT <= CERT_WARN_DAYS )); then
                        warn "Certificate for ${CURRENT_DOMAIN:-unknown} expires in $DAYS_LEFT days ($EXPIRY_STR)"
                        result "Cert: ${CURRENT_DOMAIN:-unknown}" "!!  Expires in $DAYS_LEFT days"
                        CERT_ISSUES=$((CERT_ISSUES+1))
                    else
                        ok "Certificate for ${CURRENT_DOMAIN:-unknown}: $DAYS_LEFT days remaining ($EXPIRY_STR)"
                        result "Cert: ${CURRENT_DOMAIN:-unknown}" "OK  $DAYS_LEFT days remaining"
                    fi
                fi
            fi
        done <<< "$CERTBOT_CERTS"
    else
        info "No certbot-managed certificates found"
        result "Certbot Certs" "OK  None found"
    fi
else
    info "Certbot not installed -- skipping certificate check"
    result "SSL Certificates" "OK  Certbot not installed"
fi

# Also check common cert locations if certbot isn't used.
# Note: /etc/ssl/private holds private keys, not certs, so it's intentionally
# excluded; /etc/ssl/certs/*.pem covers manually installed certs.
if [[ $CERT_COUNT -eq 0 ]] && command -v openssl &>/dev/null; then
    for CERT_PATH in /etc/nginx/ssl/*.crt /etc/nginx/ssl/*.pem \
                     /etc/apache2/ssl/*.crt /etc/ssl/certs/*.pem; do
        [[ -f "$CERT_PATH" ]] || continue
        EXPIRY_STR=$(openssl x509 -enddate -noout -in "$CERT_PATH" 2>/dev/null             | cut -d= -f2)
        if [[ -n "$EXPIRY_STR" ]]; then
            EXPIRY_EPOCH=$(date -d "$EXPIRY_STR" +%s 2>/dev/null || echo "0")
            NOW_EPOCH=$(date +%s)
            DAYS_LEFT=$(( (EXPIRY_EPOCH - NOW_EPOCH) / 86400 ))
            CERT_COUNT=$((CERT_COUNT+1))
            CERT_NAME=$(basename "$CERT_PATH")
            if (( DAYS_LEFT <= 0 )); then
                err "EXPIRED certificate: $CERT_NAME"
                result "Cert: $CERT_NAME" "XX  EXPIRED"
                CERT_ISSUES=$((CERT_ISSUES+1))
            elif (( DAYS_LEFT <= CERT_WARN_DAYS )); then
                warn "Certificate $CERT_NAME expires in $DAYS_LEFT days"
                result "Cert: $CERT_NAME" "!!  Expires in $DAYS_LEFT days"
                CERT_ISSUES=$((CERT_ISSUES+1))
            else
                ok "Certificate $CERT_NAME: $DAYS_LEFT days remaining"
                result "Cert: $CERT_NAME" "OK  $DAYS_LEFT days remaining"
            fi
        fi
    done
fi

if (( CERT_COUNT == 0 )); then
    info "No certificates found to check"
elif (( CERT_ISSUES == 0 )); then
    ok "All $CERT_COUNT certificate(s) are healthy"
fi

# =============================================================================
#  7. HEALTH SNAPSHOT (after)
# =============================================================================
section "7 . System Health Snapshot (after)"

info "Disk usage after cleanup:"
while IFS= read -r line; do
    info "$line"
done < <(df -h --output=source,size,used,avail,pcent,target -x tmpfs -x devtmpfs 2>/dev/null | tail -n +2)

MEM_AFTER_USED=$(free -m | awk '/^Mem:/{print $3}')
MEM_AFTER_TOTAL=$(free -m | awk '/^Mem:/{print $2}')
MEM_AFTER_PCT=$(awk "BEGIN{printf \"%.0f\", ($MEM_AFTER_USED/$MEM_AFTER_TOTAL)*100}")
info "Memory after: ${MEM_AFTER_USED}MB / ${MEM_AFTER_TOTAL}MB (${MEM_AFTER_PCT}%)"

DISK_AFTER=$(df -h / | tail -1 | awk '{print $3 " used / " $2 " ("$5")"}')
ok "Health snapshot complete"
result "Disk (after)" "$DISK_AFTER"
result "Memory (after)" "${MEM_AFTER_USED}MB / ${MEM_AFTER_TOTAL}MB (${MEM_AFTER_PCT}%)"

# =============================================================================
#  8. FINAL REPORT
# =============================================================================
section "8 . Maintenance Report"

FINISH_TIME=$(date '+%Y-%m-%d %H:%M:%S')

# Build and print the report directly (no subshell, so we can't silently fail).
# Output goes to stdout (terminal), log file, and report file simultaneously.

# Helper: colorize a status string based on its prefix (OK/!!/XX/[ERROR]/[OK])
# Takes 1 arg: the string. Returns the same string wrapped in ANSI color codes.
colorize_status() {
    local s="$1"
    # No -e needed because color vars use $'...' which contains real escape chars
    if [[ "$s" == OK* ]] || [[ "$s" == "[OK]"* ]]; then
        printf '%s%s%s' "$GREEN" "$s" "$RESET"
    elif [[ "$s" == "!!"* ]] || [[ "$s" == "[WARN]"* ]]; then
        printf '%s%s%s' "$YELLOW" "$s" "$RESET"
    elif [[ "$s" == XX* ]] || [[ "$s" == "[ERROR]"* ]]; then
        printf '%s%s%s' "$RED" "$s" "$RESET"
    else
        printf '%s' "$s"
    fi
}

# print_report has two modes:
#   $1="color"  -> colorize status text for terminal
#   $1="plain"  -> no colors, for the log/report files
print_report() {
    local mode="${1:-plain}"
    echo "+==============================================================+"
    echo "|                   VPS MAINTENANCE REPORT                     |"
    echo "+==============================================================+"
    printf "|  Host     : %-48s |\n" "$(hostname -f 2>/dev/null || hostname)"
    printf "|  Started  : %-48s |\n" "$TIMESTAMP"
    printf "|  Finished : %-48s |\n" "$FINISH_TIME"
    printf "|  Kernel   : %-48s |\n" "$(uname -r)"
    echo "+==============================================================+"
    echo "|  TASK RESULTS                                                |"
    echo "+==============================================================+"
    if [[ ${#RESULT_ORDER[@]} -gt 0 ]]; then
        for key in "${RESULT_ORDER[@]}"; do
            local val="${RESULTS[$key]:-?}"
            if [[ "$mode" == "color" ]]; then
                # Print with ANSI codes -- but printf %-35s would count the codes
                # toward width, so we pad first, then colorize the whole field
                local padded
                padded=$(printf "%-35s" "$val")
                printf "|  %-22s : %s |\n" "$key" "$(colorize_status "$padded")"
            else
                printf "|  %-22s : %-35s |\n" "$key" "$val"
            fi
        done
    else
        echo "|  (no task results recorded)                                  |"
    fi
    echo "+==============================================================+"
    printf "|  Warnings : %-48s |\n" "$WARNINGS"
    printf "|  Errors   : %-48s |\n" "$ERRORS"
    echo "+==============================================================+"
    local status_text
    if (( ERRORS > 0 )); then
        status_text="[ERROR]  COMPLETED WITH ERRORS"
    elif (( WARNINGS > 0 )); then
        status_text="[WARN]   COMPLETED WITH WARNINGS"
    else
        status_text="[OK]     ALL CLEAR"
    fi
    if [[ "$mode" == "color" ]]; then
        local padded
        padded=$(printf "%-48s" "$status_text")
        printf "|  STATUS   : %s |\n" "$(colorize_status "$padded")"
    else
        printf "|  STATUS   : %-48s |\n" "$status_text"
    fi
    echo "+==============================================================+"
    printf "|  Log file : %-48s |\n" "$LOG_FILE"
    printf "|  Report   : %-48s |\n" "$REPORT_FILE"
    echo "+==============================================================+"
    echo "|  To review this run:                                         |"
    printf "|    cat %-54s |\n" "$LOG_FILE"
    echo "|  To review all past reports:                                 |"
    echo "|    ls -lt /var/log/vps_maintenance/                          |"
    echo "+==============================================================+"
}

# Terminal gets color, files get plain text (so log files don't have ANSI junk)
print_report color
print_report plain >> "$LOG_FILE"
print_report plain | $SUDO tee "$REPORT_FILE" > /dev/null

log ""
# Restore terminal to a sane state regardless of what happened during the run
stty sane 2>/dev/null || true
tput cnorm 2>/dev/null || true  # restore cursor if it was hidden

if (( ERRORS > 0 )); then
    log "${RED}${BOLD}Maintenance finished with $ERRORS error(s). Review the log above.${RESET}"
    exit 1
elif (( WARNINGS > 0 )); then
    log "${YELLOW}${BOLD}Maintenance finished with $WARNINGS warning(s). Review items above.${RESET}"
    exit 0
else
    log "${GREEN}${BOLD}Maintenance complete -- everything looks healthy!${RESET}"
    exit 0
fi
