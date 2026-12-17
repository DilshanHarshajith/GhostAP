#!/bin/bash

declare -g ENCODED_CONFIG_VALUE=""
declare -g DECODED_CONFIG_VALUE=""

# Encode a config value for single-line KEY="value" storage.
# Escapes backslash, double-quote, and line/tab control chars so values can
# never break out of the quoted field or inject additional config keys.
_config_encode_value() {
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
    ENCODED_CONFIG_VALUE="${out}"
}

# Decode escapes written by _config_encode_value. Unknown escapes are kept
# verbatim so pre-existing hand-written configs remain compatible.
_config_decode_value() {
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
    DECODED_CONFIG_VALUE="${out}"
}

load_config() {
    [[ -f "${CONFIG_FILE}" ]] || return 0
    
    log "Loading configuration from ${CONFIG_FILE}"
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
            _config_decode_value "${value}"
            value="${DECODED_CONFIG_VALUE}"
        elif [[ "${value}" == \'*\' && ${#value} -ge 2 ]]; then
            value="${value#\'}"
            value="${value%\'}"
        fi

        if [[ -v DEFAULTS[${key}] ]]; then
            # Priority: CLI arguments (ARG) > Config file > Defaults
            if [[ -z "${ARG[${key}]}" ]]; then
                DEFAULTS[${key}]="${value}"
                debug "Loaded config from file: ${key}=${value}"
            else
                debug "Skipping config file value for ${key} (already set via CLI)"
            fi
        else
            warn "Unknown configuration key: '${key}' in ${CONFIG_FILE}"
        fi
    done < "${CONFIG_FILE}"
}

save_config() {
    local default_config_name=$(basename "${CONFIG_FILE}" .conf)
    if [[ "${SAVE_CONFIG}" != true && "${INTERACTIVE_MODE}" = true ]]; then
        read -r -p "Save configuration? [y/N]: " save
        if [[ "${save}" =~ ^[Yy]$ ]]; then
            SAVE_CONFIG=true
            read -r -p "Enter configuration name [default: ${default_config_name}]: " CONFIG_NAME
        fi
    fi
 
    [[ "${SAVE_CONFIG}" == true ]] || return 0
    log "Saving current configuration..."
    local config_file="${SETUP_DIR}/${CONFIG_NAME:-${default_config_name}}.conf"
    log "Saving configuration to ${config_file}"

	{
		echo "# GhostAP Configuration File"
		echo

		while IFS= read -r key; do
			_config_encode_value "${DEFAULTS[$key]}"
			printf '%s="%s"\n' "$key" "${ENCODED_CONFIG_VALUE}"
		done < <(printf '%s\n' "${!DEFAULTS[@]}" | LC_ALL=C sort)
	} > "$config_file"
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
            --config)
                [[ -z "${2:-}" ]] && error "Missing argument for --config"
                CONFIG_FILE="$2"
                if [[ "${CONFIG_FILE}" != *.* && "${CONFIG_FILE}" != */* ]]; then
                    # Bare name (e.g. "myconfig") -> load from setups dir
                    CONFIG_FILE="${SETUP_DIR}/${CONFIG_FILE}.conf"
                elif [[ "${CONFIG_FILE}" != /* ]]; then
                    # Relative path -> resolve from working directory
                    CONFIG_FILE="${WORKING_DIR}/${CONFIG_FILE}"
                fi
                # Absolute paths are used as-is
                [[ -f "${CONFIG_FILE}" ]] || error "Configuration file not found: ${CONFIG_FILE}"
                shift 2
                ;;
            --save)
                [[ -z "${2:-}" ]] && error "Missing argument for --save"
                if [[ "$2" == */* || "$2" == .* || "$2" == *$'\n'* || "$2" == *$'\r'* ]]; then
                    error "Invalid configuration name: $2 (must not contain '/' or start with '.')"
                fi
                CONFIG_NAME="$2"
                SAVE_CONFIG=true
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
            --web)
                # Launch the local web GUI (gui/server.py) and hand off.
                WEB_MODE=true
                shift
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