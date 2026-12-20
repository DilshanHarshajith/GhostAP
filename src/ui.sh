#!/bin/bash

# ── Interactive prompts ──────────────────────────────────────────────────────
# Every question asked in interactive mode is recorded in UI_HIST. Pressing
# Ctrl+Backspace (0x08, or 0x1f on some terminals) while answering a question
# walks back to the previous one and re-asks it and everything after it with
# the earlier answers pre-filled. Plain Backspace (0x7f) still edits the
# current answer.
declare -g -A UI_HIST=()
declare -g -i UI_HIST_LEN=0
declare -g UI_BACK_ANSWER=""
declare -g UI_COMMIT_FN=""
declare -g UI_COMMIT_ARG=""

# Set by main() before each configuration stage so a question knows which
# stage owns it. If walking back changes an answer, we restart that stage
# with this question's new answer pre-filled instead of replaying old branches.
declare -g UI_STAGE=""
declare -g UI_RESTART_STAGE=""
declare -g -i UI_RESTART_IDX=-1
declare -g UI_RESTART_ANSWER=""

_ui_set_value() {
    printf -v "$1" '%s' "$2"
}

# Read one answer, one byte at a time so Ctrl+Backspace can be intercepted.
# Returns 2 when the user asks to go back to the previous setting.
_ui_read_prompt() {
    local prompt="$1" default="$2" silent="$3" outvar="$4"
    local input="" ch

    printf '%s' "${prompt}" >&2
    while true; do
        if ! IFS= read -r -s -n 1 ch; then
            break   # EOF behaves like Enter
        fi
        case "${ch}" in
            ''|$'\r'|$'\n')
                # read -n 1 strips the line delimiter, so Enter arrives as an
                # empty value rather than as a literal newline.
                [[ "${silent}" == true ]] || printf '\n' >&2
                break
                ;;
            $'\x08'|$'\x1f')
                [[ "${silent}" == true ]] || printf '\n' >&2
                return 2
                ;;
            $'\x7f')
                if [[ -n "${input}" ]]; then
                    input="${input%?}"
                    [[ "${silent}" == true ]] || printf '\b \b' >&2
                fi
                ;;
            *)
                input+="${ch}"
                if [[ "${silent}" != true && "${ch}" =~ [[:print:]] ]]; then
                    printf '%s' "${ch}" >&2
                fi
                ;;
        esac
    done

    [[ -n "${input}" ]] || input="${default}"
    [[ "${silent}" == true ]] && printf '\n' >&2
    _ui_set_value "${outvar}" "${input}"
    return 0
}

_ui_validate_password_length() {
    (( ${#1} >= 8 && ${#1} <= 63 ))
}

_ui_validate_vpn_creds() {
    [[ "$1" =~ ^[^:]+:.+$ ]]
}

_ui_validate_mac_or_blank() {
    [[ -z "$1" ]] || validate_mac "$1"
}

# Commit hooks let a re-answered setting update the authoritative value even
# after the function that first asked it has returned.
_ui_commit_bool() {
    local value=false
    [[ "$1" =~ ^[Yy]$ ]] && value=true
    printf -v "$2" '%s' "${value}"
}

_ui_commit_copy() {
    printf -v "$2" '%s' "$1"
}

_ui_commit_dns() {
    case "$1" in
        "Google (8.8.8.8)")         printf -v DEFAULTS[DNS] '%s' '8.8.8.8' ;;
        "Cloudflare (1.1.1.1)")     printf -v DEFAULTS[DNS] '%s' '1.1.1.1' ;;
        "OpenDNS (208.67.222.222)") printf -v DEFAULTS[DNS] '%s' '208.67.222.222' ;;
        "Local"*)                   printf -v DEFAULTS[DNS] '%s' "192.168.${DEFAULTS[SUBNET]}.1" ;;
    esac
}

_ui_commit_proxy_mode() {
    case "$1" in
        "Local Transparent Proxy"*) printf -v DEFAULTS[PROXY_MODE] '%s' 'TRANSPARENT_LOCAL' ;;
        "Upstream Proxy"*)          printf -v DEFAULTS[PROXY_MODE] '%s' 'TRANSPARENT_UPSTREAM' ;;
        "Remote Forwarding"*)       printf -v DEFAULTS[PROXY_MODE] '%s' 'REMOTE_DNAT' ;;
    esac
}

_ui_commit_security() {
    case "$1" in
        "Open (no password)")    printf -v DEFAULTS[SECURITY] '%s' 'open' ;;
        "WPA2-PSK (password)")   printf -v DEFAULTS[SECURITY] '%s' 'wpa2' ;;
        "WPA3-SAE (WPA3)")       printf -v DEFAULTS[SECURITY] '%s' 'wpa3' ;;
    esac
}

_ui_commit_proxy_type() {
    printf -v DEFAULTS[PROXY_TYPE] '%s' "${1,,}"
}

_ui_commit_source_interface() {
    case "$1" in
        "Detect Best"*|"Scan All"*) ;;
        *) printf -v DEFAULTS[SOURCE_INTERFACE] '%s' "${1%% *}" ;;
    esac
}

# Register a hook to run whenever the answer to the next question changes.
ui_commit_next() {
    UI_COMMIT_FN="$1"
    UI_COMMIT_ARG="${2:-}"
}

# ui_ask_bool VAR PROMPT TARGET [DEFAULT]
ui_ask_bool() {
    local var="$1" prompt="$2" target="$3" default="${4:-N}"
    ui_commit_next _ui_commit_bool "${target}"
    ui_ask "${var}" "${prompt}" "${default}"
}

# Ask the recorded question at index "${1}" again. The previous answer (if
# any) becomes the default so pressing Enter keeps it unchanged.
_ui_ask_at() {
    local idx="$1" replay="${2:-false}"
    local type="${UI_HIST[${idx}_type]}"
    local prompt="${UI_HIST[${idx}_prompt]}"
    local var="${UI_HIST[${idx}_var]}"
    local validator="${UI_HIST[${idx}_validator]:-}"
    local errmsg="${UI_HIST[${idx}_errmsg]:-}"
    local commit="${UI_HIST[${idx}_commit]:-}"
    local commit_arg="${UI_HIST[${idx}_commit_arg]:-}"
    local previous="${UI_HIST[${idx}_answer]:-}"
    local default="${previous:-${UI_HIST[${idx}_default]:-}}"
    local answer="" rc option_index changed=false

    # When re-asking, show the stored answer so Enter keeps it unchanged.
    if [[ -n "${previous}" && "${type}" != select && "${type}" != silent ]]; then
        prompt+=" [default: ${previous}]"
    fi

    if [[ "${type}" == select ]]; then
        local -a options=()
        IFS=$'\x1e' read -r -a options <<< "${UI_HIST[${idx}_opts]}"

        # Stored answers are option labels; convert back to a menu number.
        if [[ -n "${default}" ]]; then
            for option_index in "${!options[@]}"; do
                if [[ "${options[option_index]}" == "${default}" ]]; then
                    default="$((option_index + 1))"
                    break
                fi
            done
        fi

        printf '%s\n' "${prompt}" >&2
        for option_index in "${!options[@]}"; do
            printf '[%d] %s\n' "$((option_index + 1))" "${options[option_index]}" >&2
        done

        local prompt_str="Please select [1-${#options[@]}]"
        [[ -n "${default}" ]] && prompt_str+=" [default: ${default}]"
        prompt_str+=": "
        while true; do
            _ui_read_prompt "${prompt_str}" "${default}" false answer || return $?
            local sel="${answer:-${default}}"
            if [[ "${sel}" =~ ^[0-9]+$ ]] && (( sel >= 1 && sel <= ${#options[@]} )); then
                answer="${options[$((sel - 1))]}"
                break
            fi
            printf "Invalid choice: '%s'. Please enter a number between 1 and %s\n" \
                "${sel}" "${#options[@]}" >&2
        done
    else
        local silent=false
        [[ "${type}" == silent ]] && silent=true
        while true; do
            _ui_read_prompt "${prompt}" "${default}" "${silent}" answer || return $?
            if [[ -z "${validator}" ]] || "${validator}" "${answer}"; then
                break
            fi
            [[ -n "${errmsg}" ]] && printf '%s\n' "${errmsg}" >&2
        done
    fi

    [[ "${replay}" == true && "${answer}" != "${previous}" ]] && changed=true
    UI_HIST[${idx}_answer]="${answer}"
    _ui_set_value "${var}" "${answer}"
    if [[ -n "${commit}" ]]; then
        "${commit}" "${answer}" "${commit_arg}"
    fi

    if [[ "${changed}" == true ]]; then
        # Changing an answer while walking back can invalidate every branch
        # after it (e.g. switching to Ethernet mode must not keep asking SSID
        # and channel). Restart from the stage that owns this question.
        local stage="${UI_HIST[${idx}_stage]:-}" stage_start="${idx}" k
        if [[ -n "${stage}" ]]; then
            for ((k = idx - 1; k >= 0; k--)); do
                [[ "${UI_HIST[${k}_stage]:-}" == "${stage}" ]] || break
                stage_start="${k}"
            done
        else
            stage_start=0
        fi
        UI_RESTART_STAGE="${stage}"
        UI_RESTART_IDX="${idx}"
        UI_RESTART_ANSWER="${answer}"

        # Drop the stale questions/answers from this stage onward; otherwise
        # an old answer would be picked up as the default for a new question.
        local old_len=${UI_HIST_LEN} hidx key
        for ((hidx = stage_start; hidx < old_len; hidx++)); do
            for key in type var prompt default validator errmsg commit commit_arg stage opts answer; do
                unset "UI_HIST[${hidx}_${key}]"
            done
        done
        UI_HIST_LEN="${stage_start}"
        return 3
    fi
    return 0
}

# Walk backwards from the current question, re-asking each one. If the user
# presses Ctrl+Backspace again during replay, keep walking further back.
_ui_go_back() {
    local current="$1"
    local back_to=$((current - 1))
    local i rc went_back

    while (( back_to >= 0 )); do
        _ui_ask_at "${back_to}" true
        rc=$?
        if (( rc == 2 )); then
            ((back_to--))
            continue
        fi
        (( rc == 3 )) && return 3
        (( rc == 0 )) || return $rc

        went_back=false
        for ((i = back_to + 1; i <= current; i++)); do
            _ui_ask_at "${i}" true
            rc=$?
            if (( rc == 2 )); then
                back_to=$((i - 1))
                went_back=true
                break
            fi
            (( rc == 3 )) && return 3
            (( rc == 0 )) || return $rc
        done
        if [[ "${went_back}" == false ]]; then
            UI_BACK_ANSWER="${UI_HIST[${current}_answer]}"
            return 0
        fi
    done

    # Already at the first setting — stay there instead of losing the prompt.
    while true; do
        _ui_ask_at "${current}" true
        rc=$?
        (( rc == 3 )) && return 3
        (( rc == 2 )) && continue
        (( rc == 0 )) || return $rc
        UI_BACK_ANSWER="${UI_HIST[${current}_answer]}"
        return 0
    done
}

_ui_ask_recorded() {
    local idx="$1" rc
    while true; do
        _ui_ask_at "${idx}" false && break
        rc=$?
        (( rc == 3 )) && return 3
        (( rc == 2 )) || return $rc
        _ui_go_back "${idx}"
        rc=$?
        (( rc != 0 )) && return $rc
        break
    done
}

# ui_ask VAR PROMPT [DEFAULT] [VALIDATOR] [ERROR_MESSAGE] [SILENT]
ui_ask() {
    [[ -n "${UI_RESTART_STAGE}" ]] && return 3
    local var="$1" prompt="$2" default="${3:-}" validator="${4:-}"
    local errmsg="${5:-}" silent="${6:-false}"
    local idx=${UI_HIST_LEN}
    local commit="${UI_COMMIT_FN}" commit_arg="${UI_COMMIT_ARG}"
    UI_COMMIT_FN=""
    UI_COMMIT_ARG=""

    local type=text
    [[ "${silent}" == true ]] && type=silent

    # The changed question that triggered this restart is already answered.
    # Re-record it without prompting, otherwise the user sees it twice.
    if [[ ${UI_RESTART_IDX} -eq ${idx} ]]; then
        local answer="${UI_RESTART_ANSWER}"
        UI_RESTART_IDX=-1
        UI_RESTART_ANSWER=""
        UI_HIST[${idx}_type]="${type}"
        UI_HIST[${idx}_var]="${var}"
        UI_HIST[${idx}_prompt]="${prompt}"
        UI_HIST[${idx}_default]="${answer}"
        UI_HIST[${idx}_validator]="${validator}"
        UI_HIST[${idx}_errmsg]="${errmsg}"
        UI_HIST[${idx}_commit]="${commit}"
        UI_HIST[${idx}_commit_arg]="${commit_arg}"
        UI_HIST[${idx}_stage]="${UI_STAGE}"
        UI_HIST[${idx}_answer]="${answer}"
        UI_HIST_LEN=$((idx + 1))
        _ui_set_value "${var}" "${answer}"
        if [[ -n "${commit}" ]]; then
            "${commit}" "${answer}" "${commit_arg}"
        fi
        return 0
    fi

    UI_HIST[${idx}_type]="${type}"
    UI_HIST[${idx}_var]="${var}"
    UI_HIST[${idx}_prompt]="${prompt}"
    UI_HIST[${idx}_default]="${default}"
    UI_HIST[${idx}_validator]="${validator}"
    UI_HIST[${idx}_errmsg]="${errmsg}"
    UI_HIST[${idx}_commit]="${commit}"
    UI_HIST[${idx}_commit_arg]="${commit_arg}"
    UI_HIST[${idx}_stage]="${UI_STAGE}"
    UI_HIST_LEN=$((idx + 1))

    _ui_ask_recorded "${idx}"
}

# ui_ask_select VAR PROMPT [DEFAULT_CHOICE] OPTION...
ui_ask_select() {
    [[ -n "${UI_RESTART_STAGE}" ]] && return 3
    local var="$1" prompt="$2" default_choice="${3:-}"
    shift 3
    local options=("$@")
    local idx=${UI_HIST_LEN} joined="" option
    local commit="${UI_COMMIT_FN}" commit_arg="${UI_COMMIT_ARG}"
    UI_COMMIT_FN=""
    UI_COMMIT_ARG=""

    for option in "${options[@]}"; do
        if [[ -z "${joined}" ]]; then
            joined="${option}"
        else
            joined+=$'\x1e'"${option}"
        fi
    done

    # Like ui_ask(), re-record the changed question instead of asking it twice.

    if [[ ${UI_RESTART_IDX} -eq ${idx} ]]; then
        local answer="${UI_RESTART_ANSWER}"
        UI_RESTART_IDX=-1
        UI_RESTART_ANSWER=""
        UI_HIST[${idx}_type]=select
        UI_HIST[${idx}_var]="${var}"
        UI_HIST[${idx}_prompt]="${prompt}"
        UI_HIST[${idx}_default]="${default_choice}"
        UI_HIST[${idx}_opts]="${joined}"
        UI_HIST[${idx}_commit]="${commit}"
        UI_HIST[${idx}_commit_arg]="${commit_arg}"
        UI_HIST[${idx}_stage]="${UI_STAGE}"
        UI_HIST[${idx}_answer]="${answer}"
        UI_HIST_LEN=$((idx + 1))
        _ui_set_value "${var}" "${answer}"
        if [[ -n "${commit}" ]]; then
            "${commit}" "${answer}" "${commit_arg}"
        fi
        return 0
    fi

    UI_HIST[${idx}_type]=select
    UI_HIST[${idx}_var]="${var}"
    UI_HIST[${idx}_prompt]="${prompt}"
    UI_HIST[${idx}_default]="${default_choice}"
    UI_HIST[${idx}_opts]="${joined}"
    UI_HIST[${idx}_commit]="${commit}"
    UI_HIST[${idx}_commit_arg]="${commit_arg}"
    UI_HIST[${idx}_stage]="${UI_STAGE}"
    UI_HIST_LEN=$((idx + 1))

    _ui_ask_recorded "${idx}"
}

# select_from_list VAR PROMPT [DEFAULT_CHOICE] OPTION...
select_from_list() {
    [[ -n "${UI_RESTART_STAGE}" ]] && return 3
    local var="$1" prompt="$2" default_choice=""
    shift 2

    if [[ "${1:-}" =~ ^[0-9]+$ ]]; then
        default_choice="$1"
        shift
    fi

    local options=("$@")
    if [[ ${#options[@]} -eq 0 ]]; then
        error "No options provided to select from"
    fi

    if [[ ${#options[@]} -eq 1 && -z "${default_choice}" ]]; then
        _ui_set_value "${var}" "${options[0]}"
        if [[ -n "${UI_COMMIT_FN}" ]]; then
            "${UI_COMMIT_FN}" "${options[0]}" "${UI_COMMIT_ARG}"
        fi
        UI_COMMIT_FN=""
        UI_COMMIT_ARG=""
        # No prompt was recorded, so there is no replay default to consume.
        UI_RESTART_IDX=-1
        UI_RESTART_ANSWER=""
        return 0
    fi

    ui_ask_select "${var}" "${prompt}" "${default_choice}" "${options[@]}"
}

show_status() {
   
    echo
    echo "=========================================="
    echo "              GhostAP Status               "
    echo "=========================================="
    echo "Interface: ${DEFAULTS[INTERFACE]}"
    if [[ "${DEFAULTS[ETHERNET_MODE]}" == true ]]; then
        echo "Mode: Ethernet AP (hostapd skipped)"
    else
        echo "Mode: Wireless AP"
        echo "SSID: ${DEFAULTS[SSID]}"
        echo "Channel: ${DEFAULTS[CHANNEL]}"
        echo "Security: ${DEFAULTS[SECURITY]}"
    fi
    echo "IP Address: 192.168.${DEFAULTS[SUBNET]}.1"
    echo "DHCP Range: 192.168.${DEFAULTS[SUBNET]}.10-250"
    echo "DNS Server: ${DEFAULTS[DNS]}"
    echo "Static DHCP: ${DEFAULTS[STATIC_DHCP]}${DEFAULTS[STATIC_DHCP_LEASES]:+ (${DEFAULTS[STATIC_DHCP_LEASES]})}"
    echo "Internet Sharing(From): ${DEFAULTS[SOURCE_INTERFACE]:-Disabled}"
    if [[ "${DEFAULTS[VPN_ROUTING]}" == true ]]; then
        local vpn_creds_status="None"
        [[ -n "${DEFAULTS[VPN_CREDS]}" ]] && vpn_creds_status="Provided"
        echo "VPN Routing: Enabled (${DEFAULTS[VPN_INTERFACE]:-Pending}) - Config: ${DEFAULTS[VPN_CONFIG]:-None} - Credentials: ${vpn_creds_status}"
    else
        echo "VPN Routing: Disabled"
    fi
    echo "DNS Spoofing: ${DEFAULTS[DNS_SPOOFING]}"
    echo "Packet Capture: ${DEFAULTS[PACKET_CAPTURE]}"
    echo "Proxy Enabled: ${DEFAULTS[PROXY_ENABLED]}"
    [[ "${DEFAULTS[PROXY_ENABLED]}" == true ]] && echo "Proxy: ${DEFAULTS[PROXY_TYPE]:-http}://${DEFAULTS[PROXY_HOST]:-127.0.0.1}:${DEFAULTS[PROXY_PORT]} (Mode: ${DEFAULTS[PROXY_MODE]})"
    echo "Running PIDs: ${PIDS[*]}"
    echo "Config Dir: ${CONFIG_DIR}"
    echo "Preset Dir: ${PRESET_DIR}"
    echo "Log Dir: ${LOG_DIR}"
    echo "Temp Dir: ${TMP_DIR}"
    echo "Out Dir: ${OUT_DIR}"
    echo "=========================================="
    
    echo
    echo "Access Point is running. Press Ctrl+C to stop."
    echo "Press 's' to force a static IP for a connected client (DHCP reservation)."
    echo "Monitor logs: tail -f ${LOG_DIR}/GhostAP.log"
    [[ "${DEFAULTS[PACKET_CAPTURE]}" == true ]] && echo "View captures: ls -la \"${DEFAULTS[CAPTURE_FILE]}\""
}

show_usage() {
    cat << 'EOF'
GhostAP - Wireless Access Point Creator

Usage: sudo $0 [OPTIONS]

Basic Options:
  --int, --interactive          Start in interactive mode (default: auto-detect)
                                 Press Ctrl+Backspace at a prompt to return to
                                 the previous setting.
  --preset FILE                 Load preset from file
  --save NAME                   Save current settings as a preset with specified name
  --help, -h                    Show this help message

Interface Options:
  -i, --interface IFACE         Interface to use (wireless, or ethernet with --eth-ap)
  -si, --source-interface IFACE Source interface for internet sharing
  -m, --mac MAC                 MAC address to use (BSSID, wireless mode only)
  --eth-ap, --ethernet-ap       Ethernet AP mode: use an ethernet port as the AP interface
                                instead of a WiFi radio. hostapd is skipped. The other end
                                of the cable can be a downstream router (its own WiFi radio
                                serves the clients) or a single PC/laptop connected directly
                                via a straight ethernet cable — GhostAP is the DHCP/NAT
                                gateway either way, handing that PC an address and internet
                                access directly. All other features (DHCP, proxy, DNS
                                spoofing, etc.) apply on the ethernet port. See examples below.

Network Options:
  -s, --ssid SSID               Network name (SSID)
  -c, --channel CHANNEL         WiFi channel (1-14)
  --security TYPE               Security type (open/wpa2/wpa3)
  --password PASSWORD           WiFi password (for WPA2/WPA3)
  --subnet OCTET                Subnet third octet (0-255)
  --dns IP                      DNS server IP address

Feature Options:
  --internet                    Enable internet sharing
  --capture [FILE]              Enable packet capture (optional output path)
  --clone [SSID]                Clone an existing AP by SSID. With no SSID given, runs
                                a live + quick scan to pick a target interactively.
                                Wireless mode only.
  --spoof [DOMAINS]             Enable DNS spoofing
                                Domains format: domain.com=1.2.3.4|domain2.com=10.0.0.1
  --spoof-target IP             Default target IP for domains without explicit IP
  --block-doh                   Block DNS-over-HTTPS to enforce DNS spoofing
  --static-ip [MAC:IP,...]      Force static DHCP IPs for specific clients
                                Format: mac:ip or mac:ip:name, comma-separated
                                Example: --static-ip "aa:bb:cc:dd:ee:ff:192.168.10.50,11:22:33:44:55:66:192.168.10.51:phone"
                                You can also press 's' while the AP is running to add one interactively.

Scan Options:
  --scan-aps [SECONDS]          Scan nearby access points using airodump-ng and print a
                                sorted table (SSID, BSSID, channel, security, signal).
                                With an integer argument, scans for that many seconds and
                                prints a single sorted snapshot. Without it (or with
                                --int), runs a live table that updates every second until
                                any keypress. Wireless mode only. Requires airodump-ng
                                (part of the aircrack-ng package). Does not start hostapd,
                                so the radio is left in managed mode on exit.
                                Only use against networks/devices you own or are
                                explicitly authorized to test.

Captive Portal Options:
  --captive                     Enable captive portal (intercepts clients until they submit)
  --captive-port PORT           Port for the captive portal server (default: 8880)
  --captive-template FILE       Path to a custom HTML file to use as the portal page
                                All files in the same directory are served automatically
                                (CSS, JS, images, subdirectories — any structure)
                                The supplied file becomes the portal entry point (index.html)
                                Template must POST to /accept to whitelist the client

VPN Options:
  --vpn [FILE]                  Enable VPN routing; optionally provide a config file
                                (.ovpn for OpenVPN, .conf for WireGuard)
  --vpn-interface IFACE         Use an already-running VPN interface
  --vpn-creds USER:PASS         Credentials for OpenVPN configs that require auth-user-pass

Proxy Options:
  --local-proxy                 Redirect AP traffic to a local interceptor (port 8080)
                                Run mitmproxy or Burp Suite on that port
  --remote-proxy                DNAT AP traffic to a remote host (requires --proxy-host/port)
  --proxy                       Forward AP traffic via redsocks to an upstream proxy
  --proxy-host HOST             Proxy server host/IP
  --proxy-port PORT             Proxy server port (default: 8080)
  --proxy-type TYPE             Upstream proxy type: http / socks4 / socks5
  --proxy-user USER             Proxy username (optional)
  --proxy-pass PASS             Proxy password (optional)

Examples:
  # Basic open access point
  sudo $0 -i wlan0 -s "OpenAP" -c 6 --security open

  # Secure WPA2 access point with internet sharing
  sudo $0 -i wlan0 -s "MyAP" -c 6 --security wpa2 --password "pass1234" --internet -si eth0

  # Access point with packet capture
  sudo $0 -i wlan0 -s "CaptureAP" --capture capture.pcap

  # Access point with DNS spoofing and DoH blocking
  sudo $0 -s "SpoofAP" --spoof "example.com=192.168.1.100|test.com=10.0.0.1" --block-doh

  # Clone an existing access point
  sudo $0 -i wlan0 --clone "TargetSSID"

  # Interactive clone — pick a target from a live airodump scan
  sudo $0 -i wlan0 --int --clone

  # Scan nearby access points (20s fixed scan, then sorted table)
  sudo $0 -i wlan0 --scan-aps 20

  # Live AP scan — table refreshes every second, any key stops
  sudo $0 -i wlan0 --int --scan-aps

  # Captive portal with built-in page and internet sharing
  sudo $0 -i wlan0 -s "FreeWifi" --security open --captive --internet -si eth0

  # Captive portal with custom template (single file)
  sudo $0 -i wlan0 -s "FreeWifi" --captive --internet -si eth0 \
      --captive-template /path/to/portal/index.html

  # Captive portal on a custom port
  sudo $0 -i wlan0 -s "FreeWifi" --captive --captive-port 9090 --internet -si eth0

  # VPN-routed access point (OpenVPN)
  sudo $0 -i wlan0 -s "VpnAP" --vpn client.ovpn --internet -si eth0

  # VPN-routed access point with credentials
  sudo $0 -i wlan0 -s "VpnAP" --vpn client.ovpn --vpn-creds "user:pass"

  # Local transparent interception (run Burp/mitmproxy on port 8080)
  sudo $0 -i wlan0 -s "InterceptAP" --local-proxy

  # Upstream proxy via redsocks
  sudo $0 -i wlan0 -s "ProxyAP" --proxy --proxy-host 10.0.0.5 --proxy-port 3128 --proxy-type http

  # Save and reload a preset
  sudo $0 -i wlan0 -s "MyAP" --security wpa2 --password "secret" --save mypreset
  sudo $0 --preset mypreset

  # ── Ethernet AP mode (downstream router, or a directly connected PC) ────
  # Topology A: Internet → eth0 (this machine) → eth1 → downstream router WAN → WiFi clients
  #   Tip: put your downstream router in bridge/AP mode (disable its DHCP+NAT) so GhostAP's
  #   DHCP and features reach the WiFi clients directly without double-NAT.
  # Topology B: Internet → eth0 (this machine) → eth1 → straight ethernet cable → single PC
  #   No router involved — set that PC's NIC to DHCP and GhostAP hands it an address,
  #   gateway, and full interface access directly.

  # Basic ethernet AP — internet shared from eth0, GhostAP manages DHCP on eth1
  # (works whether eth1 is wired to a downstream router or directly to a PC)
  sudo $0 --eth-ap -i eth1 --internet -si eth0

  # Ethernet AP with DNS spoofing
  sudo $0 --eth-ap -i eth1 --internet -si eth0 \
      --spoof "example.com=192.168.10.1" --block-doh

  # Ethernet AP with transparent proxy interception
  sudo $0 --eth-ap -i eth1 --internet -si eth0 --local-proxy

  # Ethernet AP with custom IP range
  sudo $0 --eth-ap -i eth1 --internet -si eth0 --subnet 20

  # Interactive ethernet AP setup
  sudo $0 --eth-ap --int

For more information, visit: https://github.com/DilshanHarshajith/GhostAP
EOF
}

show_connected_clients() {
    # Backward-compat alias — some external callers use this name.
    # Delegates to the full snapshot (radio + leases + ARP, signal-sorted).
    monitor_snapshot
}
