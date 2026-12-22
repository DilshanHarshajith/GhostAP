#!/bin/bash

# Record the AP interface's admin link state and global addresses before
# GhostAP flushes and reassigns them, so cleanup can restore the host's
# original state instead of leaving the AP IP and link up.
_snapshot_interface_state() {
    local iface="$1"
    _GHOSTAP_IFACE_WAS_UP=""
    _GHOSTAP_IFACE_ORIG_ADDRS=()

    if [[ -r "/sys/class/net/${iface}/flags" ]]; then
        local flags
        flags=$(<"/sys/class/net/${iface}/flags")
        (( flags & 1 )) && _GHOSTAP_IFACE_WAS_UP=true || _GHOSTAP_IFACE_WAS_UP=false
    else
        local link_line
        link_line=$(ip -o link show dev "${iface}" 2>/dev/null) || return 0
        if [[ "${link_line}" =~ \<([^>]+)\> ]]; then
            [[ ",${BASH_REMATCH[1]}," == *",UP,"* ]] && _GHOSTAP_IFACE_WAS_UP=true || _GHOSTAP_IFACE_WAS_UP=false
        fi
    fi

    local line
    local -a fields
    while IFS= read -r line; do
        read -r -a fields <<< "${line}"
        local addr="${fields[3]:-}"
        [[ -n "${addr}" ]] || continue
        local add_cmd="ip addr add ${addr}"
        if [[ "${fields[4]:-}" == "brd" && -n "${fields[5]:-}" ]]; then
            add_cmd+=" brd ${fields[5]}"
        fi
        _GHOSTAP_IFACE_ORIG_ADDRS+=("${add_cmd} dev ${iface}")
    done < <(ip -o addr show dev "${iface}" scope global 2>/dev/null)
}

start_services() {
    log "Starting services..."

    _snapshot_interface_state "${DEFAULTS[INTERFACE]}"
    _GHOSTAP_INTERFACE_TOUCHED=true
    if command -v nmcli >/dev/null; then
        if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet NetworkManager 2>/dev/null; then
            _GHOSTAP_NM_WAS_ACTIVE=true
        fi
        if nmcli device set "${DEFAULTS[INTERFACE]}" managed no 2>/dev/null; then
            _GHOSTAP_NM_DISABLED=true
        else
            warn "Failed to disable NetworkManager for ${DEFAULTS[INTERFACE]}"
        fi
    fi
    
    local retry_count=0
    while [[ ${retry_count} -lt 3 ]]; do
        ip link set "${DEFAULTS[INTERFACE]}" down 2>/dev/null || true
        sleep 1
        
        if ip addr flush dev "${DEFAULTS[INTERFACE]}" && ip addr add "192.168.${DEFAULTS[SUBNET]}.1/24" dev "${DEFAULTS[INTERFACE]}" && ip link set "${DEFAULTS[INTERFACE]}" up; then
            sleep 2
            if ip addr show "${DEFAULTS[INTERFACE]}" | grep -q "192.168.${DEFAULTS[SUBNET]}.1"; then
                break
            fi
        fi
        
        ((retry_count++))
        warn "Interface configuration attempt ${retry_count} failed, retrying..."
        sleep 2
    done
    
    if [[ ${retry_count} -eq 3 ]]; then
        error "Failed to configure interface ${DEFAULTS[INTERFACE]} after 3 attempts"
    fi
    
    log "Interface ${DEFAULTS[INTERFACE]} configured with IP 192.168.${DEFAULTS[SUBNET]}.1"

    # ── hostapd ────────────────────────────────────────────────────────────────
    if [[ "${DEFAULTS[ETHERNET_MODE]}" == true ]]; then
        log "Ethernet AP mode: skipping hostapd startup (no radio to manage — downstream router or directly connected PC)."
    else
        pkill -f "hostapd.*${HOSTAPD_CONF}" 2>/dev/null || true
        sleep 1
        for i in {1..5}; do
            if ! pgrep -f "hostapd.*${HOSTAPD_CONF}" >/dev/null; then
                break
            fi
            warn "Waiting for previous hostapd to exit..."
            sleep 1
        done

        log "Starting hostapd..."
        local hostapd_log="${HOSTAPD_LOG}"
        
        if ! hostapd -B -f "${hostapd_log}" "${HOSTAPD_CONF}"; then
            error "Failed to start hostapd. Check ${hostapd_log} for details."
        fi

        local hostapd_pid
        hostapd_pid=$(pgrep -f "hostapd.*${HOSTAPD_CONF}" | head -1)
        if [[ -z "${hostapd_pid}" ]]; then
            error "Hostapd failed to start properly"
        fi
        PIDS+=("${hostapd_pid}")

        if is_dfs_channel "${DEFAULTS[CHANNEL]}"; then
            log "DFS channel detected — waiting for CAC to complete (up to 70s)..."
            local elapsed=0
            local cac_done=false
            while ((elapsed < 70)); do
                if grep -q "AP-ENABLED\|interface.*enabled" "${hostapd_log}" 2>/dev/null; then
                    cac_done=true
                    break
                fi
                if ! kill -0 "${hostapd_pid}" 2>/dev/null; then
                    error "Hostapd died during CAC. Check ${hostapd_log} for details."
                fi
                sleep 2
                ((elapsed += 2))
            done
            if [[ "${cac_done}" == true ]]; then
                log "CAC complete. Hostapd started with PID: ${hostapd_pid}"
            else
                warn "CAC timed out after ${elapsed}s — AP may still be starting. Check ${hostapd_log}"
            fi
        else
            sleep 3
            if ! kill -0 "${hostapd_pid}" 2>/dev/null; then
                error "Hostapd failed to start properly"
            fi
            log "Hostapd started with PID: ${hostapd_pid}"
        fi
    fi
    # ── end hostapd ────────────────────────────────────────────────────────────
    
    log "Starting dnsmasq..."
    local dnsmasq_log="${DNSMASQ_LOG}"
    
    if ! dnsmasq -C "${DNSMASQ_CONF}" --pid-file="${DNSMASQ_PID_FILE}" --log-facility="${dnsmasq_log}"; then
        error "Failed to start dnsmasq"
    fi
    
    if [[ -f "${DNSMASQ_PID_FILE}" ]]; then
        local dnsmasq_pid
        dnsmasq_pid=$(<"${DNSMASQ_PID_FILE}")
        PIDS+=("${dnsmasq_pid}")
        log "Dnsmasq started with PID: ${dnsmasq_pid}"
    else
        warn "Could not find dnsmasq PID file"
    fi

    log "Applying iptables rules..."
    for rule in "${IPTABLES_RULES[@]}"; do
        debug "Executing rule: ${rule}"
        if ! _run_iptables_rule "${rule}" 2>/dev/null; then
            warn "Failed to add iptables rule: ${rule}"
        else
            log "Added iptables rule: ${rule}"
            local delete_rule="${rule/ -I / -D }"
            delete_rule="${delete_rule/ -A / -D }"
            APPLIED_RULES+=("${delete_rule}")
        fi
    done
}