#!/bin/bash

configure_dhcp() {
    log "Configuring DHCP server..."
    
    local config_file="${DNSMASQ_CONF}"
    
    local dns="${DEFAULTS[DNS]}"
    local subnet_oct="${DEFAULTS[SUBNET]}"

    if [[ "${INTERACTIVE_MODE}" == true ]]; then

        if [[ -z "${ARG[DNS]}" ]]; then
            local dns_choice dns_default=1
            case "${dns}" in
                "8.8.8.8") dns_default=1 ;;
                "1.1.1.1") dns_default=2 ;;
                "208.67.222.222") dns_default=3 ;;
                "192.168.${subnet_oct}.1") dns_default=4 ;;
                "") dns_default=1 ;;
                *) dns_default=5 ;;
            esac
            ui_commit_next _ui_commit_dns
            select_from_list dns_choice "DNS server:" "${dns_default}" \
                "Google (8.8.8.8)" \
                "Cloudflare (1.1.1.1)" \
                "OpenDNS (208.67.222.222)" \
                "Local (192.168.${subnet_oct}.1)" \
                "Custom" || return $?
            
            case "${dns_choice}" in
                "Google (8.8.8.8)") dns="8.8.8.8" ;;
                "Cloudflare (1.1.1.1)") dns="1.1.1.1" ;;
                "OpenDNS (208.67.222.222)") dns="208.67.222.222" ;;
                "Local (192.168.${subnet_oct}.1)") dns="192.168.${subnet_oct}.1" ;;
                "Custom") 
                    ui_commit_next _ui_commit_copy DEFAULTS[DNS]
                    ui_ask dns "DNS IP: " "${dns}" validate_ip "Invalid IP address" || return $?
                    ;;
            esac
        fi

        if [[ -z "${ARG[SUBNET]}" ]]; then
            ui_commit_next _ui_commit_copy DEFAULTS[SUBNET]
            ui_ask subnet_oct "Subnet (third octet) [${DEFAULTS[SUBNET]}]: " "${DEFAULTS[SUBNET]}" \
                validate_subnet_octet "Invalid subnet octet. Please enter 0-255" || return $?
        fi
        
        if [[ -z "${ARG[SUBNET]}" ]]; then
            DEFAULTS[SUBNET]="${subnet_oct}"
        fi
        
        if [[ -z "${ARG[DNS]}" ]]; then
            DEFAULTS[DNS]="${dns}"
        fi
    fi
    
    if ! validate_subnet_octet "${subnet_oct}"; then
        warn "Invalid subnet octet: ${subnet_oct} (must be 0-255). Skipping DHCP configuration."
        return 1
    fi
    
    if ! validate_ip "${dns}"; then
        warn "Invalid DNS IP address: ${dns}. Skipping DHCP configuration."
        return 1
    fi
    
    DEFAULTS[SUBNET]="${subnet_oct}"
    
    cat > "${config_file}" << EOF
interface=${DEFAULTS[INTERFACE]}
bind-interfaces
except-interface=lo
dhcp-range=192.168.${DEFAULTS[SUBNET]}.10,192.168.${DEFAULTS[SUBNET]}.250,255.255.255.0,12h
dhcp-option=6,192.168.${DEFAULTS[SUBNET]}.1
dhcp-option=3,192.168.${DEFAULTS[SUBNET]}.1
dhcp-leasefile=${TMP_DIR}/dhcp.leases
dhcp-hostsfile=${STATIC_DHCP_HOSTS_FILE}
dhcp-authoritative
no-hosts
log-queries
log-dhcp
server=${dns}
cache-size=1000
neg-ttl=60
domain-needed
bogus-priv
EOF

    # Ensure the static DHCP hosts file exists so dnsmasq can read it and
    # operators can append reservations at runtime.
    if [[ ! -f "${STATIC_DHCP_HOSTS_FILE}" ]]; then
        : > "${STATIC_DHCP_HOSTS_FILE}"
        if [[ -n "${SUDO_USER:-}" ]]; then
            chown "${SUDO_USER}:${SUDO_USER}" "${STATIC_DHCP_HOSTS_FILE}" 2>/dev/null || true
        fi
        chmod 664 "${STATIC_DHCP_HOSTS_FILE}" 2>/dev/null || true
    fi
        
    log "DHCP configured: Range=192.168.${DEFAULTS[SUBNET]}.10-250, DNS=${dns}"
}

# A spoof domain must be a plain DNS name: no slashes, separators, or
# whitespace that could inject extra dnsmasq configuration lines.
_valid_spoof_domain() {
    local domain="$1"
    [[ ${#domain} -le 253 ]] || return 1
    [[ "${domain}" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)*$ ]]
}

configure_dns_spoof() {
    local rc
    if [[ ${INTERACTIVE_MODE} == true ]]; then
        if [[ -z "${ARG[DNS_SPOOFING]}" ]]; then
            local spoof_default="N" spoof_prompt="Enable DNS spoofing? (y/N): "
            if [[ "${DEFAULTS[DNS_SPOOFING]}" == true ]]; then spoof_default="Y"; spoof_prompt="Enable DNS spoofing? (Y/n): "; fi
            ui_ask_bool enable_dns_spoofing "${spoof_prompt}" DEFAULTS[DNS_SPOOFING] "${spoof_default}" || return $?
            if [[ "${enable_dns_spoofing}" =~ ^[Yy]$ ]]; then  
                DEFAULTS[DNS_SPOOFING]=true
            elif [[ "${enable_dns_spoofing}" =~ ^[Nn]$ ]]; then
                DEFAULTS[DNS_SPOOFING]=false
            fi
        fi
        
        if [[ "${DEFAULTS[DNS_SPOOFING]}" == true && -z "${ARG[SPOOF_TARGET_IP]}" ]]; then
            ui_commit_next _ui_commit_copy DEFAULTS[SPOOF_TARGET_IP]
            ui_ask target_ip "Default Target IP for spoofing (leave empty for AP IP): " "${DEFAULTS[SPOOF_TARGET_IP]}" || return $?
            if [[ -n "${target_ip}" ]]; then
                if validate_ip "${target_ip}"; then
                     DEFAULTS[SPOOF_TARGET_IP]="${target_ip}"
                else
                     warn "Invalid IP, will default to AP IP for non-explicit domains."
                fi
            fi
        fi
    fi

    [[ "${DEFAULTS[DNS_SPOOFING]}" == true ]] || return

    log "Configuring DNS spoofing..."
    
    local default_target="${DEFAULTS[SPOOF_TARGET_IP]}"
    if [[ -n "${default_target}" ]] && ! validate_ip "${default_target}"; then
        warn "Invalid spoof target IP address: ${default_target}. Using AP IP instead."
        default_target=""
        DEFAULTS[SPOOF_TARGET_IP]=""
    fi
    # If default target is still empty, use AP IP
    if [[ -z "${default_target}" ]]; then
        default_target="192.168.${DEFAULTS[SUBNET]}.1"
    fi

    if [[ "${DEFAULTS[SPOOF_DOMAINS]}" == *$'\n'* || "${DEFAULTS[SPOOF_DOMAINS]}" == *$'\r'* ]]; then
        warn "Invalid spoof domains list: newlines are not allowed. Skipping DNS spoofing."
        return 1
    fi

    if [[ -n "${ARG[SPOOF_DOMAINS]}" || -n "${DEFAULTS[SPOOF_DOMAINS]}" ]]; then
        local -a entries=()
        IFS='|' read -ra entries <<< "${DEFAULTS[SPOOF_DOMAINS]}"
        for spoof_entry in "${entries[@]}"; do
            # Check if entry has explicit IP (contains =)
            if [[ "${spoof_entry}" == *"="* ]]; then
                local domain="${spoof_entry%%=*}"
                local target="${spoof_entry#*=}"
                if _valid_spoof_domain "${domain}" && validate_ip "${target}"; then
                    printf 'address=/%s/%s\n' "${domain}" "${target}" >> "${DNSMASQ_CONF}"
                    log "Added DNS spoof: ${spoof_entry}"
                else
                    warn "Invalid format for DNS spoofing entry: ${spoof_entry}. Use Format: domain.com=192.168.1.1"
                fi
            else
                # No IP specified, use default target
                if _valid_spoof_domain "${spoof_entry}"; then
                    printf 'address=/%s/%s\n' "${spoof_entry}" "${default_target}" >> "${DNSMASQ_CONF}"
                    log "Added DNS spoof: ${spoof_entry} -> ${default_target}"
                else
                    warn "Invalid DNS spoofing domain: ${spoof_entry}. Skipping entry."
                fi
            fi
        done
    else
        local collected_domains=""
        while true; do
            ui_ask spoof_entry "Enter domains to spoof (format: domain.com or domain.com=1.2.3.4), empty line to finish: " "" || return $?
            [[ -n "${spoof_entry}" ]] || break
            if [[ "${spoof_entry}" == *"="* ]]; then
                local domain="${spoof_entry%%=*}"
                local target="${spoof_entry#*=}"
                if _valid_spoof_domain "${domain}" && validate_ip "${target}"; then
                    printf 'address=/%s/%s\n' "${domain}" "${target}" >> "${DNSMASQ_CONF}"
                    log "Added DNS spoof: ${spoof_entry}"
                    collected_domains+="${spoof_entry}|"
                else
                    echo "Invalid format. Use: domain.com=192.168.1.1"
                fi
            else
                if _valid_spoof_domain "${spoof_entry}"; then
                    printf 'address=/%s/%s\n' "${spoof_entry}" "${default_target}" >> "${DNSMASQ_CONF}"
                    log "Added DNS spoof: ${spoof_entry} -> ${default_target}"
                    collected_domains+="${spoof_entry}|"
                else
                    echo "Invalid domain: ${spoof_entry}"
                fi
            fi
        done
        # Save back so config serialization picks them up
        DEFAULTS[SPOOF_DOMAINS]="${collected_domains%|}"
    fi

    log "DNS Spoofing Enabled. (configure manually in dnsmasq.conf if needed)"
    configure_doh_blocking
    rc=$?
    (( rc == 3 )) && return 3
    return "${rc}"
}

_static_dhcp_hosts_file() {
    printf '%s' "${STATIC_DHCP_HOSTS_FILE:-${CONFIG_DIR}/dhcp-hosts}"
}

_reload_dnsmasq() {
    local pid_file="${DNSMASQ_PID_FILE:-${TMP_DIR}/dnsmasq.pid}"
    local pid=""

    if [[ -f "${pid_file}" ]]; then
        pid=$(<"${pid_file}")
    fi
    if [[ -z "${pid}" ]]; then
        pid=$(pgrep -f "dnsmasq.*${DNSMASQ_CONF}" | head -1 || true)
    fi
    [[ -n "${pid}" ]] || return 1
    kill -HUP "${pid}" 2>/dev/null
}

# Add/update a static DHCP reservation. Format written:
#   <mac>,<ip>[,<name>]
# Existing entries for the same MAC are replaced.
add_static_dhcp_lease() {
    local mac="$1" ip="$2" name="${3:-}"
    local hosts_file
    hosts_file="$(_static_dhcp_hosts_file)"

    [[ -n "${mac}" ]] || { warn "Static DHCP: MAC address is required"; return 1; }
    [[ -n "${ip}" ]] || { warn "Static DHCP: IP address is required"; return 1; }

    mac="${mac,,}"
    validate_mac "${mac}" || { warn "Static DHCP: invalid MAC address: ${mac}"; return 1; }
    validate_ip "${ip}" || { warn "Static DHCP: invalid IP address: ${ip}"; return 1; }

    local subnet_oct="${DEFAULTS[SUBNET]:-10}"
    local expected_prefix="192.168.${subnet_oct}."
    if [[ "${ip}" != ${expected_prefix}* ]]; then
        warn "Static DHCP: ${ip} is outside the AP subnet (${expected_prefix}0/24)"
        return 1
    fi
    if [[ "${ip}" == "192.168.${subnet_oct}.1" ]]; then
        warn "Static DHCP: ${ip} is the AP gateway address"
        return 1
    fi

    if [[ -n "${name}" ]]; then
        # Keep hostname safe for dnsmasq hosts-file format.
        if [[ ! "${name}" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$ ]]; then
            warn "Static DHCP: invalid hostname '${name}' (use letters/numbers/hyphens)"
            return 1
        fi
    fi

    mkdir -p "$(dirname "${hosts_file}")"
    touch "${hosts_file}"

    local tmp
    tmp=$(mktemp "${hosts_file}.XXXXXX") || { warn "Static DHCP: failed to create temp file"; return 1; }
    # Drop any existing reservation for this MAC (case-insensitive).
    awk -v mac="${mac}" 'BEGIN{IGNORECASE=1}
        /^[[:space:]]*$/ {print; next}
        /^[[:space:]]*#/ {print; next}
        {
            line=$0; sub(/^[[:space:]]+/, "", line)
            split(line, parts, /[,[:space:]]+/)
            if (tolower(parts[1]) == mac) next
        }
        {print}
    ' "${hosts_file}" > "${tmp}" || { rm -f "${tmp}"; warn "Static DHCP: failed to update hosts file"; return 1; }

    if [[ -n "${name}" ]]; then
        printf '%s,%s,%s\n' "${mac}" "${ip}" "${name}" >> "${tmp}"
    else
        printf '%s,%s\n' "${mac}" "${ip}" >> "${tmp}"
    fi

    mv "${tmp}" "${hosts_file}" || { rm -f "${tmp}"; warn "Static DHCP: failed to save hosts file"; return 1; }
    if [[ -n "${SUDO_USER:-}" ]]; then
        chown "${SUDO_USER}:${SUDO_USER}" "${hosts_file}" 2>/dev/null || true
    fi
    chmod 664 "${hosts_file}" 2>/dev/null || true

    if _reload_dnsmasq; then
        log "Static DHCP lease set: ${mac} -> ${ip}${name:+ (${name})}"
        log "Client must renew its DHCP lease (reconnect) to receive the new IP."
        return 0
    fi

    if pgrep -f "dnsmasq.*${DNSMASQ_CONF}" >/dev/null 2>&1; then
        warn "Static DHCP lease saved to ${hosts_file}, but dnsmasq reload failed."
        return 1
    fi

    log "Static DHCP lease saved: ${mac} -> ${ip}${name:+ (${name})} (will apply when dnsmasq starts)"
    return 0
}

_list_static_dhcp_leases() {
    local hosts_file
    hosts_file="$(_static_dhcp_hosts_file)"
    [[ -f "${hosts_file}" ]] || return 0
    awk '
        /^[[:space:]]*$/ {next}
        /^[[:space:]]*#/ {next}
        { gsub(/^[[:space:]]+|[[:space:]]+$/, "", $0); print }
    ' "${hosts_file}"
}

# Parse and apply static DHCP reservations.
# Accepted formats (comma or whitespace separated):
#   mac:ip
#   mac:ip:name
#   mac=ip
#   mac,ip[,name] (dnsmasq-style, when unambiguous)
apply_static_dhcp_leases() {
    local spec="$1"
    local -a entries=()
    local entry mac ip name ok=0 fail=0

    [[ -n "${spec}" ]] || return 0

    # Normalize separators to newlines.
    local normalized
    normalized=$(printf '%s' "${spec}" | tr ',' '\n')

    while IFS= read -r entry; do
        entry="${entry#"${entry%%[![:space:]]*}"}"
        entry="${entry%"${entry##*[![:space:]]}"}"
        [[ -z "${entry}" ]] && continue

        mac="" ip="" name=""
        if [[ "${entry}" =~ ^([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}([:=])(.*)$ ]]; then
            # mac:ip, mac:ip:name, or mac=ip
            mac="${entry:0:17}"
            local rest="${entry:18}"
            ip="${rest%%:*}"
            if [[ "${rest}" == *:* ]]; then
                name="${rest#*:}"
            fi
        elif [[ "${entry}" =~ ^([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}, ]]; then
            # mac,ip[,name] (dnsmasq-style)
            IFS=',' read -r mac ip name <<< "${entry}"
        elif [[ "${entry}" == *"="* ]]; then
            mac="${entry%%=*}"
            ip="${entry#*=}"
        else
            warn "Static DHCP: invalid entry '${entry}' (expected mac:ip or mac:ip:name)"
            ((fail++))
            continue
        fi

        mac="${mac,,}"
        if add_static_dhcp_lease "${mac}" "${ip}" "${name}"; then
            ((ok++))
        else
            ((fail++))
        fi
    done <<< "${normalized}"

    (( ok > 0 )) && log "Static DHCP reservations applied: ${ok} ok, ${fail} failed"
    (( fail == 0 ))
}

configure_static_dhcp() {
    local rc

    if [[ "${INTERACTIVE_MODE}" == true ]]; then
        if [[ -z "${ARG[STATIC_DHCP]}" ]]; then
            local static_default="N" static_prompt="Force static IPs for specific clients (DHCP reservations)? (y/N): "
            if [[ "${DEFAULTS[STATIC_DHCP]}" == true ]]; then static_default="Y"; static_prompt="Force static IPs for specific clients (DHCP reservations)? (Y/n): "; fi
            ui_ask_bool enable_static_dhcp "${static_prompt}" DEFAULTS[STATIC_DHCP] "${static_default}" || return $?
            if [[ "${enable_static_dhcp}" =~ ^[Yy]$ ]]; then
                DEFAULTS[STATIC_DHCP]=true
            else
                DEFAULTS[STATIC_DHCP]=false
            fi
        fi

        if [[ "${DEFAULTS[STATIC_DHCP]}" == true && -z "${ARG[STATIC_DHCP_LEASES]}" ]]; then
            echo "Enter static leases as mac:ip or mac:ip:name, separated by commas." >&2
            echo "Example: aa:bb:cc:dd:ee:ff:192.168.${DEFAULTS[SUBNET]}.50,11:22:33:44:55:66:192.168.${DEFAULTS[SUBNET]}.51:phone" >&2
            local leases=""
            ui_ask leases "Static DHCP leases (leave empty to skip/add later): " "${DEFAULTS[STATIC_DHCP_LEASES]}" || return $?
            DEFAULTS[STATIC_DHCP_LEASES]="${leases}"
        fi
    fi

    [[ "${DEFAULTS[STATIC_DHCP]}" == true ]] || return 0

    # Ensure hosts file exists (also created during DHCP config, but be safe).
    local hosts_file
    hosts_file="$(_static_dhcp_hosts_file)"
    mkdir -p "$(dirname "${hosts_file}")"
    touch "${hosts_file}"

    if [[ -n "${DEFAULTS[STATIC_DHCP_LEASES]}" ]]; then
        apply_static_dhcp_leases "${DEFAULTS[STATIC_DHCP_LEASES]}"
        rc=$?
        (( rc == 3 )) && return 3
        return "${rc}"
    fi

    log "Static DHCP reservations enabled (no entries provided). Press 's' while running to add one, or edit ${hosts_file}."
    return 0
}

# Interactive runtime manager (called from main loop when AP is running).
manage_static_dhcp_interactive() {
    local hosts_file
    hosts_file="$(_static_dhcp_hosts_file)"

    # Pause the in-place dashboard while prompting.
    if [[ -t 2 ]]; then
        tput cup 0 0 >&2 2>/dev/null
        tput ed >&2 2>/dev/null
    fi

    echo >&2
    echo "=== Static DHCP reservation ===" >&2
    echo "Reservations file: ${hosts_file}" >&2
    echo "Current reservations:" >&2
    local existing
    existing="$(_list_static_dhcp_leases)"
    if [[ -n "${existing}" ]]; then
        printf '%s\n' "${existing}" | sed 's/^/  /' >&2
    else
        echo "  (none)" >&2
    fi
    echo >&2

    # Collect known clients from current lease/neigh state.
    local -a clients=()
    local -A seen_mac=()
    local mac ip hostname line

    if [[ -f "${TMP_DIR}/dhcp.leases" ]]; then
        while read -r _ mac ip hostname _; do
            [[ "${mac}" =~ ^([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}$ ]] || continue
            mac="${mac,,}"
            [[ -n "${seen_mac[${mac}]:-}" ]] && continue
            seen_mac["${mac}"]=1
            [[ "${hostname}" == "*" ]] && hostname=""
            clients+=("${mac}|${ip}|${hostname}")
        done < "${TMP_DIR}/dhcp.leases"
    fi

    # Also include ARP neighbors not present in leases.
    local neigh_ip neigh_mac
    while read -r neigh_ip _ _ neigh_mac _; do
        [[ "${neigh_mac}" =~ ^([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}$ ]] || continue
        neigh_mac="${neigh_mac,,}"
        [[ -n "${seen_mac[${neigh_mac}]:-}" ]] && continue
        seen_mac["${neigh_mac}"]=1
        clients+=("${neigh_mac}|${neigh_ip}|")
    done < <(ip neigh show dev "${DEFAULTS[INTERFACE]}" 2>/dev/null | awk '$1 ~ /^[0-9]+\./ && $3=="lladdr" {print $1, $2, $3, $4, $5}')

    if (( ${#clients[@]} > 0 )); then
        echo "Known clients:" >&2
        local i=1
        for line in "${clients[@]}"; do
            IFS='|' read -r mac ip hostname <<< "${line}"
            printf '  [%d] %s  %s%s\n' "${i}" "${mac}" "${ip:-N/A}" "${hostname:+  (${hostname})}" >&2
            ((i++))
        done
        echo "  [m] Enter MAC manually" >&2
        echo >&2

        local choice=""
        printf 'Select client [1-%d or m, Enter to cancel]: ' "${#clients[@]}" >&2
        IFS= read -r choice || true
        choice="${choice#"${choice%%[![:space:]]*}"}"
        choice="${choice%"${choice##*[![:space:]]}"}"
        [[ -z "${choice}" ]] && { echo "Cancelled." >&2; sleep 1; return 0; }

        if [[ "${choice}" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= ${#clients[@]} )); then
            IFS='|' read -r mac ip hostname <<< "${clients[$((choice-1))]}"
        elif [[ "${choice}" =~ ^[mM]$ ]]; then
            mac=""; ip=""; hostname=""
        else
            echo "Invalid selection." >&2
            sleep 1
            return 1
        fi
    else
        echo "No connected clients detected yet; you can still enter a MAC manually." >&2
        mac=""; ip=""; hostname=""
    fi

    if [[ -z "${mac}" ]]; then
        printf 'Client MAC address (aa:bb:cc:dd:ee:ff): ' >&2
        IFS= read -r mac || true
        mac="${mac#"${mac%%[![:space:]]*}"}"
        mac="${mac%"${mac##*[![:space:]]}"}"
    fi
    [[ -n "${mac}" ]] || { echo "Cancelled." >&2; sleep 1; return 0; }
    mac="${mac,,}"
    if ! validate_mac "${mac}"; then
        echo "Invalid MAC address: ${mac}" >&2
        sleep 1
        return 1
    fi

    local default_ip="${ip:-192.168.${DEFAULTS[SUBNET]:-10}.50}"
    local new_ip=""
    printf 'IP to assign for %s [%s]: ' "${mac}" "${default_ip}" >&2
    IFS= read -r new_ip || true
    new_ip="${new_ip#"${new_ip%%[![:space:]]*}"}"
    new_ip="${new_ip%"${new_ip##*[![:space:]]}"}"
    [[ -n "${new_ip}" ]] || new_ip="${default_ip}"

    local name=""
    printf 'Optional hostname [%s] (Enter to skip): ' "${hostname:-}" >&2
    IFS= read -r name || true
    name="${name#"${name%%[![:space:]]*}"}"
    name="${name%"${name##*[![:space:]]}"}"
    [[ -n "${name}" ]] || name="${hostname:-}"

    echo >&2
    if add_static_dhcp_lease "${mac}" "${new_ip}" "${name}"; then
        echo "Saved. The client must reconnect (or renew DHCP) to get ${new_ip}." >&2
    else
        echo "Failed to apply static DHCP reservation." >&2
    fi
    echo "Press Enter to return to the live monitor..." >&2
    IFS= read -r _ || true
}

configure_doh_blocking() {
    if [[ ${INTERACTIVE_MODE} == true ]]; then
        if [[ -z "${ARG[BLOCK_DOH]}" ]]; then
            local doh_default="N" doh_prompt="Block DNS-over-HTTPS (DoH) to enforce DNS spoofing? (y/N): "
            if [[ "${DEFAULTS[BLOCK_DOH]}" == true ]]; then doh_default="Y"; doh_prompt="Block DNS-over-HTTPS (DoH) to enforce DNS spoofing? (Y/n): "; fi
            ui_ask_bool enable_doh_blocking "${doh_prompt}" DEFAULTS[BLOCK_DOH] "${doh_default}" || return $?
            if [[ "${enable_doh_blocking}" =~ ^[Yy]$ ]]; then
                DEFAULTS[BLOCK_DOH]=true
            elif [[ "${enable_doh_blocking}" =~ ^[Nn]$ ]]; then
                DEFAULTS[BLOCK_DOH]=false
            fi
        fi
    fi

    [[ "${DEFAULTS[BLOCK_DOH]}" == true ]] || return

    log "Configuring DNS-over-HTTPS (DoH) blocking..."
    
    # Block HTTPS traffic to known DoH providers
    for doh_ip in "${DOH_PROVIDERS[@]}"; do
        IPTABLES_RULES+=(
            "iptables -I FORWARD -d ${doh_ip} -p tcp --dport 443 -j REJECT --reject-with tcp-reset"
        )
        log "Blocking DoH provider: ${doh_ip}"
    done
    
    # Redirect all DNS queries (port 53) to local dnsmasq server
    IPTABLES_RULES+=(
        "iptables -t nat -I PREROUTING -i ${DEFAULTS[INTERFACE]} -p udp --dport 53 -j REDIRECT --to-port 53"
        "iptables -t nat -I PREROUTING -i ${DEFAULTS[INTERFACE]} -p tcp --dport 53 -j REDIRECT --to-port 53"
    )
    
    if [[ "${DEFAULTS[VPN_ROUTING]}" == true ]]; then
        IPTABLES_RULES+=(
            "iptables -t mangle -A OUTPUT -p udp --dport 53 -j MARK --set-mark 0x100"
            "iptables -t mangle -A OUTPUT -p tcp --dport 53 -j MARK --set-mark 0x100"
        )
    fi

    log "DoH blocking enabled. All DNS traffic will be redirected to local DNS server."
}