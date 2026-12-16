#!/usr/bin/env bash
#
# system_health_check.sh - System health and network diagnostics for Linux hosts
#
# Usage:  sudo ./system_health_check.sh [-p] [-h]
#   -p   Also query public IP (contacts a third-party service, so opt-in)
#   -h   Show help
#
# Exit codes: 0 = healthy, 1 = warnings, 2 = failures, 64 = usage error
#
# Tunables (override via environment):
#   CPU_WARN, MEM_WARN, SWAP_WARN, DISK_WARN, INODE_WARN   (percent)
#   LOAD_WARN_RATIO      load1 / core count threshold        (default 1.0)
#   FAILED_SSH_WARN      failed SSH logins in 24h            (default 50)
#   SERVICES             space-separated systemd units to verify
#   PING_TARGET          external host for reachability      (default 1.1.1.1)
#   DNS_TEST_HOST        name used for resolution test       (default example.com)
#   HTTP_TEST_URL        URL used for HTTP test              (default https://www.gnu.org)

set -uo pipefail

# ----------------------------------------------------------------------------
# Configuration
# ----------------------------------------------------------------------------
CPU_WARN=${CPU_WARN:-80}
MEM_WARN=${MEM_WARN:-85}
SWAP_WARN=${SWAP_WARN:-50}
DISK_WARN=${DISK_WARN:-85}
INODE_WARN=${INODE_WARN:-85}
LOAD_WARN_RATIO=${LOAD_WARN_RATIO:-1.0}
FAILED_SSH_WARN=${FAILED_SSH_WARN:-50}
SERVICES=${SERVICES:-}
PING_TARGET=${PING_TARGET:-1.1.1.1}
DNS_TEST_HOST=${DNS_TEST_HOST:-example.com}
HTTP_TEST_URL=${HTTP_TEST_URL:-https://www.gnu.org}

WARNINGS=0
FAILURES=0
PUBLIC_IP=0

# ----------------------------------------------------------------------------
# Output helpers (colour only when attached to a terminal)
# ----------------------------------------------------------------------------
if [[ -t 1 ]]; then
    C_RED=$'\e[31m'; C_YEL=$'\e[33m'; C_GRN=$'\e[32m'; C_BLD=$'\e[1m'; C_RST=$'\e[0m'
else
    C_RED=''; C_YEL=''; C_GRN=''; C_BLD=''; C_RST=''
fi

section() { printf '\n%s== %s ==%s\n' "$C_BLD" "$1" "$C_RST"; }
info()    { printf '  %s\n' "$*"; }
ok()      { printf '  %s[ OK ]%s %s\n' "$C_GRN" "$C_RST" "$*"; }
warn()    { WARNINGS=$((WARNINGS + 1));  printf '  %s[WARN]%s %s\n' "$C_YEL" "$C_RST" "$*"; }
fail()    { FAILURES=$((FAILURES + 1));  printf '  %s[FAIL]%s %s\n' "$C_RED" "$C_RST" "$*"; }
have()    { command -v "$1" >/dev/null 2>&1; }

usage() {
    sed -n '3,9p' "$0" | sed 's/^# \{0,1\}//'
}

# ----------------------------------------------------------------------------
# System
# ----------------------------------------------------------------------------
check_system() {
    section "System"
    info "Host:     $(hostname -f 2>/dev/null || hostname)"
    if [[ -r /etc/os-release ]]; then
        info "OS:       $(. /etc/os-release && echo "$PRETTY_NAME")"
    else
        info "OS:       $(uname -s)"
    fi
    info "Kernel:   $(uname -r)"
    info "Uptime:   $(uptime -p 2>/dev/null || uptime)"

    if [[ -f /var/run/reboot-required ]]; then
        warn "Reboot required: $(cat /var/run/reboot-required 2>/dev/null | head -1)"
    else
        ok "No reboot pending"
    fi
}

check_cpu() {
    section "CPU & Load"
    local cores load1 load5 load15
    cores=$(nproc)
    read -r load1 load5 load15 _ < /proc/loadavg
    info "Load avg: $load1 $load5 $load15  (cores: $cores)"

    if awk -v l="$load1" -v c="$cores" -v r="$LOAD_WARN_RATIO" 'BEGIN{exit !(l/c > r)}'; then
        warn "1-min load ($load1) exceeds ${LOAD_WARN_RATIO} x core count ($cores)"
    else
        ok "Load within capacity"
    fi

    # Sample /proc/stat twice over one second for a real utilisation figure.
    local u1 n1 s1 i1 w1 q1 sq1 st1 u2 n2 s2 i2 w2 q2 sq2 st2 idle total used
    read -r _ u1 n1 s1 i1 w1 q1 sq1 st1 _ < /proc/stat
    sleep 1
    read -r _ u2 n2 s2 i2 w2 q2 sq2 st2 _ < /proc/stat
    idle=$(( (i2 + w2) - (i1 + w1) ))
    total=$(( (u2+n2+s2+i2+w2+q2+sq2+st2) - (u1+n1+s1+i1+w1+q1+sq1+st1) ))
    if (( total > 0 )); then
        used=$(( (100 * (total - idle)) / total ))
        if (( used >= CPU_WARN )); then
            warn "CPU utilisation ${used}% (threshold ${CPU_WARN}%)"
        else
            ok "CPU utilisation ${used}%"
        fi
    fi
}

check_memory() {
    section "Memory"
    local mt ma st sf mem_pct swap_pct
    read -r mt ma st sf < <(awk '
        /^MemTotal:/     {t=$2}
        /^MemAvailable:/ {a=$2}
        /^SwapTotal:/    {s=$2}
        /^SwapFree:/     {f=$2}
        END {print t, a, s+0, f+0}' /proc/meminfo)

    mem_pct=$(( (100 * (mt - ma)) / mt ))
    info "RAM:  $(( (mt - ma) / 1024 )) MiB used of $(( mt / 1024 )) MiB (${mem_pct}%)"
    if (( mem_pct >= MEM_WARN )); then
        warn "Memory usage ${mem_pct}% (threshold ${MEM_WARN}%)"
    else
        ok "Memory usage ${mem_pct}%"
    fi

    if (( st > 0 )); then
        swap_pct=$(( (100 * (st - sf)) / st ))
        info "Swap: $(( (st - sf) / 1024 )) MiB used of $(( st / 1024 )) MiB (${swap_pct}%)"
        if (( swap_pct >= SWAP_WARN )); then
            warn "Swap usage ${swap_pct}% suggests memory pressure"
        else
            ok "Swap usage ${swap_pct}%"
        fi
    else
        info "Swap: none configured"
    fi
}

# Shared logic for df-based disk and inode checks.
check_fs_usage() {
    local flag=$1 threshold=$2 label=$3
    local fs pct mnt pct_num
    while read -r fs _ _ _ pct mnt; do
        pct_num=${pct%\%}
        [[ $pct_num =~ ^[0-9]+$ ]] || continue
        if (( pct_num >= threshold )); then
            warn "$label ${pct} used on ${mnt} (${fs})"
        else
            ok "$label ${pct} used on ${mnt}"
        fi
    done < <(df -P $flag -x tmpfs -x devtmpfs -x squashfs -x overlay -x efivarfs 2>/dev/null | tail -n +2)
}

check_disks() {
    section "Disks"
    check_fs_usage "" "$DISK_WARN" "Disk"
    section "Inodes"
    check_fs_usage "-i" "$INODE_WARN" "Inodes"
}

check_processes() {
    section "Top Processes (by CPU)"
    ps -eo pid,user,pcpu,pmem,comm --sort=-pcpu 2>/dev/null | head -n 6 | sed 's/^/  /'
}

check_services() {
    section "Services"
    if ! have systemctl; then
        info "systemd not detected, skipping service checks"
        return
    fi

    local failed_count failed_list svc state
    failed_list=$(systemctl --failed --no-legend --plain 2>/dev/null | awk '{print $1}')
    failed_count=$(printf '%s' "$failed_list" | grep -c . || true)
    if (( failed_count > 0 )); then
        warn "$failed_count failed systemd unit(s):"
        printf '%s\n' "$failed_list" | sed 's/^/           /'
    else
        ok "No failed systemd units"
    fi

    for svc in $SERVICES; do
        state=$(systemctl is-active "$svc" 2>/dev/null)
        case $state in
            active)   ok   "Service $svc is active" ;;
            inactive) fail "Service $svc is inactive" ;;
            failed)   fail "Service $svc has failed" ;;
            *)        warn "Service $svc state: ${state:-unknown}" ;;
        esac
    done
}

check_security() {
    section "Security Signals"
    if have journalctl; then
        local fails
        fails=$(journalctl -u ssh -u sshd --since "24 hours ago" --no-pager -q 2>/dev/null \
                | grep -cE 'Failed password|Invalid user' || true)
        fails=${fails:-0}
        if (( fails >= FAILED_SSH_WARN )); then
            warn "$fails failed SSH authentication attempts in last 24h"
        else
            ok "$fails failed SSH authentication attempts in last 24h"
        fi
    else
        info "journalctl not available, skipping SSH log analysis"
    fi

    local logged
    logged=$(who 2>/dev/null | wc -l)
    info "Interactive sessions: $logged"

    if have ufw && ufw status 2>/dev/null | grep -q "Status: active"; then
        ok "Firewall: ufw active"
    elif have firewall-cmd && firewall-cmd --state 2>/dev/null | grep -q running; then
        ok "Firewall: firewalld running"
    elif have nft && [[ $(nft list ruleset 2>/dev/null | wc -l) -gt 0 ]]; then
        ok "Firewall: nftables ruleset loaded"
    elif have iptables && [[ $(iptables -S 2>/dev/null | wc -l) -gt 3 ]]; then
        ok "Firewall: iptables rules present"
    else
        warn "No active firewall detected (verify manually; may need root)"
    fi
}

# ----------------------------------------------------------------------------
# Network
# ----------------------------------------------------------------------------
ping_check() {
    local target=$1 label=$2 out loss rtt loss_int
    out=$(ping -c 4 -W 2 -q "$target" 2>/dev/null)
    if ! grep -q 'packet loss' <<<"$out"; then
        fail "$label ($target): ping produced no result (ping missing or blocked)"
        return
    fi
    loss=$(grep -oE '[0-9.]+% packet loss' <<<"$out" | cut -d'%' -f1)
    loss_int=${loss%.*}
    rtt=$(awk -F'/' '/^rtt|^round-trip/{print $5}' <<<"$out")
    if (( loss_int >= 50 )); then
        fail "$label ($target): ${loss}% packet loss"
    elif (( loss_int > 0 )); then
        warn "$label ($target): ${loss}% packet loss, avg ${rtt} ms"
    else
        ok "$label ($target): reachable, avg ${rtt} ms, 0% loss"
    fi
}

check_network() {
    section "Network Interfaces"
    if have ip; then
        ip -br addr 2>/dev/null | sed 's/^/  /'
    else
        info "ip command not found; falling back to ifconfig"
        ifconfig -a 2>/dev/null | sed 's/^/  /'
    fi

    section "Routing & DNS"
    local gw iface
    gw=$(ip route show default 2>/dev/null | awk '/default/{print $3; exit}')
    iface=$(ip route show default 2>/dev/null | awk '/default/{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')
    info "Default gateway: ${gw:-none}  via ${iface:-unknown}"

    local dns
    dns=$(awk '/^nameserver/{print $2}' /etc/resolv.conf 2>/dev/null | paste -sd' ' -)
    info "DNS servers:     ${dns:-none configured}"

    if [[ -n ${gw:-} ]]; then
        ping_check "$gw" "Gateway"
    else
        fail "No default route configured"
    fi

    section "Connectivity"
    ping_check "$PING_TARGET" "Internet"

    if getent hosts "$DNS_TEST_HOST" >/dev/null 2>&1; then
        ok "DNS resolution works for $DNS_TEST_HOST"
    else
        fail "DNS resolution failed for $DNS_TEST_HOST"
    fi

    if have curl; then
        local code
        code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 8 "$HTTP_TEST_URL" 2>/dev/null)
        if [[ $code =~ ^[23] ]]; then
            ok "HTTP(S) to $HTTP_TEST_URL returned $code"
        elif [[ $code == 000 || -z $code ]]; then
            fail "HTTP(S) to $HTTP_TEST_URL failed (no response)"
        else
            warn "HTTP(S) to $HTTP_TEST_URL returned $code"
        fi
    fi

    if (( PUBLIC_IP )) && have curl; then
        info "Public IP: $(curl -fsS --max-time 5 https://api.ipify.org 2>/dev/null || echo 'lookup failed')"
    fi

    section "Listening Ports"
    if have ss; then
        local listen_count
        listen_count=$(ss -tulnH 2>/dev/null | wc -l)
        info "Listening sockets: $listen_count"
        ss -tulnp 2>/dev/null | tail -n +2 | awk '{printf "  %-5s %-24s %s\n", $1, $5, $7}' | head -n 25
    else
        info "ss not available, skipping port listing"
    fi

    section "Connections"
    if have ss; then
        local est
        est=$(ss -tanH state established 2>/dev/null | wc -l)
        info "Established TCP connections: $est"
    fi
}

# ----------------------------------------------------------------------------
# Summary
# ----------------------------------------------------------------------------
summary() {
    section "Summary"
    info "Host: $(hostname)   Time: $(date '+%Y-%m-%d %H:%M:%S %Z')"
    if (( FAILURES > 0 )); then
        printf '  %sCRITICAL%s: %d failure(s), %d warning(s)\n' "$C_RED" "$C_RST" "$FAILURES" "$WARNINGS"
        return 2
    elif (( WARNINGS > 0 )); then
        printf '  %sDEGRADED%s: %d warning(s)\n' "$C_YEL" "$C_RST" "$WARNINGS"
        return 1
    else
        printf '  %sHEALTHY%s: all checks passed\n' "$C_GRN" "$C_RST"
        return 0
    fi
}

# ----------------------------------------------------------------------------
# Main
# ----------------------------------------------------------------------------
main() {
    while getopts ":ph" opt; do
        case $opt in
            p) PUBLIC_IP=1 ;;
            h) usage; exit 0 ;;
            *) usage >&2; exit 64 ;;
        esac
    done

    printf '%sSystem Report%s  -  %s\n' "$C_BLD" "$C_RST" "$(date)"

    check_system
    check_cpu
    check_memory
    check_disks
    check_processes
    check_services
    check_security
    check_network
    summary
}

main "$@"
exit $?
