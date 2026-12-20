#!/bin/bash
# Proxy Modes:
# 1. TRANSPARENT_LOCAL: Intercepts traffic locally on AP. Clients -> AP (8080) -> Internet
# 2. TRANSPARENT_UPSTREAM (redsocks): Intercepts traffic and forwards to an external proxy. Clients -> AP -> Redsocks -> External Proxy -> Internet
# 3. REMOTE_DNAT (iptables): Simple DNAT forwarding to an external IP. Clients -> AP -> Destination (DNAT)

configure_proxy() {
    local proxy_mode="${DEFAULTS[PROXY_MODE]:-}"
    local proxy_host="${DEFAULTS[PROXY_HOST]}"
    local proxy_port="${DEFAULTS[PROXY_PORT]}"
    local proxy_type="${DEFAULTS[PROXY_TYPE]}"
    local proxy_user="${DEFAULTS[PROXY_USER]}"
    local proxy_pass="${DEFAULTS[PROXY_PASS]}"

    if [[ ${INTERACTIVE_MODE} == true ]]; then
        if [[ -z "${ARG[PROXY_ENABLED]}" ]]; then
            local proxy_default="N" proxy_prompt="Enable proxy routing? (y/N): "
            if [[ "${DEFAULTS[PROXY_ENABLED]}" == true ]]; then proxy_default="Y"; proxy_prompt="Enable proxy routing? (Y/n): "; fi
            ui_ask_bool enable_proxy "${proxy_prompt}" DEFAULTS[PROXY_ENABLED] "${proxy_default}" || return $?
            if [[ "${enable_proxy}" =~ ^[Yy]$ ]]; then
                DEFAULTS[PROXY_ENABLED]=true
            elif [[ "${enable_proxy}" =~ ^[Nn]$ ]]; then
                DEFAULTS[PROXY_ENABLED]=false
            fi
        fi
    fi

    [[ "${DEFAULTS[PROXY_ENABLED]}" == true ]] || return

    # Determine Proxy Mode
    if [[ ${INTERACTIVE_MODE} == true && -z "${ARG[PROXY_MODE]}" ]]; then
        echo "Select Proxy Mode:"
        local mode_choice mode_default=1
        case "${proxy_mode}" in
            TRANSPARENT_LOCAL) mode_default=1 ;;
            TRANSPARENT_UPSTREAM) mode_default=2 ;;
            REMOTE_DNAT) mode_default=3 ;;
        esac
        ui_commit_next _ui_commit_proxy_mode
        select_from_list mode_choice "Proxy Mode:" "${mode_default}" \
            "Local Transparent Proxy (Intercept traffic on this AP)" \
            "Upstream Proxy (Forward to external HTTP/SOCKS proxy via redsocks)" \
            "Remote Forwarding (Simple DNAT to external IP:Port)" || return $?
        
        case "${mode_choice}" in
            "Local Transparent Proxy"*) proxy_mode="TRANSPARENT_LOCAL" ;;
            "Upstream Proxy"*)          proxy_mode="TRANSPARENT_UPSTREAM" ;;
            "Remote Forwarding"*)       proxy_mode="REMOTE_DNAT" ;;
        esac
        
        # Only set if not already set by arg (double check, though the outer if checks this too)
        if [[ -z "${ARG[PROXY_MODE]}" ]]; then
             DEFAULTS[PROXY_MODE]="${proxy_mode}"
        fi
    fi

    case "${proxy_mode}" in
        "TRANSPARENT_LOCAL"|"TRANSPARENT_UPSTREAM"|"REMOTE_DNAT")
            ;;
        *)
            # Fallback/Default if arguments were odd
            proxy_mode="TRANSPARENT_LOCAL" # Default
            ;;
    esac
    DEFAULTS[PROXY_MODE]="${proxy_mode}"

    # Configure specific parameters
    if [[ "${proxy_mode}" == "TRANSPARENT_UPSTREAM" || "${proxy_mode}" == "REMOTE_DNAT" ]]; then
        if [[ -z "${ARG[PROXY_HOST]}" ]]; then
            if [[ "${INTERACTIVE_MODE}" != true ]]; then
                error "Proxy host required for ${proxy_mode} (use --proxy-host)"
            fi
            ui_commit_next _ui_commit_copy DEFAULTS[PROXY_HOST]
            ui_ask proxy_host "Proxy/Remote Host IP: " "${proxy_host}" || return $?
            DEFAULTS[PROXY_HOST]="${proxy_host}"
        fi
    fi

    if [[ -z "${ARG[PROXY_PORT]}" ]]; then
        if [[ ${INTERACTIVE_MODE} == true ]]; then
            ui_commit_next _ui_commit_copy DEFAULTS[PROXY_PORT]
            ui_ask proxy_port "Proxy/Remote Port (default 8080): " "${DEFAULTS[PROXY_PORT]:-8080}" \
                validate_port "Invalid port. Please enter a value between 1 and 65535." || return $?
        else
            proxy_port="${DEFAULTS[PROXY_PORT]:-8080}"
        fi
        DEFAULTS[PROXY_PORT]="${proxy_port}"
    fi

    if [[ "${proxy_mode}" == "TRANSPARENT_UPSTREAM" || "${proxy_mode}" == "TRANSPARENT_LOCAL" || "${proxy_mode}" == "REMOTE_DNAT" ]]; then
         if [[ -z "${ARG[PROXY_USER]}" ]]; then
             if [[ ${INTERACTIVE_MODE} == true ]]; then
                ui_commit_next _ui_commit_copy DEFAULTS[PROXY_USER]
                ui_ask user_input "Proxy Username (optional): " "${DEFAULTS[PROXY_USER]}" || return $?
                DEFAULTS[PROXY_USER]="${user_input:-"${DEFAULTS[PROXY_USER]}"}"
             fi
         fi

         if [[ -n "${DEFAULTS[PROXY_USER]}" && -z "${ARG[PROXY_PASS]}" ]]; then
             if [[ ${INTERACTIVE_MODE} == true ]]; then
                ui_commit_next _ui_commit_copy DEFAULTS[PROXY_PASS]
                ui_ask user_input "Proxy Password: " "${DEFAULTS[PROXY_PASS]}" "" "" true || return $?
                DEFAULTS[PROXY_PASS]="${user_input:-"${DEFAULTS[PROXY_PASS]}"}"
             fi
         fi
    fi

    if [[ "${proxy_mode}" == "TRANSPARENT_UPSTREAM" && ${INTERACTIVE_MODE} == true ]]; then
         if [[ -z "${ARG[PROXY_TYPE]}" ]]; then
             local type_choice
             ui_commit_next _ui_commit_proxy_type
             select_from_list type_choice "Upstream Proxy Type:" "HTTP" "SOCKS4" "SOCKS5" || return $?
             DEFAULTS[PROXY_TYPE]="${type_choice,,}"
         fi
    fi

    if [[ "${DEFAULTS[PROXY_ENABLED]}" == true ]]; then
        if [[ "${proxy_mode}" == "TRANSPARENT_UPSTREAM" || "${proxy_mode}" == "REMOTE_DNAT" ]]; then
            if [[ -z "${DEFAULTS[PROXY_HOST]}" ]]; then
                warn "Proxy host is required for ${proxy_mode} (use --proxy-host). Skipping proxy feature."
                DEFAULTS[PROXY_ENABLED]=false
                return 1
            fi
            if ! validate_host "${DEFAULTS[PROXY_HOST]}"; then
                warn "Invalid proxy host: ${DEFAULTS[PROXY_HOST]}. Skipping proxy feature."
                DEFAULTS[PROXY_ENABLED]=false
                return 1
            fi
        fi

        if ! validate_port "${DEFAULTS[PROXY_PORT]:-}"; then
            warn "Invalid proxy port: ${DEFAULTS[PROXY_PORT]:-<empty>} (expected 1-65535). Skipping proxy feature."
            DEFAULTS[PROXY_ENABLED]=false
            return 1
        fi

        if [[ "${proxy_mode}" == "TRANSPARENT_UPSTREAM" ]]; then
            if [[ -z "${DEFAULTS[PROXY_TYPE]}" ]]; then
                warn "Proxy type is required for Upstream Proxy (use --proxy-type). Skipping proxy feature."
                DEFAULTS[PROXY_ENABLED]=false
                return 1
            fi
            case "${DEFAULTS[PROXY_TYPE],,}" in
                http|socks4|socks5)
                    DEFAULTS[PROXY_TYPE]="${DEFAULTS[PROXY_TYPE],,}"
                    ;;
                *)
                    warn "Invalid proxy type: ${DEFAULTS[PROXY_TYPE]} (must be http, socks4, or socks5). Skipping proxy feature."
                    DEFAULTS[PROXY_ENABLED]=false
                    return 1
                    ;;
            esac
        fi
    fi

    log "Proxy configured. Mode: ${proxy_mode}"
    setup_proxy
}

setup_proxy() {
    [[ "${DEFAULTS[PROXY_ENABLED]}" == true ]] || return 0
    local mode="${DEFAULTS[PROXY_MODE]}"

    case "${mode}" in
        "TRANSPARENT_LOCAL")
            setup_local_transparent_proxy
            ;;
        "TRANSPARENT_UPSTREAM")
            setup_redsocks_upstream
            ;;
        "REMOTE_DNAT")
            setup_remote_dnat
            ;;
        *)
            # Default to local transparent proxy
            setup_local_transparent_proxy
            ;;
    esac
}

setup_local_transparent_proxy() {
    local port="${DEFAULTS[PROXY_PORT]:-8080}"

    if [[ "${DEFAULTS[VPN_ROUTING]}" == true ]]; then
        warn "TRANSPARENT_LOCAL proxy is incompatible with VPN routing: the proxy tool's" \
              "re-originated traffic cannot be marked and will leak outside the VPN." \
              "Use --proxy (redsocks) with --vpn instead. Skipping proxy feature."
        DEFAULTS[PROXY_ENABLED]=false
        return 1
    fi

    log "Setting up Local Transparent Proxy on port ${port}..."
    enable_forwarding

    # Redirect HTTP/HTTPS to local proxy port
    IPTABLES_RULES+=(
        "iptables -t nat -I PREROUTING -i ${DEFAULTS[INTERFACE]} -p tcp --dport 80 -j REDIRECT --to-port ${port}"
        "iptables -t nat -I PREROUTING -i ${DEFAULTS[INTERFACE]} -p tcp --dport 443 -j REDIRECT --to-port ${port}"
    )

    log "Transparent proxy redirection applied. Please ensure your proxy tool is listening on port ${port}."
    return 0
}

setup_remote_dnat() {
    local proxy_ip="${DEFAULTS[PROXY_HOST]}"
    local proxy_port="${DEFAULTS[PROXY_PORT]}"
    
    if [[ -z "${proxy_ip}" || -z "${proxy_port}" ]]; then
        warn "Remote Host/Port required for Remote DNAT. Skipping proxy feature."
        DEFAULTS[PROXY_ENABLED]=false
        return 1
    fi

    if [[ "${DEFAULTS[VPN_ROUTING]}" == true ]]; then
        warn "REMOTE_DNAT proxy is incompatible with the VPN kill switch: DNAT'd" \
              "traffic is forwarded toward the external DNAT host via the normal" \
              "interface, not vpn_interface, and is dropped by the kill switch." \
              "Either disable VPN routing or use --proxy (redsocks)." \
              "Skipping proxy feature."
        DEFAULTS[PROXY_ENABLED]=false
        return 1
    fi

    log "Setting up Remote Forwarding (DNAT) to ${proxy_ip}:${proxy_port}..."
    IPTABLES_RULES+=(
        "iptables -t nat -I PREROUTING -i ${DEFAULTS[INTERFACE]} -p tcp --dport 80  -j DNAT --to-destination ${proxy_ip}:${proxy_port}"
        "iptables -t nat -I PREROUTING -i ${DEFAULTS[INTERFACE]} -p tcp --dport 443 -j DNAT --to-destination ${proxy_ip}:${proxy_port}"
    )
}

# Escape a value for a double-quoted redsocks config string so credentials
# containing quotes, backslashes, semicolons, or control characters cannot
# break the config or inject extra directives.
_redsocks_escape_string() {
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
    printf '%s' "${out}"
}

setup_redsocks_upstream() {
    local proxy_host="${DEFAULTS[PROXY_HOST]}"
    local proxy_port="${DEFAULTS[PROXY_PORT]}"
    local proxy_type="${DEFAULTS[PROXY_TYPE]}"
    local proxy_user="${DEFAULTS[PROXY_USER]:-}"
    local proxy_pass="${DEFAULTS[PROXY_PASS]:-}"

    if ! command -v redsocks >/dev/null; then
        warn "redsocks not installed. Cannot setup upstream proxying."
        return 1
    fi
    
    local redsocks_type="http-connect"
    case "${proxy_type}" in
        http)   redsocks_type="http-connect" ;;
        socks4) redsocks_type="socks4" ;;
        socks5) redsocks_type="socks5" ;;
    esac

    log "Setting up Upstream Proxy via redsocks (${proxy_type}://${proxy_host}:${proxy_port})..."
    local redsocks_conf="${REDSOCKS_CONF}"
    local redsocks_user="nobody"
    local redsocks_group=""
    redsocks_group=$(id -gn "${redsocks_user}" 2>/dev/null || true)

    # Restrict permissions BEFORE writing credentials into the file.
    # redsocks reads the config as root, then drops privileges itself via
    # the base { user/group } directives (its CLI has no -u option).
    touch "${redsocks_conf}"
    chmod 600 "${redsocks_conf}"

    cat > "${redsocks_conf}" << EOF
base {
    log_debug = off;
    log_info = on;
    log = "file:${REDSOCKS_LOG}";
    daemon = off;
    user = "${redsocks_user}";
EOF
    if [[ -n "${redsocks_group}" ]]; then
        echo "    group = \"${redsocks_group}\";" >> "${redsocks_conf}"
    fi
    cat >> "${redsocks_conf}" << EOF
    redirector = iptables;
}

redsocks {
    local_ip = 127.0.0.1;
    local_port = 12345;
    ip = ${proxy_host};
    port = ${proxy_port};
    type = ${redsocks_type};
EOF
    if [[ -n "${proxy_user}" ]]; then
        local redsocks_login redsocks_password
        redsocks_login=$(_redsocks_escape_string "${proxy_user}")
        redsocks_password=$(_redsocks_escape_string "${proxy_pass}")
        printf '    login = "%s";\n' "${redsocks_login}" >> "${redsocks_conf}"
        printf '    password = "%s";\n' "${redsocks_password}" >> "${redsocks_conf}"
    fi
    echo "}" >> "${redsocks_conf}"

    # Run in the foreground as a tracked background job so PID tracking
    # does not depend on redsocks writing a pidfile after dropping to nobody.
    redsocks -c "${redsocks_conf}" >> "${REDSOCKS_LOG}" 2>&1 &
    local redsocks_pid=$!

    sleep 1
    local redsocks_state=""
    if [[ -r "/proc/${redsocks_pid}/stat" ]]; then
        read -r _ _ redsocks_state _ < "/proc/${redsocks_pid}/stat"
    fi
    if ! kill -0 "${redsocks_pid}" 2>/dev/null || [[ "${redsocks_state}" == "Z" ]]; then
        warn "Failed to start redsocks"
        wait "${redsocks_pid}" 2>/dev/null || true
        return 1
    fi

    PIDS+=("${redsocks_pid}")
    log "Redsocks started with PID: ${redsocks_pid}"
    IPTABLES_RULES+=(
        "iptables -t nat -I PREROUTING -i ${DEFAULTS[INTERFACE]} -p tcp --dport 80 -j REDIRECT --to-port 12345"
        "iptables -t nat -I PREROUTING -i ${DEFAULTS[INTERFACE]} -p tcp --dport 443 -j REDIRECT --to-port 12345"
    )
    if [[ "${DEFAULTS[VPN_ROUTING]}" == true ]]; then
        IPTABLES_RULES+=(
            "iptables -t mangle -A OUTPUT -p tcp -m owner --uid-owner nobody -j MARK --set-mark 0x100"
        )
    fi
}