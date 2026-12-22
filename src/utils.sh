#!/bin/bash

# Logging functions
log() { 
    local timestamp
    timestamp="$(date '+%Y-%m-%d %H:%M:%S')"
    echo "[${timestamp}] $*" >&2
    echo "[${timestamp}] $*" >> "${LOG_FILE}" 2>/dev/null || true
}

error() { 
    log "ERROR: $*"
    cleanup
    exit 1
}

warn() { log "WARNING: $*"; }

debug() {
    [[ "${DEBUG:-}" == "1" ]] && log "DEBUG: $*"
}

# Cleanup function
cleanup() {
    # Prevent re-entrant cleanup (signal arrives while cleanup is running).
    if [[ "${_GHOSTAP_CLEANUP_DONE:-false}" == true ]]; then
        return 0
    fi
    _GHOSTAP_SHUTTING_DOWN=true
    _GHOSTAP_CLEANUP_DONE=true

    log "Starting cleanup process..."
    local cleanup_errors=0
    
    for pid in "${PIDS[@]}"; do
        if [[ -n "${pid}" ]] && kill -0 "${pid}" 2>/dev/null; then
            debug "Killing process ${pid}"
            if ! kill "${pid}" 2>/dev/null; then
                 # If SIGTERM fails, wait a bit then SIGKILL
                 sleep 1
                 if kill -0 "${pid}" 2>/dev/null; then
                     warn "Force killing process ${pid}"
                     kill -9 "${pid}" 2>/dev/null || ((cleanup_errors++))
                 fi
            fi
        fi
    done
    
    cleanup_vpn
    move_capture_file

    # Restore only the interface we actually reconfigured. Flush the AP IP
    # GhostAP assigned and bring the link back only if it was up before we
    # started; otherwise an ethernet AP port stays up with 192.168.<subnet>.1.
    if [[ "${_GHOSTAP_INTERFACE_TOUCHED:-false}" == true && -n "${DEFAULTS[INTERFACE]}" ]]; then
        local iface="${DEFAULTS[INTERFACE]}"
        if ! ip link set "${iface}" down 2>/dev/null; then
            warn "Failed to bring interface ${iface} down"
            ((cleanup_errors++))
        fi
        if [[ "${DEFAULTS[ETHERNET_MODE]}" != true ]] && command -v iw >/dev/null 2>&1; then
            iw dev "${iface}" set type managed 2>/dev/null || warn "Failed to restore managed mode on ${iface}"
        fi
        if ! ip addr flush dev "${iface}" 2>/dev/null; then
            warn "Failed to flush AP addresses from ${iface}"
            ((cleanup_errors++))
        fi

        local cmd
        local -a parts
        for cmd in "${_GHOSTAP_IFACE_ORIG_ADDRS[@]}"; do
            read -r -a parts <<< "${cmd}"
            [[ ${#parts[@]} -gt 0 && "${parts[0]}" == "ip" ]] || continue
            "${parts[@]}" 2>/dev/null || warn "Failed to restore original address on ${iface}: ${cmd}"
        done

        if [[ "${_GHOSTAP_IFACE_WAS_UP:-true}" == true ]]; then
            if ! ip link set "${iface}" up 2>/dev/null; then
                warn "Failed to bring interface ${iface} up"
                ((cleanup_errors++))
            fi
        fi
    fi
    if [[ "${_GHOSTAP_NM_DISABLED:-false}" == true && -n "${DEFAULTS[INTERFACE]}" ]]; then
        if command -v nmcli >/dev/null 2>&1; then
            nmcli device set "${DEFAULTS[INTERFACE]}" managed yes 2>/dev/null || warn "Failed to re-enable NetworkManager management for ${DEFAULTS[INTERFACE]}"
        fi
        if [[ "${_GHOSTAP_NM_WAS_ACTIVE:-false}" == true ]] && command -v systemctl >/dev/null 2>&1; then
            for i in {1..3}; do
                if systemctl restart NetworkManager 2>/dev/null; then
                    break
                elif [[ ${i} -eq 3 ]]; then
                    warn "Failed to restart NetworkManager after 3 attempts"
                    ((cleanup_errors++))
                else
                    sleep 1
                fi
            done
        fi
    fi

    for ((i=${#APPLIED_RULES[@]}-1; i>=0; i--)); do
        debug "Removing iptables rule: ${APPLIED_RULES[i]}"
        _run_iptables_rule "${APPLIED_RULES[i]}" 2>/dev/null || ((cleanup_errors++))
    done

    # Captive portal per-client rules live in GhostAP-owned chains; delete
    # them only when this run actually created the chains.
    if [[ "${_GHOSTAP_CAPTIVE_CHAINS:-false}" == true ]] && command -v iptables >/dev/null 2>&1; then
        iptables -t nat -F GHOSTAP_CAPTIVE_NAT 2>/dev/null || true
        iptables -t nat -X GHOSTAP_CAPTIVE_NAT 2>/dev/null || true
        iptables -F GHOSTAP_CAPTIVE_FWD 2>/dev/null || true
        iptables -X GHOSTAP_CAPTIVE_FWD 2>/dev/null || true
    fi

    # Per-client byte-accounting chain used by the live monitor in
    # Ethernet AP mode (no hostapd/iw station counters there).
    if [[ "${_GHOSTAP_MON_ACCT_CHAINS:-false}" == true ]] && command -v iptables >/dev/null 2>&1; then
        local acct_chain="${MON_ACCT_CHAIN:-GHOSTAP_MON_ACCT}"
        iptables -t filter -D FORWARD -j "${acct_chain}" 2>/dev/null || true
        iptables -t filter -D INPUT -j "${acct_chain}" 2>/dev/null || true
        iptables -t filter -D OUTPUT -j "${acct_chain}" 2>/dev/null || true
        iptables -t filter -F "${acct_chain}" 2>/dev/null || true
        iptables -t filter -X "${acct_chain}" 2>/dev/null || true
    fi

    if [[ "${_GHOSTAP_TC_ADDED:-false}" == true ]] && command -v tc >/dev/null 2>&1 && [[ -n "${DEFAULTS[INTERFACE]}" ]]; then
        tc qdisc del dev "${DEFAULTS[INTERFACE]}" root 2>/dev/null || true
    fi

    if [[ ${EUID} -eq 0 && -n "${ORIGINAL_IP_FORWARD:-}" ]]; then
        sysctl -qw net.ipv4.ip_forward="${ORIGINAL_IP_FORWARD}"
    fi

    rm -rf "${TMP_DIR}"
    
    if [[ ${cleanup_errors} -gt 0 ]]; then
        warn "Cleanup completed with ${cleanup_errors} errors"
    else
        log "Cleanup completed successfully"
    fi
}

# Validation functions
check_root() {
    [[ ${EUID} -eq 0 ]] || error "This script must be run as root (use sudo)"
}

check_dependencies() {
    local deps=(hostapd dnsmasq iw iptables ip)
    local optional_deps=(tshark airodump-ng redsocks python3)

    # If VPN is configured, check for the required client upfront
    if [[ "${DEFAULTS[VPN_ROUTING]}" == true ]]; then
        if [[ "${DEFAULTS[VPN_CONFIG]}" == *.ovpn ]]; then
            optional_deps+=(openvpn)
        elif [[ "${DEFAULTS[VPN_CONFIG]}" == *.conf ]]; then
            optional_deps+=(wg-quick)
        else
            optional_deps+=(openvpn wg-quick)
        fi
    fi
    local missing=()
    local missing_optional=()
    
    for dep in "${deps[@]}"; do
        command -v "${dep}" >/dev/null || missing+=("${dep}")
    done
    
    for dep in "${optional_deps[@]}"; do
        command -v "${dep}" >/dev/null || missing_optional+=("${dep}")
    done
    
    if [[ ${#missing[@]} -gt 0 ]]; then
        local req_packages=""
        for m in "${missing[@]}"; do
            case "$m" in
                iw) req_packages+=" iw" ;;
                ip) req_packages+=" iproute2" ;;
                *) req_packages+=" $m" ;;
            esac
        done
        error "Missing required dependencies: ${missing[*]}. Install with: apt install${req_packages}"
    fi
    
    if [[ ${#missing_optional[@]} -gt 0 ]]; then
        warn "Missing optional dependencies: ${missing_optional[*]}. Some features may be unavailable."
        local opt_packages=""
        for m in "${missing_optional[@]}"; do
            case "$m" in
                tshark) opt_packages+=" tshark" ;;
                airodump-ng) opt_packages+=" aircrack-ng" ;;
                wg-quick) opt_packages+=" wireguard-tools" ;;
                *) opt_packages+=" $m" ;;
            esac
        done
        warn "Install with: apt install${opt_packages}"
    fi
}

validate_ip() {
    local ip="$1"
    [[ ${ip} =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
    local IFS='.'
    local -a octets
    read -r -a octets <<< "${ip}"
    local octet
    for octet in "${octets[@]}"; do
        # Reject non-canonical leading zeros: they are ambiguous (some
        # resolvers parse them as octal) and break arithmetic for values
        # like 08 when read without an explicit base.
        [[ "${octet}" =~ ^(0|[1-9][0-9]{0,2})$ ]] || return 1
        (( 10#${octet} <= 255 )) || return 1
    done
    return 0
}

validate_subnet_octet() {
    local octet="$1"
    [[ ${octet} =~ ^(0|[1-9][0-9]{0,2})$ ]] || return 1
    (( 10#${octet} <= 255 ))
}

# Accept an IPv4 address or a plain DNS hostname (for proxy hosts etc.).
validate_host() {
    local host="$1"
    if validate_ip "${host}"; then
        return 0
    fi
    # Do not let malformed dotted-quad-like strings fall through as hostnames.
    if [[ "${host}" =~ ^[0-9.]+$ ]]; then
        return 1
    fi
    [[ ${#host} -le 253 ]] || return 1
    [[ "${host}" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)*$ ]]
}

validate_channel() {
    local channel="$1"
    [[ "${channel}" =~ ^[0-9]+$ ]] || return 1
    # 2.4GHz: 1-14  |  5GHz: 36-64 (UNII-1/2), 100-144 (UNII-2e), 149-165 (UNII-3)
    if ((channel >= 1 && channel <= 14)); then
        return 0
    elif ((channel >= 36 && channel <= 64 && (channel % 4 == 0))) ||          ((channel >= 100 && channel <= 144 && (channel % 4 == 0))) ||          ((channel >= 149 && channel <= 165 && (channel % 4 == 1 || channel == 165))); then
        return 0
    fi
    return 1
}

# Returns the band for a given channel: "2.4" or "5"
get_channel_band() {
    local channel="$1"
    if ((channel >= 36)); then
        echo "5"
    else
        echo "2.4"
    fi
}

# Returns 0 (true) if channel requires DFS / CAC before broadcasting
is_dfs_channel() {
    local channel="$1"
    ((channel >= 52 && channel <= 144))
}

# Execute a stored iptables rule string without shell evaluation.
# Splits on whitespace into argv and requires the command to be `iptables`,
# so metacharacters in interpolated values are passed as literal arguments
# rather than executed by the shell.
_run_iptables_rule() {
    local rule="$1"
    local -a parts
    read -r -a parts <<< "${rule}"
    [[ ${#parts[@]} -gt 0 && "${parts[0]}" == "iptables" ]] || return 1
    "${parts[@]}"
}

validate_port() {
    local port="$1"
    [[ "${port}" =~ ^[0-9]+$ ]] || return 1
    ((port >= 1 && port <= 65535)) || return 1
    return 0
}

validate_mac() {
    local mac="$1"
    [[ "${mac}" =~ ^([a-fA-F0-9]{2}:){5}[a-fA-F0-9]{2}$ ]] || return 1
    return 0
}

handle_signal() {
    local signal="$1"
    _GHOSTAP_SHUTTING_DOWN=true
    log "Received signal: ${signal}"
    cleanup
    exit 0
}