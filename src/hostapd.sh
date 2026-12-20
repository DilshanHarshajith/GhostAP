#!/bin/bash

configure_hostapd() {
    # In Ethernet AP mode hostapd is not used — there's no radio for GhostAP to
    # manage. The port either faces a downstream router (its own radio serves
    # the WiFi clients) or a single PC connected directly via ethernet cable.
    if [[ "${DEFAULTS[ETHERNET_MODE]}" == true ]]; then
        log "Ethernet AP mode: skipping hostapd (radio provided by downstream router)."
        return 0
    fi

    log "Configuring hostapd..."
    
    local config_file="${HOSTAPD_CONF}"

    local ssid="${DEFAULTS[SSID]}"
    local channel="${DEFAULTS[CHANNEL]}"
    local security="${DEFAULTS[SECURITY]}"
    local password="${DEFAULTS[PASSWORD]}"
    
    if [[ "${INTERACTIVE_MODE}" == true ]]; then
        if [[ "${DEFAULTS[CLONE]}" != "true" ]]; then
            if [[ -z "${ARG[SSID]}" ]]; then
                ui_commit_next _ui_commit_copy DEFAULTS[SSID]
                ui_ask user_input "SSID [${ssid}]: " "${ssid}" || return $?
                ssid="${user_input:-${ssid}}"
            fi

            if [[ -z "${ARG[CHANNEL]}" ]]; then
                ui_commit_next _ui_commit_copy DEFAULTS[CHANNEL]
                ui_ask channel "Channel [${channel}]: " "${channel}" validate_channel \
                    "Invalid channel. 2.4GHz: 1-14 | 5GHz: 36/40/44/48/52/56/60/64/100-144/149-165" || return $?
            fi

            if [[ -z "${ARG[SECURITY]}" ]]; then
                declare -A SECURITY_MAP=(
                    ["Open (no password)"]="open"
                    ["WPA2-PSK (password)"]="wpa2"
                    ["WPA3-SAE (WPA3)"]="wpa3"
                )
                local sec_default=1
                case "${security}" in
                    open) sec_default=1 ;;
                    wpa2) sec_default=2 ;;
                    wpa3) sec_default=3 ;;
                esac
                ui_commit_next _ui_commit_security
                select_from_list sec_choice "Security type:" "${sec_default}" "Open (no password)" "WPA2-PSK (password)" "WPA3-SAE (WPA3)" || return $?
                security="${SECURITY_MAP[${sec_choice}]}"
            fi
        fi

        # Password prompt runs for clones too, since a cloned WPA2/WPA3
        # network still needs a real password — it just can't come from the scan.
        if [[ -z "${ARG[PASSWORD]}" && "${security}" != "open" && -z "${password}" ]]; then
            ui_commit_next _ui_commit_copy DEFAULTS[PASSWORD]
            ui_ask password "Password for '${ssid}' (8-63 characters): " "${password}" \
                _ui_validate_password_length "Password must be 8-63 characters long" true || return $?
        fi

        DEFAULTS[SECURITY]="${security}"
        DEFAULTS[PASSWORD]="${password}"
    else
        # Non-Interactive Mode Validation
        if [[ "${DEFAULTS[CLONE]}" != "true" ]]; then
            [[ -n "${DEFAULTS[SSID]}" ]] || error "SSID is required in non-interactive mode (use -s or --ssid)"
            [[ -n "${DEFAULTS[CHANNEL]}" ]] || error "Channel is required in non-interactive mode (use -c or --channel)"
            [[ -n "${DEFAULTS[SECURITY]}" ]] || error "Security type is required in non-interactive mode (use --security)"
            
            if [[ "${DEFAULTS[SECURITY]}" != "open" ]]; then
                [[ -n "${DEFAULTS[PASSWORD]}" ]] || error "Password is required for ${DEFAULTS[SECURITY]} in non-interactive mode (use --password)"
            fi
        fi
    fi
    
    if ! validate_channel "${DEFAULTS[CHANNEL]}"; then
        error "Invalid channel: ${DEFAULTS[CHANNEL]}. 2.4GHz: 1-14 | 5GHz: 36/40/44/48/52/56/60/64/100-144/149-165"
    fi

    if [[ ! "${DEFAULTS[SECURITY]}" =~ ^(open|wpa2|wpa3)$ ]]; then
        error "Invalid security type: ${DEFAULTS[SECURITY]} (must be open/wpa2/wpa3)"
    fi

    if [[ "${DEFAULTS[SECURITY]}" != "open" && (${#DEFAULTS[PASSWORD]} -lt 8 || ${#DEFAULTS[PASSWORD]} -gt 63) ]]; then
        error "Invalid password length: must be 8-63 characters for WPA2/WPA3"
    fi

    if [[ "${DEFAULTS[SECURITY]}" == "open" ]]; then
        DEFAULTS[PASSWORD]=""
    fi

    if [[ -z "${ARG[SSID]}" ]]; then
        DEFAULTS[SSID]="${ssid}"
    fi

    if [[ -z "${ARG[CHANNEL]}" ]]; then
        DEFAULTS[CHANNEL]="${channel}"
    fi

    if [[ -z "${ARG[SECURITY]}" ]]; then
        DEFAULTS[SECURITY]="${security}"
    fi

    if [[ -z "${ARG[PASSWORD]}" ]]; then
        DEFAULTS[PASSWORD]="${password}"
    fi

    local band
    band=$(get_channel_band "${channel}")

    # Build band-specific hostapd directives
    local band_conf
    if [[ "${band}" == "5" ]]; then
        band_conf="hw_mode=a
ieee80211n=1
ieee80211ac=1
wmm_enabled=1
ht_capab=[HT40+][SHORT-GI-20][SHORT-GI-40]
vht_capab=[SHORT-GI-80][SU-BEAMFORMEE]
vht_oper_chwidth=1"
    else
        band_conf="hw_mode=g
ieee80211n=1
wmm_enabled=1
ht_capab=[HT40][SHORT-GI-20][DSSS_CCK-40]"
    fi

    cat > "${config_file}" << EOF
interface=${DEFAULTS[INTERFACE]}
driver=nl80211
ssid=${ssid}
channel=${channel}
$( [[ -n "${DEFAULTS[MAC]}" ]] && echo "bssid=${DEFAULTS[MAC]}" )
${band_conf}
macaddr_acl=0
auth_algs=1
ignore_broadcast_ssid=0
country_code=US
ieee80211d=1
ieee80211h=1
EOF

    case "${security}" in
        "wpa2")
            cat >> "${config_file}" << EOF
wpa=2
wpa_passphrase=${password}
wpa_key_mgmt=WPA-PSK
rsn_pairwise=CCMP
EOF
            ;;
        "wpa3")
            cat >> "${config_file}" << EOF
wpa=3
wpa_key_mgmt=SAE
sae_password=${password}
rsn_pairwise=CCMP
ieee80211w=2
EOF
            ;;
        "open")
            ;;
    esac
    log "Hostapd configured: SSID='${ssid}', Channel=${channel} (${band}GHz), Security=${security}"

    # Warn about DFS channels — they require a CAC period before the AP broadcasts
    if is_dfs_channel "${channel}"; then
        warn "Channel ${channel} is a DFS channel. hostapd will perform a radar"
        warn "Channel Availability Check (CAC) of up to 60 seconds before the AP"
        warn "becomes visible to clients. This is normal — please wait."
    fi
}