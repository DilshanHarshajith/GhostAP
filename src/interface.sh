#!/bin/bash

configure_interface() {
    # If the user already specified an interface, infer AP mode directly from
    # it instead of asking — the interface type tells us which mode applies.
    # --eth-ap still wins if explicitly passed alongside -i.
    if [[ -n "${ARG[INTERFACE]}" && -z "${ARG[ETHERNET_MODE]}" ]]; then
        if [[ -e "/sys/class/net/${DEFAULTS[INTERFACE]}/wireless" ]]; then
            DEFAULTS[ETHERNET_MODE]=false
        else
            DEFAULTS[ETHERNET_MODE]=true
            log "Interface ${DEFAULTS[INTERFACE]} has no wireless capability — enabling Ethernet AP mode automatically."
        fi
    elif [[ "${INTERACTIVE_MODE}" == true && -z "${ARG[ETHERNET_MODE]}" ]]; then
        local eth_default="N" eth_prompt="Use ethernet AP mode? (y/N): "
        if [[ "${DEFAULTS[ETHERNET_MODE]}" == true ]]; then
            eth_default="Y"
            eth_prompt="Use ethernet AP mode? (Y/n): "
        fi
        ui_ask_bool eth_mode_input "${eth_prompt}" DEFAULTS[ETHERNET_MODE] "${eth_default}" || return $?
        if [[ "${eth_mode_input}" =~ ^[Yy]$ ]]; then
            DEFAULTS[ETHERNET_MODE]=true
            log "Ethernet AP mode enabled."
        fi
    fi

    if [[ "${DEFAULTS[ETHERNET_MODE]}" == true ]]; then
        _configure_ethernet_interface
    else
        _configure_wireless_interface
    fi
}

_configure_wireless_interface() {
    log "Configuring wireless interface..."

    local interfaces
    mapfile -t interfaces < <(get_wireless_interfaces)

    # Use preset/CLI interface when it exists and matches this mode (interactive or not).
    if [[ -z "${ARG[INTERFACE]}" && -n "${DEFAULTS[INTERFACE]}" ]]; then
        if ip link show "${DEFAULTS[INTERFACE]}" >/dev/null 2>&1; then
            if [[ -e "/sys/class/net/${DEFAULTS[INTERFACE]}/wireless" ]]; then
                log "Using configured wireless interface: ${DEFAULTS[INTERFACE]}"
                return 0
            fi
            warn "Configured interface ${DEFAULTS[INTERFACE]} is not wireless; selecting a wireless interface."
            DEFAULTS[INTERFACE]=""
        else
            warn "Configured interface ${DEFAULTS[INTERFACE]} was not found on this system."
            DEFAULTS[INTERFACE]=""
        fi
    fi

    if [[ -n "${ARG[INTERFACE]}" ]]; then
        log "Using specified interface: ${DEFAULTS[INTERFACE]}"
    elif [[ ${INTERACTIVE_MODE} == true || -t 0 ]]; then
        if [[ ${#interfaces[@]} -eq 0 ]]; then
            error "No wireless interface found or specified. Use -i <interface>"
        fi
        local iface_default=""
        local i
        for i in "${!interfaces[@]}"; do
            if [[ "${interfaces[$i]}" == "${DEFAULTS[INTERFACE]}" ]]; then
                iface_default="$((i+1))"
                break
            fi
        done
        if [[ -n "${iface_default}" ]]; then
            select_from_list DEFAULTS[INTERFACE] "Select wireless interface:" "${iface_default}" "${interfaces[@]}" || return $?
        else
            select_from_list DEFAULTS[INTERFACE] "Select wireless interface:" "${interfaces[@]}" || return $?
        fi
        log "Selected interface: ${DEFAULTS[INTERFACE]}"
    else
        local auto_interface
        auto_interface=$(get_wireless_interfaces | head -n 1)
        if [[ -n "${auto_interface}" ]]; then
            DEFAULTS[INTERFACE]="${auto_interface}"
            warn "No wireless interface specified/found. Automatically selected: ${DEFAULTS[INTERFACE]}"
        else
            error "No wireless interface found or specified. Use -i <interface>"
        fi
    fi

    if ! ip link show "${DEFAULTS[INTERFACE]}" >/dev/null 2>&1; then
        error "Interface ${DEFAULTS[INTERFACE]} not found"
    fi

    if [[ ! -e "/sys/class/net/${DEFAULTS[INTERFACE]}/wireless" ]]; then
        warn "Interface ${DEFAULTS[INTERFACE]} may not be a wireless interface"
    fi
}

_configure_ethernet_interface() {
    log "Configuring ethernet interface (Ethernet AP mode)..."

    local interfaces
    mapfile -t interfaces < <(get_ethernet_interfaces)

    # Use preset/CLI interface when it exists and matches this mode (interactive or not).
    if [[ -z "${ARG[INTERFACE]}" && -n "${DEFAULTS[INTERFACE]}" ]]; then
        if ip link show "${DEFAULTS[INTERFACE]}" >/dev/null 2>&1; then
            if [[ ! -e "/sys/class/net/${DEFAULTS[INTERFACE]}/wireless" ]]; then
                log "Using configured ethernet interface: ${DEFAULTS[INTERFACE]}"
                return 0
            fi
            warn "Configured interface ${DEFAULTS[INTERFACE]} is wireless; selecting an ethernet interface."
            DEFAULTS[INTERFACE]=""
        else
            warn "Configured interface ${DEFAULTS[INTERFACE]} was not found on this system."
            DEFAULTS[INTERFACE]=""
        fi
    fi

    if [[ -n "${ARG[INTERFACE]}" ]]; then
        log "Using specified ethernet interface: ${DEFAULTS[INTERFACE]}"
    elif [[ ${INTERACTIVE_MODE} == true || -t 0 ]]; then
        if [[ ${#interfaces[@]} -eq 0 ]]; then
            error "No ethernet interface found. Use -i <interface>"
        fi
        local iface_default=""
        local i
        for i in "${!interfaces[@]}"; do
            if [[ "${interfaces[$i]}" == "${DEFAULTS[INTERFACE]}" ]]; then
                iface_default="$((i+1))"
                break
            fi
        done
        if [[ -n "${iface_default}" ]]; then
            select_from_list DEFAULTS[INTERFACE] "Select ethernet interface (facing downstream router or directly connected PC):" "${iface_default}" "${interfaces[@]}" || return $?
        else
            select_from_list DEFAULTS[INTERFACE] "Select ethernet interface (facing downstream router or directly connected PC):" "${interfaces[@]}" || return $?
        fi
        log "Selected interface: ${DEFAULTS[INTERFACE]}"
    else
        local auto_interface
        auto_interface=$(get_ethernet_interfaces | head -n 1)
        if [[ -n "${auto_interface}" ]]; then
            DEFAULTS[INTERFACE]="${auto_interface}"
            warn "No ethernet interface specified/found. Automatically selected: ${DEFAULTS[INTERFACE]}"
        else
            error "No ethernet interface found. Use -i <interface>"
        fi
    fi

    if ! ip link show "${DEFAULTS[INTERFACE]}" >/dev/null 2>&1; then
        error "Interface ${DEFAULTS[INTERFACE]} not found"
    fi

    # Sanity check: warn if user accidentally picked a wireless iface in eth mode
    if [[ -e "/sys/class/net/${DEFAULTS[INTERFACE]}/wireless" ]]; then
        warn "Interface ${DEFAULTS[INTERFACE]} appears to be wireless, but --eth-ap mode was selected."
        warn "This is unusual. Continue only if you know what you are doing."
    fi

    log "Ethernet AP interface set to: ${DEFAULTS[INTERFACE]}"
}

configure_mac_in_interactive() {
    [[ "${DEFAULTS[ETHERNET_MODE]}" == false ]] || return 0
    if [[ ${INTERACTIVE_MODE} == true ]]; then
        if [[ -z "${ARG[MAC]}" && "${DEFAULTS[CLONE]}" != true ]]; then
            ui_commit_next _ui_commit_copy DEFAULTS[MAC]
            ui_ask user_mac "Custom MAC address for AP (leave blank for default): " "${DEFAULTS[MAC]}" \
                _ui_validate_mac_or_blank "Invalid MAC address format (expected XX:XX:XX:XX:XX:XX)" || return $?
            if [[ -n "${user_mac}" ]]; then
                if validate_mac "${user_mac}"; then
                    DEFAULTS[MAC]="${user_mac}"
                    log "Custom MAC address set: ${DEFAULTS[MAC]}"
                else
                    warn "Invalid MAC address format. Using default."
                fi
            fi
        fi
    fi
}


configure_clone(){
    local rc
    [[ "${DEFAULTS[ETHERNET_MODE]}" == false ]] || return 0

    if [[ ${INTERACTIVE_MODE} == true ]]; then
        if [[ -z "${ARG[CLONE]}" ]]; then
            local clone_default="N" clone_prompt="Enable interface cloning? (y/N): "
            if [[ "${DEFAULTS[CLONE]}" == true ]]; then clone_default="Y"; clone_prompt="Enable interface cloning? (Y/n): "; fi
            ui_ask_bool enable_clone "${clone_prompt}" DEFAULTS[CLONE] "${clone_default}" || return $?
            if [[ "${enable_clone}" =~ ^[Yy]$ ]]; then
                DEFAULTS[CLONE]=true
                log "Interface cloning enabled."
            elif [[ "${enable_clone}" =~ ^[Nn]$ ]]; then
                DEFAULTS[CLONE]=false
            fi
        fi
    fi

    [[ "${DEFAULTS[CLONE]}" == true ]] || return 0
    log "Configuring interface cloning..."

    # An explicit target was already given (--clone "SSID", or loaded from
    # a saved config) — resolve it directly via a scan instead of asking.
    if [[ -n "${ARG[CLONE_SSID]:-}" || -n "${DEFAULTS[CLONE_SSID]}" ]]; then
        local target="${DEFAULTS[CLONE_SSID]}"
        log "Using specified Access Point for cloning: ${target}"
        if configure_clone_resolve_target "${target}"; then
            return 0
        fi
        error "Clone target '${target}' was not found in range on ${DEFAULTS[INTERFACE]}." \
              "Ensure the target AP is in range and try again."
    fi

    if [[ "${INTERACTIVE_MODE}" == true ]]; then
        ui_ask live_answer "Run a live scan (SSID, channel, security, signal) to help pick a target? (y/N): " "N" || return $?
        if [[ "${live_answer}" =~ ^[Yy]$ ]]; then
            configure_clone_live_scan
            rc=$?
            (( rc == 3 )) && return 3
            (( rc == 0 )) && return 0
        fi

        configure_clone_quick_scan
        rc=$?
        (( rc == 3 )) && return 3
        (( rc == 0 )) && return 0

        warn "No Access Point specified for cloning, skipping interface cloning"
        DEFAULTS[CLONE]=false
        return 0
    fi

    # Non-interactive, no explicit SSID — nothing to scan for automatically.
    warn "No Access Point specified for cloning, skipping interface cloning"
    DEFAULTS[CLONE]=false
}