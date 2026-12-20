#!/bin/bash

declare -g ENCODED_PRESET_VALUE=""
declare -g DECODED_PRESET_VALUE=""

# Encode a preset value for single-line KEY="value" storage.
# Escapes backslash, double-quote, and line/tab control chars so values can
# never break out of the quoted field or inject additional preset keys.
_preset_encode_value() {
    local value="$1" out="" ch i
    for ((i=0; i<${#value}; i++)); do
        ch="${value:i:1}"
        case "${ch}" in
            '\') out+='\\' ;;
            '"') out+='\"' ;;
            $'\n') out+='\n' ;;
            $'\r') out+='\r' ;;
            $'\t') out+='\t' ;;
            *) out+="${ch}" ;;
        esac
    done
    ENCODED_PRESET_VALUE="${out}"
}

# Decode escapes written by _preset_encode_value. Unknown escapes are kept
# verbatim so pre-existing hand-written presets remain compatible.
_preset_decode_value() {
    local value="$1" out="" ch next i=0 len=${#value}
    while (( i < len )); do
        ch="${value:i:1}"
        if [[ "${ch}" == '\' ]] && (( i + 1 < len )); then
            next="${value:i+1:1}"
            case "${next}" in
                '\') out+='\' ;;
                '"') out+='"' ;;
                'n') out+=$'\n' ;;
                'r') out+=$'\r' ;;
                't') out+=$'\t' ;;
                *)
                    out+="${ch}"
                    i=$((i+1))
                    continue
                    ;;
            esac
            i=$((i+2))
        else
            out+="${ch}"
            i=$((i+1))
        fi
    done
    DECODED_PRESET_VALUE="${out}"
}

load_preset() {
    [[ -f "${PRESET_FILE}" ]] || return 0
    
    log "Loading preset from ${PRESET_FILE}"
    while IFS= read -r line; do
        # Skip blank lines and comments
        [[ "${line}" =~ ^[[:space:]]*# ]] && continue
        [[ -z "${line// }" ]] && continue

        # Split on the FIRST '=' only — preserves values that contain '='
        # (passwords, SPOOF_DOMAINS entries like domain.com=1.2.3.4, etc.)
        local key="${line%%=*}"
        local value="${line#*=}"

        # Trim whitespace from key
        key="${key#"${key%%[![:space:]]*}"}"
        key="${key%"${key##*[![:space:]]}"}"

        # Trim whitespace then decode surrounding quoted value
        value="${value#"${value%%[![:space:]]*}"}"
        value="${value%"${value##*[![:space:]]}"}"
        if [[ "${value}" == \"*\" && ${#value} -ge 2 ]]; then
            value="${value#\"}"
            value="${value%\"}"
            _preset_decode_value "${value}"
            value="${DECODED_PRESET_VALUE}"
        elif [[ "${value}" == \'*\' && ${#value} -ge 2 ]]; then
            value="${value#\'}"
            value="${value%\'}"
        fi

        if [[ -v DEFAULTS[${key}] ]]; then
            # Priority: CLI arguments (ARG) > Preset file > Defaults
            if [[ -z "${ARG[${key}]}" ]]; then
                DEFAULTS[${key}]="${value}"
                debug "Loaded preset value: ${key}=${value}"
            else
                debug "Skipping preset value for ${key} (already set via CLI)"
            fi
        else
            warn "Unknown preset key: '${key}' in ${PRESET_FILE}"
        fi
    done < "${PRESET_FILE}"
}

save_preset() {
    local default_preset_name=$(basename "${PRESET_FILE}" .conf)
    if [[ "${SAVE_PRESET}" != true && "${INTERACTIVE_MODE}" = true ]]; then
        ui_ask save "Save preset? [y/N]: " "N" || return $?
        if [[ "${save}" =~ ^[Yy]$ ]]; then
            SAVE_PRESET=true
            ui_ask PRESET_NAME "Enter preset name [default: ${default_preset_name}]: " "${default_preset_name}" || return $?
        fi
    fi
 
    [[ "${SAVE_PRESET}" == true ]] || return 0
    log "Saving current preset..."
    local preset_file="${PRESET_DIR}/${PRESET_NAME:-${default_preset_name}}.conf"
    log "Saving preset to ${preset_file}"

	{
		echo "# GhostAP Preset File"
		echo

		while IFS= read -r key; do
			_preset_encode_value "${DEFAULTS[$key]}"
			printf '%s="%s"\n' "$key" "${ENCODED_PRESET_VALUE}"
		done < <(printf '%s\n' "${!DEFAULTS[@]}" | LC_ALL=C sort)
	} > "$preset_file"
}

parse_arguments() {
    while [[ $# -gt 0 ]]; do
        local key="$1"
        case "${key}" in
            --int|--interactive)
                INTERACTIVE_MODE=true
                shift
                ;;
            --eth-ap|--ethernet-ap)
                DEFAULTS[ETHERNET_MODE]=true
                ARG[ETHERNET_MODE]=1
                shift
                ;;
            --preset)
                [[ -z "${2:-}" ]] && error "Missing argument for --preset"
                PRESET_FILE="$2"
                if [[ "${PRESET_FILE}" != *.* && "${PRESET_FILE}" != */* ]]; then
                    # Bare name (e.g. "mypreset") -> load from presets dir
                    PRESET_FILE="${PRESET_DIR}/${PRESET_FILE}.conf"
                elif [[ "${PRESET_FILE}" != /* ]]; then
                    # Relative path -> resolve from working directory
                    PRESET_FILE="${WORKING_DIR}/${PRESET_FILE}"
                fi
                # Absolute paths are used as-is
                [[ -f "${PRESET_FILE}" ]] || error "Preset file not found: ${PRESET_FILE}"
                shift 2
                ;;
            --save)
                [[ -z "${2:-}" ]] && error "Missing argument for --save"
                if [[ "$2" == */* || "$2" == .* || "$2" == *$'\n'* || "$2" == *$'\r'* ]]; then
                    error "Invalid preset name: $2 (must not contain '/' or start with '.')"
                fi
                PRESET_NAME="$2"
                SAVE_PRESET=true
                shift 2
                ;;
            -i|--interface)
                [[ -z "${2:-}" ]] && error "Missing argument for $1"
                DEFAULTS[INTERFACE]="$2"
                ARG[INTERFACE]=1
                shift 2
                ;;
            -s|--ssid)
                [[ -z "${2:-}" ]] && error "Missing argument for $1"
                DEFAULTS[SSID]="$2"
                ARG[SSID]=1
                shift 2
                ;;
            -c|--channel)
                [[ -z "${2:-}" ]] && error "Missing argument for $1"
                validate_channel "$2" || error "Invalid channel: $2 (2.4GHz: 1-14 | 5GHz: supported channels)"
                DEFAULTS[CHANNEL]="$2"
                ARG[CHANNEL]=1
                shift 2
                ;;
            -m|--mac)
                [[ -z "${2:-}" ]] && error "Missing argument for $1"
                if validate_mac "$2"; then
                    DEFAULTS[MAC]="$2"
                    ARG[MAC]=1
                else
                    error "Invalid MAC address format: $2 (expected XX:XX:XX:XX:XX:XX)"
                fi
                shift 2
                ;;

            --security)
                [[ -z "${2:-}" ]] && error "Missing argument for $1"
                [[ "$2" =~ ^(open|wpa2|wpa3)$ ]] || error "Invalid security type: $2 (must be open, wpa2, or wpa3)"
                DEFAULTS[SECURITY]="$2"
                ARG[SECURITY]=1
                shift 2
                ;;
            --password)
                [[ -z "${2:-}" ]] && error "Missing argument for $1"
                DEFAULTS[PASSWORD]="$2"
                ARG[PASSWORD]=1
                shift 2
                ;;
            --subnet)
                [[ -z "${2:-}" ]] && error "Missing argument for $1"
                validate_subnet_octet "$2" || error "Invalid subnet octet: $2 (expected 0-255)"
                DEFAULTS[SUBNET]="$2"
                ARG[SUBNET]=1
                shift 2
                ;;
            --dns)
                [[ -z "${2:-}" ]] && error "Missing argument for $1"
                validate_ip "$2" || error "Invalid DNS IP address: $2"
                DEFAULTS[DNS]="$2"
                ARG[DNS]=1
                shift 2
                ;;
            --internet)
                DEFAULTS[INTERNET_SHARING]=true
                ARG[INTERNET_SHARING]=1
                shift
                ;;
            -si|--source-interface)
                [[ -z "${2:-}" ]] && error "Missing argument for $1"
                DEFAULTS[INTERNET_SHARING]=true
                ARG[INTERNET_SHARING]=1
                DEFAULTS[SOURCE_INTERFACE]="$2"
                ARG[SOURCE_INTERFACE]=1
                shift 2
                ;;
            --capture)
                DEFAULTS[PACKET_CAPTURE]=true
                ARG[PACKET_CAPTURE]=1
                if [[ -n "${2:-}" && ! "$2" =~ ^- ]]; then
                    DEFAULTS[CAPTURE_FILE]="$2"
                    ARG[CAPTURE_FILE]=1
                    shift 2
                else
                    shift
                fi
                ;;
            --vpn)
                DEFAULTS[VPN_ROUTING]=true
                ARG[VPN_ROUTING]=1
                if [[ -n "${2:-}" && ! "${2:-}" =~ ^- ]]; then
                    DEFAULTS[VPN_CONFIG]="${2:-}"
                    ARG[VPN_CONFIG]=1
                    shift 2
                else
                    shift
                fi
                ;;
            --vpn-interface)
                [[ -z "${2:-}" ]] && error "Missing argument for $1"
                DEFAULTS[VPN_ROUTING]=true
                ARG[VPN_ROUTING]=1
                DEFAULTS[VPN_INTERFACE]="${2}"
                ARG[VPN_INTERFACE]=1
                shift 2
                ;;
            --vpn-creds)
                [[ -z "${2:-}" ]] && error "Missing argument for $1"
                [[ "$2" =~ ^[^:]+:.+$ ]] || error "Invalid VPN credentials: expected USER:PASS"
                DEFAULTS[VPN_CREDS]="${2}"
                ARG[VPN_CREDS]=1
                shift 2
                ;;
            --spoof)
                DEFAULTS[DNS_SPOOFING]=true
                ARG[DNS_SPOOFING]=1
                # Check if next arg exists and does NOT start with -
                if [[ -n "${2:-}" && ! "$2" =~ ^- ]]; then
                    DEFAULTS[SPOOF_DOMAINS]="$2"
                    ARG[SPOOF_DOMAINS]=1
                    shift 2
                else
                    shift
                fi
                ;;
            --spoof-target)
                [[ -z "${2:-}" ]] && error "Missing argument for $1"
                validate_ip "$2" || error "Invalid spoof target IP address: $2"
                DEFAULTS[SPOOF_TARGET_IP]="$2"
                ARG[SPOOF_TARGET_IP]=1
                shift 2
                ;;
            --block-doh)
                DEFAULTS[BLOCK_DOH]=true
                ARG[BLOCK_DOH]=1
                shift
                ;;
            --static-ip|--static-ips|--static-dhcp)
                DEFAULTS[STATIC_DHCP]=true
                ARG[STATIC_DHCP]=1
                if [[ -n "${2:-}" && ! "$2" =~ ^- ]]; then
                    DEFAULTS[STATIC_DHCP_LEASES]="$2"
                    ARG[STATIC_DHCP_LEASES]=1
                    shift 2
                else
                    shift
                fi
                ;;
            --captive)
                DEFAULTS[CAPTIVE_PORTAL]=true
                ARG[CAPTIVE_PORTAL]=1
                shift
                ;;
            --captive-port)
                [[ -z "${2:-}" ]] && error "Missing argument for $1"
                validate_port "$2" || error "Invalid captive portal port: $2 (expected 1-65535)"
                DEFAULTS[CAPTIVE_PORT]="$2"
                ARG[CAPTIVE_PORT]=1
                DEFAULTS[CAPTIVE_PORTAL]=true
                ARG[CAPTIVE_PORTAL]=1
                shift 2
                ;;
            --captive-template)
                [[ -z "${2:-}" ]] && error "Missing argument for $1"
                [[ ! -f "$2" ]] && error "Captive portal template not found: $2"
                DEFAULTS[CAPTIVE_TEMPLATE]="$2"
                DEFAULTS[CAPTIVE_PORTAL]=true
                ARG[CAPTIVE_TEMPLATE]=1
                ARG[CAPTIVE_PORTAL]=1
                shift 2
                ;;
            --clone)
                DEFAULTS[CLONE]=true
                ARG[CLONE]=1
                if [[ -n "${2:-}" && ! "$2" =~ ^- ]]; then
                    DEFAULTS[CLONE_SSID]="$2"
                    ARG[CLONE_SSID]=1
                    shift 2
                else
                    shift
                fi
                ;;
            --scan-aps)
                # Standalone AP survey: scan, print nearby APs, exit.
                # No cloning, no AP setup. Accepts an optional duration
                # in seconds (defaults to SCAN_APS_DURATION in globals.sh).
                SCAN_APS_ONLY=true
                if [[ -n "${2:-}" && "$2" =~ ^[0-9]+$ ]]; then
                    SCAN_APS_DURATION="$2"
                    shift 2
                else
                    shift
                fi
                ;;
            --local-proxy)
                DEFAULTS[PROXY_MODE]="TRANSPARENT_LOCAL"
                DEFAULTS[PROXY_ENABLED]=true
                ARG[PROXY_ENABLED]=1
                ARG[PROXY_MODE]=1
                shift
                ;;
            --remote-proxy)
                DEFAULTS[PROXY_MODE]="REMOTE_DNAT"
                DEFAULTS[PROXY_ENABLED]=true
                ARG[PROXY_ENABLED]=1
                ARG[PROXY_MODE]=1
                shift
                ;;
            --proxy)
                DEFAULTS[PROXY_MODE]="TRANSPARENT_UPSTREAM"
                DEFAULTS[PROXY_ENABLED]=true
                ARG[PROXY_ENABLED]=1
                ARG[PROXY_MODE]=1
                shift
                ;;
            --proxy-host)
                [[ -z "${2:-}" ]] && error "Missing argument for $1"
                validate_host "$2" || error "Invalid proxy host: $2 (expected hostname or IPv4 address)"
                DEFAULTS[PROXY_HOST]="$2"
                DEFAULTS[PROXY_ENABLED]=true # Implicitly enable proxy if setting host
                ARG[PROXY_ENABLED]=1
                ARG[PROXY_HOST]=1
                shift 2
                ;;
            --proxy-port)
                [[ -z "${2:-}" ]] && error "Missing argument for $1"
                validate_port "$2" || error "Invalid proxy port: $2 (expected 1-65535)"
                DEFAULTS[PROXY_PORT]="$2"
                DEFAULTS[PROXY_ENABLED]=true
                ARG[PROXY_ENABLED]=1
                ARG[PROXY_PORT]=1
                shift 2
                ;;
            --proxy-type)
                [[ -z "${2:-}" ]] && error "Missing argument for $1"
                case "${2,,}" in
                    http|socks4|socks5)
                        DEFAULTS[PROXY_TYPE]="${2,,}"
                        ;;
                    *)
                        error "Invalid proxy type: $2 (must be http, socks4, or socks5)"
                        ;;
                esac
                ARG[PROXY_TYPE]=1
                shift 2
                ;;
            --proxy-user)
                [[ -z "${2:-}" ]] && error "Missing argument for $1"
                DEFAULTS[PROXY_USER]="$2"
                ARG[PROXY_USER]=1
                shift 2
                ;;
            --proxy-pass)
                [[ -z "${2:-}" ]] && error "Missing argument for $1"
                DEFAULTS[PROXY_PASS]="$2"
                ARG[PROXY_PASS]=1
                shift 2
                ;;
            --help|-h)
                show_usage
                exit 0
                ;;
            *)
                error "Unknown option: $1. Use --help for usage information."
                ;;
        esac
    done
}