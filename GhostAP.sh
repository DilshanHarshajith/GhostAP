#!/bin/bash
# GhostAP - A Bash script for creating a WiFi access point with various features

if ((BASH_VERSINFO[0] < 4)); then
    echo "This script requires Bash version 4.0 or newer." >&2
    echo "Your version: ${BASH_VERSION}" >&2
    exit 1
fi

# Determine project root
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC_DIR="${SCRIPT_DIR}/src"

# Source all modules
if [[ -d "${SRC_DIR}" ]]; then
    # globals.sh must be sourced first
    source "${SRC_DIR}/globals.sh" || { echo "Failed to load globals.sh"; exit 1; }
    
    # Source other modules
    for module in utils network config ui interface scan monitor vpn hostapd dnsmasq internet proxy capture captive services; do
        if [[ -f "${SRC_DIR}/${module}.sh" ]]; then
            source "${SRC_DIR}/${module}.sh" || { echo "Failed to load ${module}.sh"; exit 1; }
        else
            echo "Error: Module ${module}.sh not found in ${SRC_DIR}" >&2
            exit 1
        fi
    done
else
    echo "Error: Source directory ${SRC_DIR} not found" >&2
    exit 1
fi

main() {
    if [[ -z "${INTERACTIVE_MODE:-}" ]]; then
        [[ -t 0 ]] && INTERACTIVE_MODE=true || INTERACTIVE_MODE=false
    fi

    # Parse Arguments
    parse_arguments "$@"
    
    prompt_preset_selection

    trap 'handle_signal SIGINT' SIGINT
    trap 'handle_signal SIGTERM' SIGTERM
        
    check_root

    check_dependencies
    
    log "GhostAP starting..."
    log "PID: $$, User: ${SUDO_USER:-$(whoami)}"
    
    [[ -n "${PRESET_FILE}" ]] && load_preset
    
    # Configuration is replayable: Ctrl+Backspace can change an answer that
    # invalidates later questions (for example switching to Ethernet mode
    # must not keep asking for SSID and channel). When that happens the
    # affected stage is re-run from the beginning with the changed answer
    # pre-filled, instead of continuing down the old branch.
    local stages=(interface clone hostapd mac dhcp static_dhcp vpn internet proxy spoof captive capture save)
    local stage stage_index start=0 rc abort

    while true; do
        if [[ -n "${UI_RESTART_STAGE}" ]]; then
            start=0
            for stage_index in "${!stages[@]}"; do
                if [[ "${stages[stage_index]}" == "${UI_RESTART_STAGE}" ]]; then
                    start=$stage_index
                    break
                fi
            done
            UI_RESTART_STAGE=""
        else
            start=0
        fi

        abort=false
        for ((stage_index = start; stage_index < ${#stages[@]}; stage_index++)); do
            stage="${stages[stage_index]}"
            UI_STAGE="${stage}"
            case "${stage}" in
                interface)              configure_interface ;;
                clone)                  configure_clone ;;
                hostapd)                configure_hostapd ;;
                mac)                    configure_mac_in_interactive ;;
                dhcp)                   configure_dhcp ;;
                static_dhcp)            configure_static_dhcp ;;
                vpn)                    configure_vpn ;;
                internet)               configure_internet_sharing ;;
                proxy)                  configure_proxy ;;
                spoof)                  configure_dns_spoof ;;
                captive)                configure_captive_portal ;;
                capture)                configure_packet_capture ;;
                save)                   save_preset ;;
            esac
            rc=$?

            if (( rc == 3 )) || [[ -n "${UI_RESTART_STAGE}" ]]; then
                abort=true
                break
            fi

            if [[ "${stage}" == "interface" && "${SCAN_APS_ONLY}" == true ]]; then
                scan_show_nearby_aps
                exit $?
            fi

            case "${stage}" in
                dhcp)        (( rc == 0 )) || warn "DHCP configuration failed — AP may not assign addresses" ;;
                static_dhcp) (( rc == 0 )) || warn "Static DHCP reservation feature skipped" ;;
                vpn)         (( rc == 0 )) || warn "VPN feature skipped" ;;
                internet)    (( rc == 0 )) || warn "Internet sharing feature skipped" ;;
                proxy)       (( rc == 0 )) || warn "Proxy feature skipped" ;;
                spoof)       (( rc == 0 )) || warn "DNS spoofing feature skipped" ;;
                captive)     (( rc == 0 )) || warn "Captive portal feature skipped" ;;
                capture)     (( rc == 0 )) || warn "Packet capture feature skipped" ;;
            esac
        done

        [[ "${abort}" == true ]] || break
    done

    UI_STAGE=""
    UI_RESTART_IDX=-1
    UI_RESTART_ANSWER=""

    start_services    
    
    show_status

    log "Entering main loop, waiting for signals..."

    while true; do
        # Always-on live client dashboard — joins/leaves + in-place redraw on TTY.
        monitor_tick

        # Check processes (PIDS is non-empty once hostapd/dnsmasq have started)
        for i in "${!PIDS[@]}"; do
            process_pid="${PIDS[$i]}"
            if [[ -n "${process_pid}" ]] && ! kill -0 "${process_pid}" 2>/dev/null; then
                if [[ "${_GHOSTAP_SHUTTING_DOWN:-false}" != true ]]; then
                    warn "Process ${process_pid} died unexpectedly"
                fi
                unset 'PIDS[i]'
            fi
        done

        local _key=""
        if [[ -t 0 ]]; then
            # Wait for the next tick, but also accept runtime commands.
            if IFS= read -r -t "${MONITOR_INTERVAL}" -n 1 -s _key 2>/dev/null; then
                case "${_key}" in
                    s|S) manage_static_dhcp_interactive ;;
                    q|Q)
                        _GHOSTAP_SHUTTING_DOWN=true
                        log "Quit requested by user"
                        cleanup
                        exit 0
                        ;;
                esac
            fi
        else
            sleep "${MONITOR_INTERVAL}" &
            wait $! 2>/dev/null || true
        fi
    done
}

main "$@"