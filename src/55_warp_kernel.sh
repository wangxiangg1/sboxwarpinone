# ------------------------------------------------------------------------------
# 内核态 WireGuard WARP、多出口容灾、保活与服务管理
# ------------------------------------------------------------------------------

WARP_DIR="${CONF_DIR}/warp"
WARP_FILE="${WARP_DIR}/accounts.json"
WARP_ROUTE_BACKUP="${WARP_DIR}/route-final.before-warp"
WARP_FALLBACK_STATE="${WARP_DIR}/fallback.state"
WARP_PAUSE_FLAG="${WARP_DIR}/paused"
WARP_PIN_FILE="${WARP_DIR}/pin-lane"
WARP_YT_STACK_FILE="${WARP_DIR}/yt-stack"
WARP_FALLBACK_DIRECT="${WARP_FALLBACK_DIRECT:-1}"
WARP_LOG="/var/log/sbox-warp.log"
WARP_LOCK_DIR="${WARP_DIR}/.lock"
WARP_PEER_KEY="bmXOC+F1FxEMF9dyiK2H5/1SUtzH0JuVo51h2wPfgyo="
WARP_POOL_V4="162.159.192.1:2408 162.159.195.1:2408 188.114.96.1:2408 188.114.97.1:2408"
WARP_POOL_V6="[2606:4700:d0::a29f:c001]:2408 [2606:4700:d0::a29f:c101]:2408 [2606:4700:d1::a29f:c001]:2408 [2606:4700:d1::a29f:c101]:2408"
WARP_POOL="$WARP_POOL_V4"
WARP_CHECK_URL="https://www.cloudflare.com/cdn-cgi/trace"
WARP_INTERVAL="180"
WARP_EXIT_IP_CACHE_AT=0
WARP_EXIT_IP_CACHE=""

warp_log() {
    _warp_message="[$(date '+%Y-%m-%d %H:%M:%S')] $*"
    if [ -t 1 ]; then
        printf '%s\n' "$_warp_message"
    fi
    mkdir -p "$(dirname "$WARP_LOG")" 2>/dev/null || true
    printf '%s\n' "$_warp_message" >> "$WARP_LOG" 2>/dev/null || true
    if [ -f "$WARP_LOG" ] && [ "$(wc -l < "$WARP_LOG")" -gt 250 ]; then
        tail -n 200 "$WARP_LOG" > "${WARP_LOG}.tmp.$$" && mv -f "${WARP_LOG}.tmp.$$" "$WARP_LOG"
    fi
}

warp_prepare_store() {
    mkdir -p "$WARP_DIR" || return 1
    chmod 700 "$WARP_DIR" 2>/dev/null || true
    if [ ! -f "$WARP_FILE" ]; then
        printf '[]\n' > "$WARP_FILE" || return 1
    fi
    chmod 600 "$WARP_FILE" 2>/dev/null || true
    jq -e 'type == "array"' "$WARP_FILE" >/dev/null 2>&1
}

ensure_warp_deps() {
    _warp_missing=""
    for _warp_command in curl jq ip wg; do
        command -v "$_warp_command" >/dev/null 2>&1 || _warp_missing="${_warp_missing} $_warp_command"
    done
    [ -z "$_warp_missing" ] && return 0
    case "$OS_TYPE" in
        alpine)
            install_pkg curl ca-certificates jq iproute2 wireguard-tools-wg
            ;;
        debian)
            install_pkg curl ca-certificates jq iproute2 wireguard-tools
            ;;
        *)
            err "❌ 内核态 WARP 仅支持 Alpine、Debian 与 Ubuntu"
            return 1
            ;;
    esac
}

warp_lock() {
    mkdir -p "$WARP_DIR" || return 1
    chmod 700 "$WARP_DIR" 2>/dev/null || true
    if mkdir "$WARP_LOCK_DIR" 2>/dev/null; then
        printf '%s\n' "$$" > "${WARP_LOCK_DIR}/pid"
        return 0
    fi
    _warp_lock_pid=$(cat "${WARP_LOCK_DIR}/pid" 2>/dev/null || true)
    case "$_warp_lock_pid" in
        ''|*[!0-9]*) ;;
        *)
            if ! kill -0 "$_warp_lock_pid" 2>/dev/null; then
                rm -f "${WARP_LOCK_DIR}/pid"
                rmdir "$WARP_LOCK_DIR" 2>/dev/null || true
                if mkdir "$WARP_LOCK_DIR" 2>/dev/null; then
                    printf '%s\n' "$$" > "${WARP_LOCK_DIR}/pid"
                    return 0
                fi
            fi
            ;;
    esac
    warn "⚠️ WARP 管理任务正在运行，请稍后再试。"
    return 1
}

warp_unlock() {
    _warp_lock_pid=$(cat "${WARP_LOCK_DIR}/pid" 2>/dev/null || true)
    [ "$_warp_lock_pid" = "$$" ] || return 0
    rm -f "${WARP_LOCK_DIR}/pid"
    rmdir "$WARP_LOCK_DIR" 2>/dev/null || true
}

warp_interface_name() {
    printf 'sboxwg%s\n' "$1"
}

warp_route_table() {
    printf '5210%s\n' "$1"
}

warp_is_v6_endpoint() {
    case "${1:-}" in
        \[*\]:*) return 0 ;;
        *) return 1 ;;
    esac
}

warp_host_has_v6() {
    if [ -n "${IPV6:-}" ]; then
        return 0
    fi
    if command -v ip >/dev/null 2>&1; then
        if [ -n "$(ip -6 route show default 2>/dev/null | head -n1)" ] ||
           [ -n "$(ip -6 route show table main default 2>/dev/null | head -n1)" ]; then
            return 0
        fi
    fi
    return 1
}

warp_prefer_v6_endpoint() {
    if [ -z "${IPV4:-}" ] && [ -z "${IPV6:-}" ] && command -v detect_ip >/dev/null 2>&1; then
        detect_ip >/dev/null 2>&1 || true
    fi
    [ -z "${IPV4:-}" ] && warp_host_has_v6
}

warp_active_pool() {
    case "${1:-}" in
        4) printf '%s\n' "$WARP_POOL_V4" ;;
        6) printf '%s\n' "$WARP_POOL_V6" ;;
        *)
            if warp_prefer_v6_endpoint; then
                printf '%s\n' "$WARP_POOL_V6"
            else
                printf '%s\n' "$WARP_POOL"
            fi
            ;;
    esac
}

warp_initial_endpoint() {
    _warp_pool=$(warp_active_pool "${2:-}")
    case "$1" in
        1) printf '%s\n' "${_warp_pool%% *}" ;;
        2) _warp_rest=${_warp_pool#* }; printf '%s\n' "${_warp_rest%% *}" ;;
        3) _warp_rest=${_warp_pool#* }; _warp_rest=${_warp_rest#* }; printf '%s\n' "${_warp_rest%% *}" ;;
    esac
}

warp_next_endpoint() {
    _warp_current="$1"
    if warp_is_v6_endpoint "$_warp_current"; then
        _warp_pool="$WARP_POOL_V6"
    elif warp_prefer_v6_endpoint; then
        printf '%s\n' "${WARP_POOL_V6%% *}"
        return 0
    else
        _warp_pool="$WARP_POOL"
    fi
    _warp_next="${_warp_pool%% *}"
    _warp_found=0
    for _warp_endpoint in $_warp_pool; do
        if [ "$_warp_found" = "1" ]; then
            _warp_next="$_warp_endpoint"
            break
        fi
        [ "$_warp_endpoint" = "$_warp_current" ] && _warp_found=1
    done
    printf '%s\n' "$_warp_next"
}

warp_account_json() {
    jq -c --argjson slot "$1" '.[] | select(.slot == $slot)' "$WARP_FILE"
}

warp_account_value() {
    _warp_account=$(warp_account_json "$1") || return 1
    [ -n "$_warp_account" ] || return 1
    printf '%s\n' "$_warp_account" | jq -r "$2"
}

warp_save_account() {
    _warp_slot="$1"
    _warp_replacement="$2"
    _warp_tmp=$(mktemp "${WARP_DIR}/accounts.XXXXXX") || return 1
    chmod 600 "$_warp_tmp" 2>/dev/null || true
    if ! jq --argjson slot "$_warp_slot" --argjson replacement "$_warp_replacement" \
        'map(select(.slot != $slot)) + [$replacement] | sort_by(.slot)' \
        "$WARP_FILE" > "$_warp_tmp"; then
        rm -f "$_warp_tmp"
        return 1
    fi
    chmod 600 "$_warp_tmp" 2>/dev/null || true
    mv -f "$_warp_tmp" "$WARP_FILE"
}

warp_update_account_state() {
    _warp_slot="$1"
    _warp_endpoint="$2"
    _warp_failures="$3"
    _warp_heal_count="$4"
    _warp_next_retry="$5"
    _warp_tmp=$(mktemp "${WARP_DIR}/accounts.XXXXXX") || return 1
    chmod 600 "$_warp_tmp" 2>/dev/null || true
    if ! jq --argjson slot "$_warp_slot" --arg endpoint "$_warp_endpoint" \
        --argjson failures "$_warp_failures" --argjson heals "$_warp_heal_count" \
        --argjson retry "$_warp_next_retry" \
        'map(if .slot == $slot then .endpoint = $endpoint | .failures = $failures | .heal_count = $heals | .next_retry = $retry else . end)' \
        "$WARP_FILE" > "$_warp_tmp"; then
        rm -f "$_warp_tmp"
        return 1
    fi
    chmod 600 "$_warp_tmp" 2>/dev/null || true
    mv -f "$_warp_tmp" "$WARP_FILE"
}

warp_register_account() {
    _warp_slot="$1"
    _warp_attempt=1
    while [ "$_warp_attempt" -le 3 ]; do
        _warp_private=$(wg genkey 2>/dev/null) || return 1
        _warp_public=$(printf '%s\n' "$_warp_private" | wg pubkey 2>/dev/null) || return 1
        _warp_tos=$(date -u '+%Y-%m-%dT%H:%M:%S.000Z')
        _warp_payload=$(jq -nc --arg key "$_warp_public" --arg tos "$_warp_tos" \
            '{key:$key,install_id:"",fcm_token:"",tos:$tos,model:"PC",type:"Android",locale:"en_US"}') || return 1
        _warp_reg_flags=""
        if warp_prefer_v6_endpoint; then
            _warp_reg_flags="-6"
        fi
        _warp_response=$(curl -fsSL $_warp_reg_flags --connect-timeout 8 --max-time 20 \
            -X POST 'https://api.cloudflareclient.com/v0a2158/reg' \
            -H 'User-Agent: okhttp/3.12.1' \
            -H 'Content-Type: application/json; charset=UTF-8' \
            -d "$_warp_payload" 2>/dev/null || true)
        if [ -z "$_warp_response" ] && [ -z "$_warp_reg_flags" ] && warp_host_has_v6; then
            _warp_response=$(curl -fsSL -6 --connect-timeout 8 --max-time 20 \
                -X POST 'https://api.cloudflareclient.com/v0a2158/reg' \
                -H 'User-Agent: okhttp/3.12.1' \
                -H 'Content-Type: application/json; charset=UTF-8' \
                -d "$_warp_payload" 2>/dev/null || true)
        elif [ -z "$_warp_response" ] && [ -n "$_warp_reg_flags" ]; then
            _warp_response=$(curl -fsSL --connect-timeout 8 --max-time 20 \
                -X POST 'https://api.cloudflareclient.com/v0a2158/reg' \
                -H 'User-Agent: okhttp/3.12.1' \
                -H 'Content-Type: application/json; charset=UTF-8' \
                -d "$_warp_payload" 2>/dev/null || true)
        fi
        _warp_v4=$(printf '%s' "$_warp_response" | jq -r '.config.interface.addresses.v4 // empty' 2>/dev/null || true)
        _warp_v6=$(printf '%s' "$_warp_response" | jq -r '.config.interface.addresses.v6 // empty' 2>/dev/null || true)
        _warp_id=$(printf '%s' "$_warp_response" | jq -r '.id // empty' 2>/dev/null || true)
        _warp_v4=${_warp_v4%%/*}
        _warp_v6=${_warp_v6%%/*}
        if printf '%s' "$_warp_v4" | grep -Eq '^[0-9]{1,3}(\.[0-9]{1,3}){3}$' &&
            printf '%s' "$_warp_v6" | grep -Eq '^[0-9a-fA-F:]+$'; then
            _warp_account=$(jq -nc --argjson slot "$_warp_slot" --arg id "$_warp_id" \
                --arg private_key "$_warp_private" --arg public_key "$_warp_public" \
                --arg v4 "${_warp_v4}/32" --arg v6 "${_warp_v6}/128" \
                --arg endpoint "$(warp_initial_endpoint "$_warp_slot")" \
                '{slot:$slot,id:$id,private_key:$private_key,public_key:$public_key,v4:$v4,v6:$v6,endpoint:$endpoint,failures:0,heal_count:0,next_retry:0}') || return 1
            printf '%s\n' "$_warp_account"
            return 0
        fi
        _warp_wait=$((_warp_attempt * 4))
        warp_log "槽位 ${_warp_slot} 注册未成功，等待 ${_warp_wait} 秒后重试 (${_warp_attempt}/3)" >&2
        sleep "$_warp_wait"
        _warp_attempt=$((_warp_attempt + 1))
    done
    warp_log "槽位 ${_warp_slot} 注册失败，Cloudflare 未返回有效的双栈地址" >&2
    return 1
}

warp_ensure_accounts() {
    warp_prepare_store || { err "❌ WARP 账号文件损坏或无法读取"; return 1; }
    _warp_slot=1
    while [ "$_warp_slot" -le 3 ]; do
        if [ -z "$(warp_account_json "$_warp_slot" 2>/dev/null)" ]; then
            [ "$_warp_slot" -le 1 ] || sleep 3
            info "正在注册第 $_warp_slot/3 路 Cloudflare WARP 账号..."
            _warp_account=$(warp_register_account "$_warp_slot") || return 1
            warp_save_account "$_warp_slot" "$_warp_account" || return 1
        fi
        _warp_slot=$((_warp_slot + 1))
    done
}

warp_add_policy_rule() {
    _warp_add_family="$1"
    _warp_add_iface="$2"
    _warp_add_table="$3"
    _warp_add_rules=$(ip "-$_warp_add_family" rule show 2>/dev/null) || return 1
    _warp_add_expected_count=$(printf '%s\n' "$_warp_add_rules" | grep -F -c "oif ${_warp_add_iface} lookup ${_warp_add_table}" || true)

    if [ "$_warp_add_expected_count" = "1" ]; then
        return 0
    fi

    if [ "$_warp_add_expected_count" -gt 1 ]; then
        warp_log "发现 sbox 接口 ${_warp_add_iface} 指向表 ${_warp_add_table} 的 IPv${_warp_add_family} 规则重复，正在重建"
        while ip "-$_warp_add_family" rule del oif "$_warp_add_iface" table "$_warp_add_table" 2>/dev/null; do :; done
    else
        warp_log "发现 sbox 接口 ${_warp_add_iface} 缺少指向表 ${_warp_add_table} 的 IPv${_warp_add_family} 策略规则，正在补回"
    fi

    _warp_add_rules=$(ip "-$_warp_add_family" rule show 2>/dev/null) || return 1
    _warp_add_pref=10000
    while [ "$_warp_add_pref" -lt 11000 ]; do
        if ! printf '%s\n' "$_warp_add_rules" | grep -q "^${_warp_add_pref}:"; then
            if ! ip "-$_warp_add_family" rule add pref "$_warp_add_pref" oif "$_warp_add_iface" table "$_warp_add_table"; then
                err "❌ 无法为 ${_warp_add_iface} 添加 IPv${_warp_add_family} 策略规则"
                return 1
            fi
            _warp_topology_changed=1
            _warp_add_expected_count=$(ip "-$_warp_add_family" rule show 2>/dev/null | grep -F -c "oif ${_warp_add_iface} lookup ${_warp_add_table}" || true)
            if [ "$_warp_add_expected_count" = "1" ]; then
                warp_log "已补回 sbox 接口 ${_warp_add_iface} 指向表 ${_warp_add_table} 的 IPv${_warp_add_family} 策略规则"
                return 0
            fi
            err "❌ ${_warp_add_iface} 的 IPv${_warp_add_family} 策略规则核验失败"
            return 1
        fi
        _warp_add_pref=$((_warp_add_pref + 1))
    done
    err "❌ 无法为 ${_warp_add_iface} 找到可用的 IPv${_warp_add_family} 策略路由优先级"
    return 1
}

warp_prune_stale_iface_addrs() {
    _wp_iface="$1"
    _wp_fam="$2"
    _wp_keep=$(printf '%s' "${3:-}" | tr 'A-F' 'a-f' | tr -d ' \t\r\n')
    [ -n "$_wp_iface" ] && [ -n "$_wp_keep" ] || { printf '0\n'; return 0; }
    ip link show dev "$_wp_iface" >/dev/null 2>&1 || { printf '0\n'; return 0; }
    case "$_wp_keep" in
        */*) ;;
        *)
            if [ "$_wp_fam" = "6" ]; then
                _wp_keep="${_wp_keep}/128"
            else
                _wp_keep="${_wp_keep}/32"
            fi
            ;;
    esac
    if [ "$_wp_fam" = "6" ]; then
        _wp_addrs=$(ip -6 addr show dev "$_wp_iface" scope global 2>/dev/null | awk '/inet6 / { print tolower($2) }' || true)
    else
        _wp_addrs=$(ip -4 addr show dev "$_wp_iface" scope global 2>/dev/null | awk '/inet / { print tolower($2) }' || true)
    fi
    [ -n "$_wp_addrs" ] || { printf '0\n'; return 0; }
    # 安全保护：仅当目标活跃地址确实已在网卡上时，才清理其余历史旧地址
    printf '%s\n' "$_wp_addrs" | grep -Fxq "$_wp_keep" || { printf '0\n'; return 0; }
    _wp_removed=0
    for _wp_a in $_wp_addrs; do
        [ "$_wp_a" = "$_wp_keep" ] && continue
        if ip "-$_wp_fam" address del "$_wp_a" dev "$_wp_iface" >/dev/null 2>&1; then
            _wp_removed=$((_wp_removed + 1))
        fi
    done
    printf '%s\n' "$_wp_removed"
}

warp_prune_all_stale_addrs() {
    _wqa_quiet="${1:-0}"
    command -v ip >/dev/null 2>&1 || return 0
    command -v warp_load_mode_env >/dev/null 2>&1 && warp_load_mode_env
    [ "${WARP_MODE:-}" = "masque" ] && return 0
    [ -s "$WARP_FILE" ] || return 0
    _wqa_total=0
    _wqa_detail=""
    _wqa_slot=1
    while [ "$_wqa_slot" -le 3 ]; do
        _wqa_if=$(warp_interface_name "$_wqa_slot")
        if ip link show dev "$_wqa_if" >/dev/null 2>&1; then
            _wqa_acc=$(warp_account_json "$_wqa_slot" 2>/dev/null || true)
            if [ -n "$_wqa_acc" ]; then
                _wqa_v4=$(printf '%s\n' "$_wqa_acc" | jq -r '.v4 // empty' 2>/dev/null || true)
                _wqa_v6=$(printf '%s\n' "$_wqa_acc" | jq -r '.v6 // empty' 2>/dev/null || true)
                _wqa_r4=$(warp_prune_stale_iface_addrs "$_wqa_if" 4 "$_wqa_v4")
                _wqa_r6=$(warp_prune_stale_iface_addrs "$_wqa_if" 6 "$_wqa_v6")
                _wqa_sum=$((_wqa_r4 + _wqa_r6))
                if [ "$_wqa_sum" -gt 0 ]; then
                    _wqa_total=$((_wqa_total + _wqa_sum))
                    _wqa_detail="${_wqa_detail:+$_wqa_detail, }${_wqa_if}:-${_wqa_sum}"
                fi
            fi
        fi
        _wqa_slot=$((_wqa_slot + 1))
    done
    if [ "$_wqa_total" -gt 0 ]; then
        warp_log "已自动清理历史僵尸地址共 ${_wqa_total} 个 (${_wqa_detail})"
        [ "$_wqa_quiet" = "1" ] || info "🧹 已自动清理 WARP 网卡上 ${_wqa_total} 个历史旧 IP 地址 (${_wqa_detail})"
    fi
    return 0
}

warp_apply_interface() {
    _warp_slot="$1"
    _warp_endpoint="$2"
    _warp_account="${3:-$(warp_account_json "$_warp_slot")}"
    [ -n "$_warp_account" ] || return 1
    _warp_iface=$(warp_interface_name "$_warp_slot")
    _warp_table=$(warp_route_table "$_warp_slot")
    _warp_private=$(printf '%s\n' "$_warp_account" | jq -r '.private_key')
    _warp_v4=$(printf '%s\n' "$_warp_account" | jq -r '.v4')
    _warp_v6=$(printf '%s\n' "$_warp_account" | jq -r '.v6')

    _warp_v4_routes=$(ip -4 route show table "$_warp_table" 2>/dev/null || true)
    if [ -n "$_warp_v4_routes" ] && ! printf '%s\n' "$_warp_v4_routes" | grep -q "^default dev ${_warp_iface}"; then
        err "❌ 路由表 $_warp_table 已被占用，拒绝覆盖现有路由"
        return 1
    fi
    _warp_v6_routes=$(ip -6 route show table "$_warp_table" 2>/dev/null || true)
    if [ -n "$_warp_v6_routes" ] && ! printf '%s\n' "$_warp_v6_routes" | grep -q "^default dev ${_warp_iface}"; then
        err "❌ IPv6 路由表 $_warp_table 已被占用，拒绝覆盖现有路由"
        return 1
    fi

    if ip link show dev "$_warp_iface" >/dev/null 2>&1; then
        if ! ip -d link show dev "$_warp_iface" 2>/dev/null | grep -q wireguard; then
            err "❌ 网卡名冲突，$_warp_iface 已存在且不是 WireGuard 接口"
            return 1
        fi
    else
        ip link add dev "$_warp_iface" type wireguard || {
            err "❌ 无法创建内核态 WireGuard 接口 $_warp_iface。请确认宿主机内核和 LXC NET_ADMIN 权限"
            return 1
        }
    fi

    _warp_key_file=$(mktemp "${WARP_DIR}/private.XXXXXX") || return 1
    chmod 600 "$_warp_key_file" 2>/dev/null || true
    if ! printf '%s' "$_warp_private" > "$_warp_key_file"; then
        rm -f "$_warp_key_file"
        return 1
    fi
    if ! wg set "$_warp_iface" \
        private-key "$_warp_key_file" \
        fwmark 0xca6c \
        peer "$WARP_PEER_KEY" \
        endpoint "$_warp_endpoint" \
        allowed-ips '0.0.0.0/0,::/0' \
        persistent-keepalive 25; then
        rm -f "$_warp_key_file"
        err "❌ 配置 $_warp_iface 失败"
        return 1
    fi
    rm -f "$_warp_key_file"

    ip -4 address replace "$_warp_v4" dev "$_warp_iface" || return 1
    warp_prune_stale_iface_addrs "$_warp_iface" 4 "$_warp_v4" >/dev/null 2>&1 || true
    ip link set mtu 1280 up dev "$_warp_iface" || return 1
    ip -4 route replace default dev "$_warp_iface" table "$_warp_table" || return 1
    warp_add_policy_rule 4 "$_warp_iface" "$_warp_table" || return 1

    if ip -6 address replace "$_warp_v6" dev "$_warp_iface" 2>/dev/null; then
        warp_prune_stale_iface_addrs "$_warp_iface" 6 "$_warp_v6" >/dev/null 2>&1 || true
        ip -6 route replace default dev "$_warp_iface" table "$_warp_table" || return 1
        warp_add_policy_rule 6 "$_warp_iface" "$_warp_table" || return 1
    else
        warn "⚠️ $_warp_iface 的 IPv6 未能启用，将继续使用 IPv4 WARP 出口"
    fi
}

warp_probe_interface() {
    _warp_iface="$1"
    for _warp_probe_flag in "" "-4" "-6"; do
        if [ -n "$_warp_probe_flag" ]; then
            _warp_trace=$(curl -fsS "$_warp_probe_flag" --interface "$_warp_iface" --connect-timeout 4 --max-time 9 "$WARP_CHECK_URL" 2>/dev/null || true)
        else
            _warp_trace=$(curl -fsS --interface "$_warp_iface" --connect-timeout 4 --max-time 9 "$WARP_CHECK_URL" 2>/dev/null || true)
        fi
        if printf '%s\n' "$_warp_trace" | grep -Eq '^warp=(on|plus)$'; then
            return 0
        fi
    done
    return 1
}

warp_read_exit_ip() {
    _warp_ip_iface="$1"
    _warp_ip_family="$2"
    _warp_ip_trace=$(curl -fsS "-$_warp_ip_family" --interface "$_warp_ip_iface" \
        --connect-timeout 2 --max-time 4 "$WARP_CHECK_URL" 2>/dev/null) || return 1
    _warp_ip_mode=$(printf '%s\n' "$_warp_ip_trace" | awk -F= '$1 == "warp" { print $2; exit }')
    case "$_warp_ip_mode" in
        on|plus) ;;
        *) return 1 ;;
    esac
    _warp_ip_value=$(printf '%s\n' "$_warp_ip_trace" | awk -F= '$1 == "ip" { print $2; exit }' | tr -d '\r\n')
    [ -n "$_warp_ip_value" ] || return 1
    printf '%s\n' "$_warp_ip_value"
}

warp_collect_channel_exit_ips() (
    [ -s "$WARP_FILE" ] || exit 0
    _warp_ip_tmpdir=$(mktemp -d "${TMPDIR:-/tmp}/sbox-warp-ip.XXXXXX") || exit 1
    trap 'rm -f "$_warp_ip_tmpdir"/*.v4 "$_warp_ip_tmpdir"/*.v6; rmdir "$_warp_ip_tmpdir" 2>/dev/null || true' EXIT

    _warp_ip_slot=1
    while [ "$_warp_ip_slot" -le 3 ]; do
        _warp_ip_iface=$(warp_interface_name "$_warp_ip_slot")
        _warp_ip_account=$(warp_account_json "$_warp_ip_slot" 2>/dev/null || true)
        if [ -z "$_warp_ip_account" ]; then
            printf '未注册\n' > "$_warp_ip_tmpdir/$_warp_ip_slot.v4"
            printf '未注册\n' > "$_warp_ip_tmpdir/$_warp_ip_slot.v6"
        elif ! ip link show dev "$_warp_ip_iface" >/dev/null 2>&1; then
            printf '接口未启动\n' > "$_warp_ip_tmpdir/$_warp_ip_slot.v4"
            printf '接口未启动\n' > "$_warp_ip_tmpdir/$_warp_ip_slot.v6"
        else
            (warp_read_exit_ip "$_warp_ip_iface" 4 || printf '不可达\n') > "$_warp_ip_tmpdir/$_warp_ip_slot.v4" &
            (warp_read_exit_ip "$_warp_ip_iface" 6 || printf '不可达\n') > "$_warp_ip_tmpdir/$_warp_ip_slot.v6" &
        fi
        _warp_ip_slot=$((_warp_ip_slot + 1))
    done
    wait

    _warp_ip_slot=1
    while [ "$_warp_ip_slot" -le 3 ]; do
        _warp_ip_v4=$(cat "$_warp_ip_tmpdir/$_warp_ip_slot.v4" 2>/dev/null || printf '不可达')
        _warp_ip_v6=$(cat "$_warp_ip_tmpdir/$_warp_ip_slot.v6" 2>/dev/null || printf '不可达')
        printf '%s|%s|%s\n' "$_warp_ip_slot" "$_warp_ip_v4" "$_warp_ip_v6"
        _warp_ip_slot=$((_warp_ip_slot + 1))
    done
)

warp_invalidate_exit_ip_cache() {
    WARP_EXIT_IP_CACHE_AT=0
    WARP_EXIT_IP_CACHE=""
    MASQUE_EXIT_CACHE_AT=0
    MASQUE_EXIT_CACHE_MAIN=""
    MASQUE_EXIT_CACHE_BACKUP=""
    rm -f /tmp/.sbox_masque_exit_cache
}

warp_sbox_ipv6_exit() {
    [ -f "$CONF_FILE" ] || return 1
    _warp_v6_final=$(jq -r '.route.final // ""' "$CONF_FILE" 2>/dev/null || true)
    case "$_warp_v6_final" in
        sbox-warp-auto|sbox-warp-1|sbox-warp-2|sbox-warp-3) ;;
        *) return 1 ;;
    esac
    if command -v warp_load_mode_env >/dev/null 2>&1; then
        warp_load_mode_env
        if [ "$WARP_MODE" = "masque" ] && command -v masque_sbox_ipv6_exit >/dev/null 2>&1; then
            masque_sbox_ipv6_exit
            return $?
        fi
    fi

    _warp_v6_now=$(date +%s)
    case "$WARP_EXIT_IP_CACHE_AT" in
        ''|*[!0-9]*) WARP_EXIT_IP_CACHE_AT=0 ;;
    esac
    if [ -z "$WARP_EXIT_IP_CACHE" ] || [ "$WARP_EXIT_IP_CACHE_AT" -eq 0 ] || [ $((_warp_v6_now - WARP_EXIT_IP_CACHE_AT)) -ge 120 ]; then
        WARP_EXIT_IP_CACHE=$(warp_collect_channel_exit_ips 2>/dev/null || true)
        WARP_EXIT_IP_CACHE_AT="$_warp_v6_now"
    fi
    [ -n "$WARP_EXIT_IP_CACHE" ] || return 1

    _warp_v6_pref=""
    case "$_warp_v6_final" in
        sbox-warp-1) _warp_v6_pref=1 ;;
        sbox-warp-2) _warp_v6_pref=2 ;;
        sbox-warp-3) _warp_v6_pref=3 ;;
        sbox-warp-auto) _warp_v6_pref=$(warp_query_active_lane 2>/dev/null || true) ;;
    esac
    if [ -n "$_warp_v6_pref" ]; then
        _warp_v6_val=$(printf '%s\n' "$WARP_EXIT_IP_CACHE" | awk -F'|' -v slot="$_warp_v6_pref" '$1 == slot { print $3; exit }')
        if is_public_ipv6 "$_warp_v6_val"; then
            printf '%s\n' "$_warp_v6_val"
            return 0
        fi
    fi
    for _warp_v6_slot in 1 2 3; do
        _warp_v6_val=$(printf '%s\n' "$WARP_EXIT_IP_CACHE" | awk -F'|' -v slot="$_warp_v6_slot" '$1 == slot { print $3; exit }')
        if is_public_ipv6 "$_warp_v6_val"; then
            printf '%s\n' "$_warp_v6_val"
            return 0
        fi
    done
    return 1
}

warp_pick_local_port() {
    _warp_port=9090
    while [ "$_warp_port" -le 9099 ]; do
        if command -v ss >/dev/null 2>&1; then
            if ! ss -lnt 2>/dev/null | grep -Eq "[:.]${_warp_port}[[:space:]]"; then
                printf '%s\n' "$_warp_port"
                return 0
            fi
        elif command -v netstat >/dev/null 2>&1; then
            if ! netstat -lnt 2>/dev/null | grep -Eq "[:.]${_warp_port}[[:space:]]"; then
                printf '%s\n' "$_warp_port"
                return 0
            fi
        else
            printf '%s\n' "$_warp_port"
            return 0
        fi
        _warp_port=$((_warp_port + 1))
    done
    printf '9090\n'
}

warp_gen_secret() {
    dd if=/dev/urandom bs=64 count=1 2>/dev/null | LC_ALL=C tr -dc 'A-Za-z0-9' | head -c 24
}

warp_query_active_lane() {
    [ -f "$CONF_FILE" ] || return 1
    _warp_ctrl=$(jq -r '.experimental.clash_api.external_controller // empty' "$CONF_FILE" 2>/dev/null || true)
    [ -n "$_warp_ctrl" ] || return 1
    case "$_warp_ctrl" in
        :*) _warp_ctrl="127.0.0.1${_warp_ctrl}" ;;
        0.0.0.0:*) _warp_ctrl="127.0.0.1:${_warp_ctrl#0.0.0.0:}" ;;
        \[::\]:*) _warp_ctrl="127.0.0.1:${_warp_ctrl#\[::\]:}" ;;
    esac
    _warp_secret=$(jq -r '.experimental.clash_api.secret // empty' "$CONF_FILE" 2>/dev/null || true)
    if [ -n "$_warp_secret" ]; then
        _warp_resp=$(curl -fsS --connect-timeout 1 --max-time 2 \
            -H "Authorization: Bearer ${_warp_secret}" \
            "http://${_warp_ctrl}/proxies/sbox-warp-auto" 2>/dev/null || true)
    else
        _warp_resp=$(curl -fsS --connect-timeout 1 --max-time 2 \
            "http://${_warp_ctrl}/proxies/sbox-warp-auto" 2>/dev/null || true)
    fi
    [ -n "$_warp_resp" ] || return 1
    _warp_now_tag=$(printf '%s' "$_warp_resp" | jq -r '.now // empty' 2>/dev/null || true)
    case "$_warp_now_tag" in
        sbox-warp-1) printf '1\n' ;;
        sbox-warp-2) printf '2\n' ;;
        sbox-warp-3) printf '3\n' ;;
        *) return 1 ;;
    esac
}

warp_clash_api_get() {
    [ -f "$CONF_FILE" ] || return 1
    _wc_path="$1"
    _wc_timeout="${2:-1}"
    _wc_ctrl=$(jq -r '.experimental.clash_api.external_controller // empty' "$CONF_FILE" 2>/dev/null || true)
    [ -n "$_wc_ctrl" ] || return 1
    case "$_wc_ctrl" in
        :*) _wc_ctrl="127.0.0.1${_wc_ctrl}" ;;
        0.0.0.0:*) _wc_ctrl="127.0.0.1:${_wc_ctrl#0.0.0.0:}" ;;
        \[::\]:*) _wc_ctrl="127.0.0.1:${_wc_ctrl#\[::\]:}" ;;
    esac
    _wc_secret=$(jq -r '.experimental.clash_api.secret // empty' "$CONF_FILE" 2>/dev/null || true)
    if [ -n "$_wc_secret" ]; then
        curl -fsS --connect-timeout 1 --max-time "$_wc_timeout" \
            -H "Authorization: Bearer ${_wc_secret}" \
            "http://${_wc_ctrl}${_wc_path}" 2>/dev/null
    else
        curl -fsS --connect-timeout 1 --max-time "$_wc_timeout" \
            "http://${_wc_ctrl}${_wc_path}" 2>/dev/null
    fi
}

# 幂等切换 Clash API selector 代理组（先读 .now，不一致才发 PUT）
warp_clash_api_select() {
    _ws_group="${1:-sbox-warp-auto}"
    _ws_target="$2"
    [ -n "$_ws_target" ] && [ -f "$CONF_FILE" ] || return 1
    _ws_ctrl=$(jq -r '.experimental.clash_api.external_controller // empty' "$CONF_FILE" 2>/dev/null || true)
    [ -n "$_ws_ctrl" ] || return 1
    case "$_ws_ctrl" in
        :*) _ws_ctrl="127.0.0.1${_ws_ctrl}" ;;
        0.0.0.0:*) _ws_ctrl="127.0.0.1:${_ws_ctrl#0.0.0.0:}" ;;
        \[::\]:*) _ws_ctrl="127.0.0.1:${_ws_ctrl#\[::\]:}" ;;
    esac
    _ws_secret=$(jq -r '.experimental.clash_api.secret // empty' "$CONF_FILE" 2>/dev/null || true)
    _ws_cur=$(warp_clash_api_get "/proxies/${_ws_group}" 2 | jq -r '.now // empty' 2>/dev/null || true)
    [ "$_ws_cur" = "$_ws_target" ] && return 0
    if [ -n "$_ws_secret" ]; then
        curl -fsS -X PUT --connect-timeout 1 --max-time 2 \
            -H "Authorization: Bearer ${_ws_secret}" \
            -H "Content-Type: application/json" \
            -d "{\"name\":\"${_ws_target}\"}" \
            "http://${_ws_ctrl}/proxies/${_ws_group}" >/dev/null 2>&1
    else
        curl -fsS -X PUT --connect-timeout 1 --max-time 2 \
            -H "Content-Type: application/json" \
            -d "{\"name\":\"${_ws_target}\"}" \
            "http://${_ws_ctrl}/proxies/${_ws_group}" >/dev/null 2>&1
    fi
}

warp_query_outbound_delay() {
    _wd_resp=$(warp_clash_api_get "/proxies/${1}" 1) || return 1
    [ -n "$_wd_resp" ] || return 1
    _wd_ms=$(printf '%s' "$_wd_resp" | jq -r '[.history[]?.delay // empty] | map(select(type == "number" and . > 0)) | last // empty' 2>/dev/null || true)
    if [ -z "$_wd_ms" ] || [ "$_wd_ms" = "0" ]; then
        # selector 模式下无 urltest 自动测速历史，按需触发一次轻量单次测速（同时填充 history 缓存）
        _wd_probe=$(warp_clash_api_get "/proxies/${1}/delay?timeout=2000&url=https://www.cloudflare.com/cdn-cgi/trace" 3 || true)
        if [ -n "$_wd_probe" ]; then
            _wd_ms=$(printf '%s' "$_wd_probe" | jq -r '.delay // empty' 2>/dev/null || true)
        fi
    fi
    case "$_wd_ms" in
        ''|*[!0-9]*) return 0 ;;
        0) return 0 ;;
        *) printf '%s\n' "$_wd_ms" ;;
    esac
}

warp_show_channel_summary() {
    if command -v warp_load_mode_env >/dev/null 2>&1; then
        warp_load_mode_env
        if [ "$WARP_MODE" = "masque" ] && command -v masque_show_channel_summary >/dev/null 2>&1; then
            masque_show_channel_summary
            return 0
        fi
    fi
    _warp_now=$(date +%s)
    case "$WARP_EXIT_IP_CACHE_AT" in
        ''|*[!0-9]*) WARP_EXIT_IP_CACHE_AT=0 ;;
    esac
    if [ "$WARP_EXIT_IP_CACHE_AT" -eq 0 ] || [ $((_warp_now - WARP_EXIT_IP_CACHE_AT)) -ge 120 ]; then
        WARP_EXIT_IP_CACHE=$(warp_collect_channel_exit_ips 2>/dev/null || true)
        WARP_EXIT_IP_CACHE_AT="$_warp_now"
    fi

    _warp_default=$(jq -r '.route.final // "direct"' "$CONF_FILE" 2>/dev/null || printf '未知')
    if [ "$_warp_default" = "sbox-warp-auto" ]; then
        printf '  默认出站  %s（三路自动优选，每 3 分钟探测）\n' "$_warp_default"
        _warp_active_slot=$(warp_query_active_lane 2>/dev/null || true)
        if [ -n "$_warp_active_slot" ]; then
            _warp_active_row=$(printf '%s\n' "$WARP_EXIT_IP_CACHE" | awk -F'|' -v slot="$_warp_active_slot" '$1 == slot { print; exit }')
            _warp_active_vals=${_warp_active_row#*|}
            _warp_active_v4=${_warp_active_vals%%|*}
            printf '  当前胜出  %b[%s]%b %-8s IPv4 %s\n' \
                "$C_G" "$_warp_active_slot" "$C_N" "$(warp_interface_name "$_warp_active_slot")" \
                "${_warp_active_v4:-未知}"
        else
            printf '  当前胜出  未开启本机控制口（可在 WARP 高级设置中开启）\n'
        fi
    elif [ "$_warp_default" = "sbox-warp-1" ] || [ "$_warp_default" = "sbox-warp-2" ] || [ "$_warp_default" = "sbox-warp-3" ]; then
        _warp_active_slot="${_warp_default#sbox-warp-}"
        _warp_active_row=$(printf '%s\n' "$WARP_EXIT_IP_CACHE" | awk -F'|' -v slot="$_warp_active_slot" '$1 == slot { print; exit }')
        _warp_active_vals=${_warp_active_row#*|}
        _warp_active_v4=${_warp_active_vals%%|*}
        printf '  默认出站  %s（已手动锁定通道 %s）\n' "$_warp_default" "$_warp_active_slot"
        printf '  当前胜出  %b[%s]%b %-8s IPv4 %s %b(已锁定)%b\n' \
            "$C_Y" "$_warp_active_slot" "$C_N" "$(warp_interface_name "$_warp_active_slot")" \
            "${_warp_active_v4:-未知}" "$C_Y" "$C_N"
    elif warp_is_paused; then
        printf '  默认出站  %s（WARP 已临时暂停，选恢复可一键切回）\n' "$_warp_default"
    elif [ -f "$WARP_FALLBACK_STATE" ] && [ "$(warp_fallback_mode)" = "direct" ]; then
        printf '  默认出站  %s（WARP 全断直连兜底中）\n' "$_warp_default"
    else
        printf '  默认出站  %s\n' "$_warp_default"
    fi

    if [ ! -s "$WARP_FILE" ]; then
        printf '  WARP 通道  尚未配置\n'
        return 0
    fi

    _warp_ip_slot=1
    while [ "$_warp_ip_slot" -le 3 ]; do
        _warp_ip_row=$(printf '%s\n' "$WARP_EXIT_IP_CACHE" | awk -F'|' -v slot="$_warp_ip_slot" '$1 == slot { print; exit }')
        _warp_ip_values=${_warp_ip_row#*|}
        _warp_ip_v4=${_warp_ip_values%%|*}
        _warp_ip_v6=${_warp_ip_values#*|}
        [ -n "$_warp_ip_row" ] || { _warp_ip_v4="未获取"; _warp_ip_v6="未获取"; }
        printf '  %b[%s]%b %-8s IPv4 %-18s IPv6 %s\n' \
            "$C_B" "$_warp_ip_slot" "$C_N" "$(warp_interface_name "$_warp_ip_slot")" \
            "$_warp_ip_v4" "$_warp_ip_v6"
        _warp_ip_slot=$((_warp_ip_slot + 1))
    done
}

warp_ensure_address() {
    _warp_address_family="$1"
    _warp_address_iface="$2"
    _warp_address_value="$3"
    _warp_address_label="inet"
    [ "$_warp_address_family" = "6" ] && _warp_address_label="inet6"

    case "$_warp_address_value" in
        ""|null)
            warp_log "发现槽位接口 ${_warp_address_iface} 的 IPv${_warp_address_family} 地址为空或 null，跳过地址补写"
            _warp_topology_incomplete=1
            return 0
            ;;
    esac

    _warp_address_rows=$(ip "-o" "-$_warp_address_family" address show dev "$_warp_address_iface" 2>/dev/null || true)

    if printf '%s\n' "$_warp_address_rows" | grep -F "${_warp_address_label} ${_warp_address_value}" >/dev/null; then
        return 0
    fi

    warp_log "发现槽位接口 ${_warp_address_iface} 缺少 IPv${_warp_address_family} 地址，正在补回"
    if ! ip "-$_warp_address_family" address replace "$_warp_address_value" dev "$_warp_address_iface"; then
        err "❌ 无法补回槽位接口 ${_warp_address_iface} 的 IPv${_warp_address_family} 地址"
        return 1
    fi
    _warp_topology_changed=1
    _warp_address_rows=$(ip "-o" "-$_warp_address_family" address show dev "$_warp_address_iface" 2>/dev/null || true)
    if printf '%s\n' "$_warp_address_rows" | grep -F "${_warp_address_label} ${_warp_address_value}" >/dev/null; then
        warp_log "已补回槽位接口 ${_warp_address_iface} 的 IPv${_warp_address_family} 地址"
        return 0
    fi
    err "❌ 槽位接口 ${_warp_address_iface} 的 IPv${_warp_address_family} 地址补回后核验失败"
    return 1
}

warp_ensure_default_route() {
    _warp_route_family="$1"
    _warp_route_iface="$2"
    _warp_route_table="$3"
    _warp_route_rows=$(ip "-$_warp_route_family" route show table "$_warp_route_table" 2>/dev/null || true)
    _warp_route_count=$(printf '%s\n' "$_warp_route_rows" | grep -c '^default' || true)
    _warp_route_expected_count=$(printf '%s\n' "$_warp_route_rows" | grep -E -c "^default([[:space:]]|$).*dev ${_warp_route_iface}([[:space:]]|$)" || true)

    if [ "$_warp_route_count" = "1" ] && [ "$_warp_route_expected_count" = "1" ]; then
        return 0
    fi

    warp_log "发现槽位接口 ${_warp_route_iface} 的 IPv${_warp_route_family} 路由表 ${_warp_route_table} 默认路由缺失、重复或指向错误，正在修复"
    while ip "-$_warp_route_family" route del default table "$_warp_route_table" 2>/dev/null; do :; done
    ip "-$_warp_route_family" route replace default dev "$_warp_route_iface" table "$_warp_route_table" || return 1
    _warp_topology_changed=1
    _warp_route_rows=$(ip "-$_warp_route_family" route show table "$_warp_route_table" 2>/dev/null || true)
    _warp_route_count=$(printf '%s\n' "$_warp_route_rows" | grep -c '^default' || true)
    _warp_route_expected_count=$(printf '%s\n' "$_warp_route_rows" | grep -E -c "^default([[:space:]]|$).*dev ${_warp_route_iface}([[:space:]]|$)" || true)
    if [ "$_warp_route_count" = "1" ] && [ "$_warp_route_expected_count" = "1" ]; then
        warp_log "已补回槽位接口 ${_warp_route_iface} 的 IPv${_warp_route_family} 路由表 ${_warp_route_table} 默认路由"
        return 0
    fi
    err "❌ 槽位接口 ${_warp_route_iface} 的 IPv${_warp_route_family} 默认路由修复后核验失败"
    return 1
}

warp_ensure_interface_topology() {
    _warp_topology_slot="$1"
    _warp_topology_endpoint="$2"
    _warp_topology_account=$(warp_account_json "$_warp_topology_slot") || return 1
    _warp_topology_iface=$(warp_interface_name "$_warp_topology_slot")
    _warp_topology_table=$(warp_route_table "$_warp_topology_slot")
    _warp_topology_v4=$(printf '%s\n' "$_warp_topology_account" | jq -r '.v4')
    _warp_topology_v6=$(printf '%s\n' "$_warp_topology_account" | jq -r '.v6')
    _warp_topology_changed=0
    _warp_topology_incomplete=0

    if ! ip link show dev "$_warp_topology_iface" >/dev/null 2>&1; then
        warp_log "发现槽位接口 ${_warp_topology_iface} 不存在，正在重新创建"
        _warp_topology_changed=1
        if warp_apply_interface "$_warp_topology_slot" "$_warp_topology_endpoint" "$_warp_topology_account"; then
            warp_log "已重建槽位接口 ${_warp_topology_iface}"
        fi
    elif ! ip -d link show dev "$_warp_topology_iface" 2>/dev/null | grep -q wireguard; then
        err "❌ 槽位接口 ${_warp_topology_iface} 存在但不是 WireGuard 接口"
        return 1
    fi

    _warp_topology_link=$(ip -o link show dev "$_warp_topology_iface" 2>/dev/null) || return 1
    _warp_topology_flags=${_warp_topology_link#*<}
    _warp_topology_flags=${_warp_topology_flags%%>*}
    case ",${_warp_topology_flags}," in
        *,UP,*) ;;
        *)
            warp_log "发现槽位接口 ${_warp_topology_iface} 未启动，正在拉起"
            if ip link set mtu 1280 up dev "$_warp_topology_iface"; then
                _warp_topology_changed=1
                warp_log "已拉起槽位接口 ${_warp_topology_iface}"
            else
                err "❌ 无法拉起槽位接口 ${_warp_topology_iface}"
                _warp_topology_incomplete=1
            fi
            ;;
    esac

    warp_ensure_address 4 "$_warp_topology_iface" "$_warp_topology_v4" || _warp_topology_incomplete=1
    warp_ensure_address 6 "$_warp_topology_iface" "$_warp_topology_v6" || _warp_topology_incomplete=1
    warp_ensure_default_route 4 "$_warp_topology_iface" "$_warp_topology_table" || _warp_topology_incomplete=1
    warp_ensure_default_route 6 "$_warp_topology_iface" "$_warp_topology_table" || _warp_topology_incomplete=1
    warp_add_policy_rule 4 "$_warp_topology_iface" "$_warp_topology_table" || _warp_topology_incomplete=1
    warp_add_policy_rule 6 "$_warp_topology_iface" "$_warp_topology_table" || _warp_topology_incomplete=1
    [ "$_warp_topology_incomplete" = "0" ]
}

warp_build_install_config() {
    _warp_tmp="$1"
    if [ ! -f "$WARP_ROUTE_BACKUP" ]; then
        _warp_previous=$(jq -r '.route.final // "direct"' "$CONF_FILE") || return 1
        printf '%s\n' "$_warp_previous" > "$WARP_ROUTE_BACKUP" || return 1
        chmod 600 "$WARP_ROUTE_BACKUP" 2>/dev/null || true
    fi
    _warp_ctrl=$(jq -r '.experimental.clash_api.external_controller // empty' "$CONF_FILE" 2>/dev/null || true)
    _warp_secret=$(jq -r '.experimental.clash_api.secret // empty' "$CONF_FILE" 2>/dev/null || true)
    if [ -z "$_warp_ctrl" ]; then
        _warp_ctrl="127.0.0.1:$(warp_pick_local_port)"
        [ -n "$_warp_secret" ] || _warp_secret=$(warp_gen_secret)
    fi
    _warp_mid="${_warp_tmp}.mid.$$"
    jq --slurpfile accounts "$WARP_FILE" --arg ctrl "$_warp_ctrl" --arg secret "$_warp_secret" '
        .outbounds = ((.outbounds // []) | map(select(
            (.tag // "") != "sbox-warp-auto" and
            (.tag // "") != "sbox-warp-1" and
            (.tag // "") != "sbox-warp-2" and
            (.tag // "") != "sbox-warp-3"
        ))) + [
            $accounts[0][] | {
                type: "direct",
                tag: ("sbox-warp-" + (.slot | tostring)),
                bind_interface: ("sboxwg" + (.slot | tostring))
            }
        ] + [{
            type: "urltest",
            tag: "sbox-warp-auto",
            outbounds: ["sbox-warp-1", "sbox-warp-2", "sbox-warp-3"],
            url: "https://www.cloudflare.com/cdn-cgi/trace",
            interval: "3m",
            tolerance: 50,
            idle_timeout: "30m"
        }]
        | .route = (.route // {})
        | .route.final = "sbox-warp-auto"
        | .experimental = (.experimental // {})
        | .experimental.clash_api = ((.experimental.clash_api // {}) + (
            if (.experimental.clash_api.external_controller // "") == "" then
                { external_controller: $ctrl } + (if $secret != "" then { secret: $secret } else {} end)
            else {} end
        ))
    ' "$CONF_FILE" > "$_warp_mid" || { rm -f "$_warp_mid"; return 1; }
    if json_reconcile_warp_rules "$_warp_mid" "$_warp_tmp" ""; then
        rm -f "$_warp_mid"
        return 0
    fi
    rm -f "$_warp_mid"
    return 1
}

warp_enable_clash_api() {
    [ -f "$CONF_FILE" ] || { err "❌ 未找到 sing-box 配置文件"; return 1; }
    _warp_ctrl=$(jq -r '.experimental.clash_api.external_controller // empty' "$CONF_FILE" 2>/dev/null || true)
    if [ -n "$_warp_ctrl" ]; then
        info "✅ 已开启本机 Clash API: $_warp_ctrl"
        return 0
    fi
    _warp_ctrl="127.0.0.1:$(warp_pick_local_port)"
    _warp_secret=$(warp_gen_secret)
    _warp_tmp="${CONF_DIR}/config.clash_api.$$"
    if ! jq --arg ctrl "$_warp_ctrl" --arg secret "$_warp_secret" '
        .experimental = (.experimental // {})
        | .experimental.clash_api = ((.experimental.clash_api // {}) + { external_controller: $ctrl } + (if $secret != "" then { secret: $secret } else {} end))
    ' "$CONF_FILE" > "$_warp_tmp"; then
        rm -f "$_warp_tmp"
        err "❌ 生成 Clash API 配置失败"
        return 1
    fi
    if ! warp_commit_config "$_warp_tmp"; then
        err "❌ 应用 Clash API 配置失败，已回滚"
        return 1
    fi
    info "✅ 已开启仅本机 Clash API ($_warp_ctrl)，菜单将实时显示当前胜出通道"
}

warp_build_restore_config() {
    _warp_tmp="$1"
    _warp_previous=$(warp_fallback_target)
    _warp_mid="${_warp_tmp}.mid.$$"
    jq --arg previous "$_warp_previous" '
        .outbounds = ((.outbounds // []) | map(select(
            (.tag // "") != "sbox-warp-auto" and
            (.tag // "") != "sbox-warp-1" and
            (.tag // "") != "sbox-warp-2" and
            (.tag // "") != "sbox-warp-3"
        )))
        | if (.route.final == "sbox-warp-auto" or .route.final == "sbox-warp-1" or .route.final == "sbox-warp-2" or .route.final == "sbox-warp-3") then .route.final = $previous else . end
    ' "$CONF_FILE" > "$_warp_mid" || { rm -f "$_warp_mid"; return 1; }
    if json_reconcile_warp_rules "$_warp_mid" "$_warp_tmp" ""; then
        rm -f "$_warp_mid"
        return 0
    fi
    rm -f "$_warp_mid"
    return 1
}

warp_is_paused() {
    [ -f "$WARP_PAUSE_FLAG" ]
}

warp_is_managed_final() {
    case "${1:-}" in
        sbox-warp-auto|sbox-warp-1|sbox-warp-2|sbox-warp-3) return 0 ;;
        *) return 1 ;;
    esac
}

warp_get_pin_lane() {
    [ -f "$WARP_PIN_FILE" ] || return 1
    _wp_val=$(tr -d ' \t\r\n' < "$WARP_PIN_FILE" 2>/dev/null || true)
    case "$_wp_val" in
        sbox-warp-1|sbox-warp-2|sbox-warp-3)
            printf '%s\n' "$_wp_val"
            return 0
            ;;
        *)
            return 1
            ;;
    esac
}

warp_set_pin_lane() {
    _wp_target="${1:-}"
    case "$_wp_target" in
        ""|auto|clear)
            rm -f "$WARP_PIN_FILE"
            return 0
            ;;
        sbox-warp-1|sbox-warp-2|sbox-warp-3)
            mkdir -p "$WARP_DIR" || return 1
            chmod 700 "$WARP_DIR" 2>/dev/null || true
            printf '%s\n' "$_wp_target" > "$WARP_PIN_FILE" || return 1
            chmod 600 "$WARP_PIN_FILE" 2>/dev/null || true
            return 0
            ;;
        *)
            return 1
            ;;
    esac
}

warp_switch_active_lane() {
    command -v warp_load_mode_env >/dev/null 2>&1 && warp_load_mode_env
    _ws_target="${1:-}"
    if warp_is_paused; then
        warn "⚠️ WARP 当前已暂停，请先恢复后再切换出口通道"
        return 1
    fi

    if [ "$WARP_MODE" = "masque" ]; then
        if ! command -v masque_is_dual_arch >/dev/null 2>&1 || ! masque_is_dual_arch; then
            warn "⚠️ 当前为 MASQUE 单路模式，仅有一条出口通道"
            return 0
        fi
        case "$_ws_target" in
            auto|0)
                warp_set_pin_lane clear
                if command -v warp_clash_api_select >/dev/null 2>&1 && warp_clash_api_select "sbox-warp-auto" "sbox-warp-1"; then
                    info "✅ 已恢复主路优先（取消锁定，watchdog 自动接管容灾）"
                else
                    info "✅ 已取消锁定（watchdog 将在 30 秒内切回主路优先）"
                fi
                warp_invalidate_exit_ip_cache
                return 0
                ;;
            1|main|sbox-warp-1)
                _ws_tag="sbox-warp-1"; _ws_role="main"; _ws_lbl="主路" ;;
            2|backup|sbox-warp-2)
                _ws_tag="sbox-warp-2"; _ws_role="backup"; _ws_lbl="备路" ;;
            *)
                err "用法: sbox warp switch [1|2|auto]"
                return 2
                ;;
        esac
        _ws_t=$(masque_lane_target "$_ws_role")
        _ws_res=$(masque_probe_port "$_ws_t")
        _ws_v4=${_ws_res%%|*}
        _ws_wok=${_ws_res##*|}
        if [ "$_ws_wok" != "on" ]; then
            err "❌ ${_ws_lbl} 当前出口异常 (IPv4: ${_ws_v4:-不可达})，已取消切换"
            return 1
        fi
        if ! command -v warp_clash_api_select >/dev/null 2>&1 || ! warp_clash_api_select "sbox-warp-auto" "$_ws_tag"; then
            err "❌ 通过本机 Clash API 切换至 ${_ws_tag} 失败（请确认控制口已开启且 sing-box 正常运行）"
            return 1
        fi
        warp_set_pin_lane "$_ws_tag" || return 1
        warp_invalidate_exit_ip_cache
        warp_log "手动锁定 MASQUE 出口为 ${_ws_lbl} (${_ws_tag}, IPv4: ${_ws_v4:-未知})"
        info "✅ 已手动锁定出口为 ${_ws_lbl} (${_ws_tag}, IPv4: ${_ws_v4:-未知})；选 auto 可恢复主路优先"
        return 0
    fi

    # WireGuard 内核态模式
    if [ ! -f "$WARP_FILE" ] || ! jq -e '.outbounds[]? | select(.tag == "sbox-warp-auto")' "$CONF_FILE" >/dev/null 2>&1; then
        err "❌ 尚未安装三路内核态 WARP"
        return 1
    fi
    case "$_ws_target" in
        auto|0)
            warp_set_pin_lane clear
            if ! warp_switch_route_final "sbox-warp-auto"; then
                err "❌ 切回 sbox-warp-auto 失败"
                return 1
            fi
            warp_invalidate_exit_ip_cache
            warp_log "已取消手动锁定，恢复三路 WARP 自动优选 (sbox-warp-auto)"
            info "✅ 已恢复三路 WARP 自动优选 (sbox-warp-auto)"
            return 0
            ;;
        1|2|3)
            _ws_slot="$_ws_target"
            _ws_tag="sbox-warp-${_ws_slot}"
            ;;
        sbox-warp-1|sbox-warp-2|sbox-warp-3)
            _ws_tag="$_ws_target"
            _ws_slot="${_ws_target#sbox-warp-}"
            ;;
        *)
            err "用法: sbox warp switch [1|2|3|auto]"
            return 2
            ;;
    esac
    if ! jq -e --arg tag "$_ws_tag" '.outbounds[]? | select(.tag == $tag)' "$CONF_FILE" >/dev/null 2>&1; then
        err "❌ 配置中未找到出站 ${_ws_tag}"
        return 1
    fi
    _ws_iface=$(warp_interface_name "$_ws_slot")
    _ws_v4=$(warp_read_exit_ip "$_ws_iface" 4 2>/dev/null || true)
    if [ -z "$_ws_v4" ]; then
        err "❌ 通道 ${_ws_slot} (${_ws_iface}) 当前出口不可达，已取消切换"
        return 1
    fi
    if ! warp_switch_route_final "$_ws_tag"; then
        err "❌ 切换 route.final 至 ${_ws_tag} 失败"
        return 1
    fi
    warp_set_pin_lane "$_ws_tag" || return 1
    warp_invalidate_exit_ip_cache
    warp_log "手动锁定 WireGuard 出口为通道 ${_ws_slot} (${_ws_tag}, IPv4: ${_ws_v4})"
    info "✅ 已手动锁定出口为通道 ${_ws_slot} (${_ws_iface}, IPv4: ${_ws_v4})；选 auto 可恢复三路自动优选"
}

menu_warp_switch_lane() {
    command -v warp_load_mode_env >/dev/null 2>&1 && warp_load_mode_env
    if [ "$WARP_MODE" = "masque" ]; then
        if ! command -v masque_is_dual_arch >/dev/null 2>&1 || ! masque_is_dual_arch; then
            warn "⚠️ 当前为 MASQUE 单路模式，无需切换通道"
            pause
            return 0
        fi
        _mw_pin=$(warp_get_pin_lane 2>/dev/null || true)
        menu_title "切换 / 锁定 MASQUE 出口通道"
        printf '  当前策略  %s\n' "${_mw_pin:+已锁定 ${_mw_pin}}${_mw_pin:-自动（主路优先）}"
        menu_option 1 "锁定主路 (sbox-warp-1)"
        menu_option 2 "锁定备路 (sbox-warp-2，仅在备路故障时由 watchdog 切回)"
        menu_option 3 "恢复自动（主路优先，取消锁定）"
        menu_option 0 "取消"
        ask_menu "请选择 [0-3]: "
        case "$REPLY" in
            1) warp_switch_active_lane 1 || true; warp_invalidate_exit_ip_cache; pause ;;
            2) warp_switch_active_lane 2 || true; warp_invalidate_exit_ip_cache; pause ;;
            3) warp_switch_active_lane auto || true; warp_invalidate_exit_ip_cache; pause ;;
            *) return 0 ;;
        esac
        return 0
    fi

    _mw_pin=$(warp_get_pin_lane 2>/dev/null || true)
    menu_title "切换 / 锁定 WireGuard 出口通道"
    printf '  当前策略  %s\n' "${_mw_pin:+已锁定 ${_mw_pin}}${_mw_pin:-三路自动优选 (sbox-warp-auto)}"
    menu_option 1 "锁定通道 1 (sboxwg1 / sbox-warp-1)"
    menu_option 2 "锁定通道 2 (sboxwg2 / sbox-warp-2)"
    menu_option 3 "锁定通道 3 (sboxwg3 / sbox-warp-3)"
    menu_option 4 "恢复三路自动优选 (sbox-warp-auto)"
    menu_option 0 "取消"
    ask_menu "请选择 [0-4]: "
    case "$REPLY" in
        1) warp_switch_active_lane 1 || true; warp_invalidate_exit_ip_cache; pause ;;
        2) warp_switch_active_lane 2 || true; warp_invalidate_exit_ip_cache; pause ;;
        3) warp_switch_active_lane 3 || true; warp_invalidate_exit_ip_cache; pause ;;
        4) warp_switch_active_lane auto || true; warp_invalidate_exit_ip_cache; pause ;;
        *) return 0 ;;
    esac
}

warp_fallback_target() {
    _warp_target=""
    if [ -f "$WARP_ROUTE_BACKUP" ]; then
        _warp_target=$(tr -d ' \t\r\n' < "$WARP_ROUTE_BACKUP" 2>/dev/null || true)
    fi
    [ -n "$_warp_target" ] || _warp_target="direct"
    printf '%s\n' "$_warp_target"
}

warp_write_fallback_state() {
    _warp_state_mode="$1"
    _warp_st1="${2:-0}"
    _warp_st2="${3:-0}"
    _warp_st3="${4:-0}"
    mkdir -p "$WARP_DIR" || return 1
    chmod 700 "$WARP_DIR" 2>/dev/null || true
    _warp_tmp=$(mktemp "${WARP_DIR}/fallback.XXXXXX") || return 1
    chmod 600 "$_warp_tmp" 2>/dev/null || true
    if ! jq -nc --arg mode "$_warp_state_mode" \
        --argjson s1 "$_warp_st1" --argjson s2 "$_warp_st2" --argjson s3 "$_warp_st3" \
        '{mode:$mode,streak:{"1":$s1,"2":$s2,"3":$s3}}' > "$_warp_tmp"; then
        rm -f "$_warp_tmp"
        return 1
    fi
    chmod 600 "$_warp_tmp" 2>/dev/null || true
    mv -f "$_warp_tmp" "$WARP_FALLBACK_STATE"
}

warp_ensure_fallback_state() {
    if [ -f "$WARP_FALLBACK_STATE" ] &&
        jq -e '(.mode == "warp" or .mode == "direct") and (.streak | type == "object")' "$WARP_FALLBACK_STATE" >/dev/null 2>&1; then
        return 0
    fi
    _warp_cur_final=$(jq -r '.route.final // "direct"' "$CONF_FILE" 2>/dev/null || printf 'direct')
    if warp_is_managed_final "$_warp_cur_final"; then
        warp_write_fallback_state "warp" 0 0 0
    else
        warp_write_fallback_state "direct" 0 0 0
    fi
}

warp_fallback_mode() {
    jq -r '.mode // "warp"' "$WARP_FALLBACK_STATE" 2>/dev/null || printf 'warp'
}

warp_fallback_streak() {
    jq -r --arg slot "$1" '.streak[$slot] // 0' "$WARP_FALLBACK_STATE" 2>/dev/null || printf '0'
}

warp_build_route_final_config() {
    _warp_tmp="$1"
    _warp_final_tag="$2"
    _warp_mid="${_warp_tmp}.mid.$$"
    jq --arg final "$_warp_final_tag" '
        .route = (.route // {})
        | .route.final = $final
    ' "$CONF_FILE" > "$_warp_mid" || { rm -f "$_warp_mid"; return 1; }
    if json_reconcile_warp_rules "$_warp_mid" "$_warp_tmp"; then
        rm -f "$_warp_mid"
        return 0
    fi
    rm -f "$_warp_mid"
    return 1
}

warp_switch_route_final() {
    _warp_final_tag="$1"
    _warp_tmp="${CONF_DIR}/config.warp.switch.$$"
    if ! warp_build_route_final_config "$_warp_tmp" "$_warp_final_tag"; then
        rm -f "$_warp_tmp"
        return 1
    fi
    if [ -x "$CORE_BIN" ] && ! "$CORE_BIN" check -c "$_warp_tmp" >/dev/null 2>&1; then
        "$CORE_BIN" check -c "$_warp_tmp" 2>&1 || true
        rm -f "$_warp_tmp"
        return 1
    fi
    warp_commit_config "$_warp_tmp"
}

warp_commit_config() {
    _warp_tmp="$1"
    _warp_recovery="${WARP_DIR}/config.prechange.$$"
    cp -p "$CONF_FILE" "$_warp_recovery" || return 1
    if ! safe_apply_patch "$_warp_tmp"; then
        rm -f "$_warp_recovery"
        return 1
    fi
    if restart_and_check; then
        rm -f "$_warp_recovery"
        return 0
    fi
    warn "sing-box 未能使用新配置启动，正在还原原配置..."
    cp -p "$_warp_recovery" "$CONF_FILE"
    restart_and_check >/dev/null 2>&1 || true
    rm -f "$_warp_recovery"
    return 1
}

warp_install_service() {
    case "$INIT" in
        systemd)
            cat > /etc/systemd/system/sbox-warp-keepalive.service <<'EOF'
[Unit]
Description=sbox kernel WireGuard WARP keepalive
After=network-online.target
Wants=network-online.target
Before=sing-box.service

[Service]
Type=simple
User=root
ExecStart=/usr/local/bin/sbox warp daemon
Restart=always
RestartSec=5
NoNewPrivileges=true

[Install]
WantedBy=multi-user.target
EOF
            warp_systemd_add_dependency || return 1
            systemctl daemon-reload && systemctl enable sbox-warp-keepalive.service
            ;;
        openrc)
            cat > /etc/init.d/sbox-warp-keepalive <<'EOF'
#!/sbin/openrc-run
name="sbox-warp-keepalive"
description="sbox kernel WireGuard WARP keepalive"
command="/usr/local/bin/sbox"
command_args="warp daemon"
supervisor="supervise-daemon"
respawn_delay=5
respawn_max=0
pidfile="/run/sbox-warp-keepalive.pid"
output_log="/var/log/sbox-warp.log"
error_log="/var/log/sbox-warp.log"

depend() {
    need net
    before sing-box
}
EOF
            chmod +x /etc/init.d/sbox-warp-keepalive && rc-update add sbox-warp-keepalive default
            ;;
        *)
            err "❌ 未检测到 systemd 或 OpenRC，无法安装 WARP 开机保活服务"
            return 1
            ;;
    esac
}

warp_systemd_add_dependency() {
    mkdir -p /etc/systemd/system/sing-box.service.d || return 1
    cat > /etc/systemd/system/sing-box.service.d/10-sbox-warp.conf <<'EOF'
[Unit]
Wants=sbox-warp-keepalive.service
After=sbox-warp-keepalive.service
EOF
    systemctl daemon-reload
}

warp_restore_service_integration() {
    if [ "$INIT" = "systemd" ]; then
        warp_systemd_add_dependency || return 1
    fi
    warp_service_action start
}

warp_service_action() {
    case "$INIT" in
        systemd) systemctl "$1" sbox-warp-keepalive.service ;;
        openrc) rc-service sbox-warp-keepalive "$1" ;;
        *) return 1 ;;
    esac
}

warp_stop_service() {
    case "$INIT" in
        systemd)
            if systemctl is-active --quiet sbox-warp-keepalive.service; then
                systemctl stop sbox-warp-keepalive.service
            fi
            ;;
        openrc)
            if rc-service sbox-warp-keepalive status >/dev/null 2>&1; then
                rc-service sbox-warp-keepalive stop
            fi
            ;;
        *) return 1 ;;
    esac
}

warp_remove_service() {
    case "$INIT" in
        systemd)
            if systemctl is-active --quiet sbox-warp-keepalive.service; then
                systemctl stop sbox-warp-keepalive.service || return 1
            fi
            if [ -f /etc/systemd/system/sbox-warp-keepalive.service ]; then
                systemctl disable sbox-warp-keepalive.service >/dev/null 2>&1 || return 1
                rm -f /etc/systemd/system/sbox-warp-keepalive.service
            fi
            rm -f /etc/systemd/system/sing-box.service.d/10-sbox-warp.conf
            rmdir /etc/systemd/system/sing-box.service.d 2>/dev/null || true
            systemctl daemon-reload || return 1
            ;;
        openrc)
            if [ -f /etc/init.d/sbox-warp-keepalive ]; then
                if rc-service sbox-warp-keepalive status >/dev/null 2>&1; then
                    rc-service sbox-warp-keepalive stop || return 1
                fi
                rc-update del sbox-warp-keepalive default >/dev/null 2>&1 || true
                rm -f /etc/init.d/sbox-warp-keepalive
            fi
            ;;
        *) return 1 ;;
    esac
}

warp_free_interface() {
    _warp_slot="$1"
    _warp_iface=$(warp_interface_name "$_warp_slot")
    _warp_table=$(warp_route_table "$_warp_slot")
    _warp_has_link=0
    _warp_has_route=0
    _warp_has_rule=0
    ip -d link show dev "$_warp_iface" 2>/dev/null | grep -q wireguard && _warp_has_link=1
    { ip -4 route show table "$_warp_table" 2>/dev/null; ip -6 route show table "$_warp_table" 2>/dev/null; } |
        grep -q "^default dev ${_warp_iface}" && _warp_has_route=1
    { ip -4 rule show 2>/dev/null; ip -6 rule show 2>/dev/null; } |
        grep -F "oif ${_warp_iface} lookup ${_warp_table}" >/dev/null && _warp_has_rule=1
    if [ "$_warp_has_link" = 0 ] && [ "$_warp_has_route" = 0 ] && [ "$_warp_has_rule" = 0 ]; then
        return 0
    fi
    while ip -4 rule del oif "$_warp_iface" table "$_warp_table" 2>/dev/null; do :; done
    while ip -6 rule del oif "$_warp_iface" table "$_warp_table" 2>/dev/null; do :; done
    ip -4 route flush table "$_warp_table" 2>/dev/null || true
    ip -6 route flush table "$_warp_table" 2>/dev/null || true
    ip link del dev "$_warp_iface" 2>/dev/null || true
}

warp_cleanup_interfaces() {
    _warp_cleanup_slot=1
    while [ "$_warp_cleanup_slot" -le 3 ]; do
        warp_free_interface "$_warp_cleanup_slot"
        _warp_cleanup_slot=$((_warp_cleanup_slot + 1))
    done
}

warp_attach_all() {
    _warp_slot=1
    while [ "$_warp_slot" -le 3 ]; do
        _warp_endpoint=$(warp_account_value "$_warp_slot" '.endpoint // empty')
        if [ -z "$_warp_endpoint" ]; then
            _warp_endpoint=$(warp_initial_endpoint "$_warp_slot")
        elif ! warp_is_v6_endpoint "$_warp_endpoint" && warp_prefer_v6_endpoint; then
            _warp_endpoint=$(warp_initial_endpoint "$_warp_slot" 6)
            warp_update_account_state "$_warp_slot" "$_warp_endpoint" 0 0 0 2>/dev/null || true
        fi
        warp_apply_interface "$_warp_slot" "$_warp_endpoint" || return 1
        _warp_slot=$((_warp_slot + 1))
    done
}

warp_diagnose_slot() {
    _warp_diag_iface="$1"
    _warp_diag_wg=$(wg show "$_warp_diag_iface" 2>/dev/null | grep -E 'endpoint:|latest handshake:|transfer:' | tr '\n' ';' || true)
    [ -n "$_warp_diag_wg" ] && warn "   诊断 [${_warp_diag_iface}] WireGuard: $_warp_diag_wg"
    _warp_diag_err=$(curl -fsS -4 --interface "$_warp_diag_iface" --connect-timeout 4 --max-time 6 "$WARP_CHECK_URL" 2>&1 || true)
    _warp_diag_err=$(printf '%s\n' "$_warp_diag_err" | tail -n 2 | tr '\n' ' ')
    [ -n "$_warp_diag_err" ] && warn "   诊断 [${_warp_diag_iface}] curl(-4): $_warp_diag_err"
    _warp_diag_err6=$(curl -fsS -6 --interface "$_warp_diag_iface" --connect-timeout 4 --max-time 6 "$WARP_CHECK_URL" 2>&1 || true)
    _warp_diag_err6=$(printf '%s\n' "$_warp_diag_err6" | tail -n 2 | tr '\n' ' ')
    [ -n "$_warp_diag_err6" ] && warn "   诊断 [${_warp_diag_iface}] curl(-6): $_warp_diag_err6"
}

warp_try_install_endpoints() {
    _warp_tie_slot="$1"
    _warp_tie_skip_ep="$2"
    _warp_tie_iface=$(warp_interface_name "$_warp_tie_slot")
    _warp_tie_pool=$(warp_active_pool)
    if [ "$_warp_tie_pool" = "$WARP_POOL_V6" ]; then
        [ -n "${IPV4:-}" ] && _warp_tie_pool="${_warp_tie_pool} ${WARP_POOL_V4}"
    elif warp_host_has_v6; then
        _warp_tie_pool="${_warp_tie_pool} ${WARP_POOL_V6}"
    fi
    for _warp_tie_ep in $_warp_tie_pool; do
        [ "$_warp_tie_ep" = "$_warp_tie_skip_ep" ] && continue
        warn "⚠️ $_warp_tie_iface 当前端点验证未通过，尝试切换端点 $_warp_tie_ep"
        if warp_apply_interface "$_warp_tie_slot" "$_warp_tie_ep" && sleep 2 && warp_probe_interface "$_warp_tie_iface"; then
            warp_update_account_state "$_warp_tie_slot" "$_warp_tie_ep" 0 0 0 || return 1
            info "✅ $_warp_tie_iface 已切换端点 $_warp_tie_ep 并通过握手与 WARP 出口验证"
            return 0
        fi
    done
    return 1
}

warp_verify_install_slot() {
    _warp_vi_slot="$1"
    _warp_vi_iface=$(warp_interface_name "$_warp_vi_slot")
    _warp_vi_cur_ep=$(warp_account_value "$_warp_vi_slot" '.endpoint // empty' 2>/dev/null || true)
    [ -n "$_warp_vi_cur_ep" ] || _warp_vi_cur_ep=$(warp_initial_endpoint "$_warp_vi_slot")

    if warp_probe_interface "$_warp_vi_iface"; then
        info "✅ $_warp_vi_iface 内核握手和 WARP 出口验证通过"
        return 0
    fi

    sleep 2
    if warp_probe_interface "$_warp_vi_iface"; then
        info "✅ $_warp_vi_iface 内核握手和 WARP 出口验证通过"
        return 0
    fi

    if warp_try_install_endpoints "$_warp_vi_slot" "$_warp_vi_cur_ep"; then
        return 0
    fi

    warn "⚠️ $_warp_vi_iface 轮换全部端点均未通过，尝试为槽位 $_warp_vi_slot 重新注册 WARP 账号..."
    _warp_vi_new_acc=$(warp_register_account "$_warp_vi_slot" || true)
    if [ -n "$_warp_vi_new_acc" ]; then
        _warp_vi_new_ep=$(printf '%s\n' "$_warp_vi_new_acc" | jq -r '.endpoint // empty')
        if warp_save_account "$_warp_vi_slot" "$_warp_vi_new_acc"; then
            if warp_apply_interface "$_warp_vi_slot" "$_warp_vi_new_ep" && sleep 2 && warp_probe_interface "$_warp_vi_iface"; then
                info "✅ $_warp_vi_iface 已通过新账号和端点 $_warp_vi_new_ep 完成 WARP 出口验证"
                return 0
            fi
            if warp_try_install_endpoints "$_warp_vi_slot" "$_warp_vi_new_ep"; then
                return 0
            fi
        fi
    fi

    warp_diagnose_slot "$_warp_vi_iface"
    return 1
}

warp_install_body() {
    if command -v masque_remove_services >/dev/null 2>&1; then
        masque_remove_services >/dev/null 2>&1 || true
    fi
    if command -v warp_save_mode_env >/dev/null 2>&1; then
        WARP_MODE="wg"
        warp_save_mode_env || true
    fi
    ensure_warp_deps || return 1
    warp_prepare_store || { err "❌ WARP 账号数据不可用"; return 1; }
    warp_ensure_accounts || return 1
    _warp_tmp="${CONF_DIR}/config.warp.new.$$"
    if ! warp_build_install_config "$_warp_tmp"; then
        rm -f "$_warp_tmp"
        err "❌ 无法生成 sing-box WARP 配置"
        return 1
    fi
    if ! "$CORE_BIN" check -c "$_warp_tmp"; then
        rm -f "$_warp_tmp"
        err "❌ sing-box WARP 配置校验失败，原配置未更改"
        return 1
    fi
    if ! warp_attach_all; then
        rm -f "$_warp_tmp"
        warp_cleanup_interfaces
        err "❌ 创建 WARP 接口失败，已清理本次创建的接口与路由（账号缓存已保留）"
        return 1
    fi
    sleep 2
    _warp_install_slot=1
    _warp_ok_count=0
    _warp_failed_slots=""
    while [ "$_warp_install_slot" -le 3 ]; do
        _warp_install_iface=$(warp_interface_name "$_warp_install_slot")
        if warp_verify_install_slot "$_warp_install_slot"; then
            _warp_ok_count=$((_warp_ok_count + 1))
        else
            _warp_failed_slots="${_warp_failed_slots:+${_warp_failed_slots} }${_warp_install_iface}"
            _warp_fail_ep=$(warp_account_value "$_warp_install_slot" '.endpoint // empty' 2>/dev/null || true)
            [ -n "$_warp_fail_ep" ] || _warp_fail_ep=$(warp_initial_endpoint "$_warp_install_slot")
            warp_update_account_state "$_warp_install_slot" "$_warp_fail_ep" 2 0 0 2>/dev/null || true
            warn "⚠️ $_warp_install_iface 暂未通过验证，将先接入其余可用通道，交由后台保活静默修复"
        fi
        _warp_install_slot=$((_warp_install_slot + 1))
    done
    if [ "$_warp_ok_count" -eq 0 ]; then
        rm -f "$_warp_tmp"
        warp_cleanup_interfaces
        err "❌ 3 路 WARP 接口均未通过出口验证，已清理本次创建的接口与路由，sing-box 路由保持原样"
        warn "💡 若全部端点均 0 B received 握手失败，可能是宿主机屏蔽了 WireGuard UDP；"
        warn "   建议在 [2] WARP 出口 -> [6] 高级设置 -> [4] 切换为「WARP MASQUE (usque)」模式（全 UDP 被封可选 --http2 或双路热备）。"
        return 1
    fi
    if ! warp_install_service; then
        rm -f "$_warp_tmp"
        return 1
    fi
    if ! warp_commit_config "$_warp_tmp"; then
        warp_stop_service >/dev/null 2>&1 || true
        warp_remove_service >/dev/null 2>&1 || true
        return 1
    fi
    if ! warp_service_action start; then
        err "❌ WARP 保活服务启动失败，正在恢复 sing-box 原路由"
        warp_stop_service >/dev/null 2>&1 || true
        warp_remove_service >/dev/null 2>&1 || true
        if warp_build_restore_config "$_warp_tmp" && "$CORE_BIN" check -c "$_warp_tmp" >/dev/null 2>&1 && warp_commit_config "$_warp_tmp"; then
            rm -f "$WARP_ROUTE_BACKUP" "$WARP_FALLBACK_STATE" "$WARP_PIN_FILE"
            warp_cleanup_interfaces
        else
            warn "原 sing-box 出站未能恢复，WARP 接口保留以免中断现有连接"
        fi
        return 1
    fi
    rm -f "$WARP_PAUSE_FLAG" "$WARP_PIN_FILE"
    warp_write_fallback_state "warp" 0 0 0 || true
    command -v yt_guard_on_mode_switch >/dev/null 2>&1 && yt_guard_on_mode_switch "wg"
    if [ "$_warp_ok_count" -eq 3 ]; then
        info "✅ 三路内核态 WARP 已接入 sing-box，节点流量现由 URLTest 自动择优"
    else
        info "✅ 已接入 ${_warp_ok_count}/3 路内核态 WARP 并启动后台保活，节点流量现由 URLTest 自动择优"
        warn "⏳ 未就绪通道 (${_warp_failed_slots}) 将由 sbox-warp-keepalive 在后台静默轮换端点并自动补齐。"
    fi
    warn "旧 warp 接口及其系统策略路由保持原样，可在验证新出口后再单独退役。"
}

warp_install() (
    warp_lock || exit 1
    trap 'warp_unlock' EXIT
    trap 'warp_unlock; exit 1' HUP INT TERM
    warp_install_body
)

warp_repair_slot() {
    _warp_slot="$1"
    _warp_allow_register="${2:-1}"
    if [ -z "$(warp_account_json "$_warp_slot" 2>/dev/null)" ]; then
        warp_log "槽位 $_warp_slot 尚未注册账号，跳过修复"
        return 1
    fi
    _warp_iface=$(warp_interface_name "$_warp_slot")
    _warp_endpoint=$(warp_account_value "$_warp_slot" '.endpoint // empty')
    [ -n "$_warp_endpoint" ] || _warp_endpoint=$(warp_initial_endpoint "$_warp_slot")
    _warp_failures=$(warp_account_value "$_warp_slot" '.failures // 0')
    _warp_heals=$(warp_account_value "$_warp_slot" '.heal_count // 0')
    _warp_now=$(date +%s)

    _warp_topology_ok=1
    if ! warp_ensure_interface_topology "$_warp_slot" "$_warp_endpoint"; then
        _warp_topology_ok=0
        warp_log "槽位 $_warp_slot 的接口、地址或策略路由仍有缺项"
    fi

    if warp_probe_interface "$_warp_iface"; then
        if [ "$_warp_topology_changed" = "1" ] && [ "$_warp_topology_ok" = "1" ]; then
            _warp_heals=$((_warp_heals + 1))
            warp_update_account_state "$_warp_slot" "$_warp_endpoint" 0 "$_warp_heals" 0 || return 1
            warp_log "槽位 $_warp_slot 的接口拓扑已修复，WARP 出口正常"
        elif [ "$_warp_failures" != "0" ]; then
            warp_update_account_state "$_warp_slot" "$_warp_endpoint" 0 "$_warp_heals" 0 || return 1
        fi
        if [ "$_warp_topology_ok" != "1" ]; then
            warp_log "槽位 $_warp_slot 出口可通，但拓扑资料不完整，等待修复"
            return 1
        fi
        return 0
    fi

    if [ "$_warp_topology_ok" != "1" ]; then
        warp_log "槽位 $_warp_slot 拓扑资料不完整且出口探测失败，跳过端点轮换"
        return 1
    fi

    _warp_failures=$((_warp_failures + 1))
    if [ "$_warp_allow_register" != "1" ] || [ "$_warp_failures" -lt 3 ]; then
        _warp_next=$(warp_next_endpoint "$_warp_endpoint")
        warp_log "槽位 $_warp_slot 探测失败，轮换接入端点 $_warp_endpoint -> $_warp_next"
        if warp_apply_interface "$_warp_slot" "$_warp_next" && warp_probe_interface "$_warp_iface"; then
            _warp_heals=$((_warp_heals + 1))
            warp_update_account_state "$_warp_slot" "$_warp_next" 0 "$_warp_heals" 0
            warp_log "槽位 $_warp_slot 已通过新端点恢复"
            return 0
        fi
        warp_update_account_state "$_warp_slot" "$_warp_next" "$_warp_failures" "$_warp_heals" 0
        return 1
    fi

    _warp_retry=$(warp_account_value "$_warp_slot" '.next_retry // 0')
    if [ "$_warp_now" -lt "$_warp_retry" ]; then
        warp_log "槽位 $_warp_slot 仍不可用，按退避时间等待后再尝试换号"
        return 1
    fi

    warp_log "槽位 $_warp_slot 连续探测失败，尝试注册新 WARP 账号"
    _warp_old_account=$(warp_account_json "$_warp_slot") || return 1
    _warp_old_endpoint="$_warp_endpoint"
    _warp_next_retry=$((_warp_now + 900))
    warp_update_account_state "$_warp_slot" "$_warp_endpoint" "$_warp_failures" "$_warp_heals" "$_warp_next_retry" || return 1
    _warp_new_account=$(warp_register_account "$_warp_slot") || return 1
    _warp_new_endpoint=$(printf '%s\n' "$_warp_new_account" | jq -r '.endpoint')
    warp_save_account "$_warp_slot" "$_warp_new_account" || return 1
    if warp_apply_interface "$_warp_slot" "$_warp_new_endpoint" && warp_probe_interface "$_warp_iface"; then
        _warp_heals=$((_warp_heals + 1))
        warp_update_account_state "$_warp_slot" "$_warp_new_endpoint" 0 "$_warp_heals" 0
        warp_log "槽位 $_warp_slot 已通过新账号恢复"
        return 0
    fi
    warp_save_account "$_warp_slot" "$_warp_old_account"
    warp_update_account_state "$_warp_slot" "$_warp_old_endpoint" "$_warp_failures" "$_warp_heals" "$_warp_next_retry"
    warp_apply_interface "$_warp_slot" "$_warp_old_endpoint" || true
    warp_log "槽位 $_warp_slot 新账号验证失败，保留原账号并等待退避后重试"
    return 1
}

warp_repair_once() (
    if [ ! -f "$WARP_FILE" ]; then
        info "尚未配置 sing-box 内核态 WARP"
        exit 0
    fi
    warp_prepare_store || exit 1
    warp_lock || exit 1
    trap 'warp_unlock' EXIT
    trap 'warp_unlock; exit 1' HUP INT TERM

    warp_prune_all_stale_addrs 1 || true
    warp_ensure_fallback_state || exit 1
    _warp_mode=$(warp_fallback_mode)
    _warp_allow_reg=1
    [ "$_warp_mode" = "direct" ] && _warp_allow_reg=0

    _warp_s1_ok=0
    _warp_s2_ok=0
    _warp_s3_ok=0
    _warp_slot=1
    while [ "$_warp_slot" -le 3 ]; do
        if warp_repair_slot "$_warp_slot" "$_warp_allow_reg"; then
            case "$_warp_slot" in
                1) _warp_s1_ok=1 ;;
                2) _warp_s2_ok=1 ;;
                3) _warp_s3_ok=1 ;;
            esac
        else
            warp_log "槽位 $_warp_slot 尚未恢复，其余出口继续巡检"
        fi
        _warp_slot=$((_warp_slot + 1))
    done

    if [ "$WARP_FALLBACK_DIRECT" = "1" ] && ! warp_is_paused; then
        if [ "$_warp_mode" = "warp" ]; then
            if [ "$_warp_s1_ok" = "0" ] && [ "$_warp_s2_ok" = "0" ] && [ "$_warp_s3_ok" = "0" ]; then
                _warp_target=$(warp_fallback_target)
                if warp_switch_route_final "$_warp_target"; then
                    warp_write_fallback_state "direct" 0 0 0 || true
                    warp_log "三路 WARP 出口全部探测失败，已切换至直连兜底模式 (route.final=${_warp_target})"
                else
                    warp_log "三路 WARP 出口全部探测失败，切换至直连兜底模式失败"
                fi
            fi
        elif [ "$_warp_mode" = "direct" ]; then
            _warp_st1=$(warp_fallback_streak 1)
            _warp_st2=$(warp_fallback_streak 2)
            _warp_st3=$(warp_fallback_streak 3)
            if [ "$_warp_s1_ok" = "1" ]; then _warp_st1=$((_warp_st1 + 1)); else _warp_st1=0; fi
            if [ "$_warp_s2_ok" = "1" ]; then _warp_st2=$((_warp_st2 + 1)); else _warp_st2=0; fi
            if [ "$_warp_s3_ok" = "1" ]; then _warp_st3=$((_warp_st3 + 1)); else _warp_st3=0; fi

            if [ "$_warp_st1" -ge 2 ] || [ "$_warp_st2" -ge 2 ] || [ "$_warp_st3" -ge 2 ]; then
                if jq -e '.outbounds[]? | select(.tag == "sbox-warp-auto")' "$CONF_FILE" >/dev/null 2>&1 &&
                    warp_switch_route_final "sbox-warp-auto"; then
                    warp_write_fallback_state "warp" 0 0 0 || true
                    warp_log "WARP 出口已连续 2 轮探测正常，已恢复 WARP 模式 (route.final=sbox-warp-auto)"
                else
                    warp_write_fallback_state "direct" "$_warp_st1" "$_warp_st2" "$_warp_st3" || true
                    warp_log "WARP 出口已满足恢复条件，但切回 sbox-warp-auto 失败"
                fi
            else
                warp_write_fallback_state "direct" "$_warp_st1" "$_warp_st2" "$_warp_st3" || true
            fi
        fi
    fi
)

warp_daemon() {
    warp_prepare_store || return 1
    warp_attach_all || warp_log "启动时部分 WARP 接口未能恢复，将继续后台重试"
    warp_log "启动三路 WARP 保活巡检，周期 ${WARP_INTERVAL} 秒"
    while :; do
        sleep "$WARP_INTERVAL"
        warp_is_paused || warp_repair_once || true
    done
}

warp_status() {
    if [ ! -f "$WARP_FILE" ]; then
        info "尚未配置 sing-box 内核态 WARP"
        return 0
    fi
    menu_title "WARP 通道状态"
    warp_show_channel_summary
    printf '\n%-12s %-20s %-18s %-10s %-10s\n' "槽位" "接口" "最近握手" "健康探测" "自愈次数"
    _warp_slot=1
    while [ "$_warp_slot" -le 3 ]; do
        _warp_iface=$(warp_interface_name "$_warp_slot")
        _warp_heals=$(warp_account_value "$_warp_slot" '.heal_count // 0' 2>/dev/null || printf '0')
        if wg show "$_warp_iface" >/dev/null 2>&1; then
            _warp_handshake=$(wg show "$_warp_iface" latest-handshakes 2>/dev/null | awk '{print $2; exit}')
            case "$_warp_handshake" in
                ''|0) _warp_handshake="尚无握手" ;;
                *) _warp_age=$(($(date +%s) - _warp_handshake)); _warp_handshake="${_warp_age}s 前" ;;
            esac
            if warp_probe_interface "$_warp_iface"; then _warp_health="正常"; else _warp_health="失败"; fi
        else
            _warp_handshake="接口未运行"
            _warp_health="失败"
        fi
        printf '%-12s %-20s %-18s %-10s %-10s\n' "$_warp_slot" "$_warp_iface" "$_warp_handshake" "$_warp_health" "$_warp_heals"
        _warp_slot=$((_warp_slot + 1))
    done
    case "$INIT" in
        systemd) systemctl is-active sbox-warp-keepalive.service 2>/dev/null || true ;;
        openrc) rc-service sbox-warp-keepalive status 2>/dev/null || true ;;
    esac
}

warp_disable_body() {
    if [ ! -f "$WARP_ROUTE_BACKUP" ]; then
        err "❌ 未找到 sing-box WARP 路由备份，拒绝猜测原始出站配置"
        return 1
    fi
    if ! warp_stop_service; then
        err "❌ 无法停止 WARP 保活服务，未更改 sing-box 配置或网卡"
        return 1
    fi
    if [ "$INIT" = "systemd" ]; then
        rm -f /etc/systemd/system/sing-box.service.d/10-sbox-warp.conf
        systemctl daemon-reload || { warp_restore_service_integration >/dev/null 2>&1 || true; return 1; }
    fi
    _warp_tmp="${CONF_DIR}/config.warp.disable.$$"
    if ! warp_build_restore_config "$_warp_tmp" || ! "$CORE_BIN" check -c "$_warp_tmp"; then
        rm -f "$_warp_tmp"
        warp_restore_service_integration >/dev/null 2>&1 || true
        err "❌ 还原配置校验失败，WARP 接口保持运行"
        return 1
    fi
    if ! warp_commit_config "$_warp_tmp"; then
        warp_restore_service_integration >/dev/null 2>&1 || true
        return 1
    fi
    if ! warp_remove_service; then
        err "❌ 无法移除 WARP 保活服务，保留网卡以免运行状态不一致"
        return 1
    fi
    warp_cleanup_interfaces
    rm -f "$WARP_ROUTE_BACKUP" "$WARP_FALLBACK_STATE" "$WARP_PAUSE_FLAG" "$WARP_PIN_FILE" "$WARP_YT_STACK_FILE"
    command -v yt_guard_uninstall >/dev/null 2>&1 && yt_guard_uninstall
    info "✅ 已将 sing-box 路由恢复到启用 WARP 前的出站，并移除 sboxwg1/2/3"
    warn "旧 warp 接口和系统策略路由未更改。"
}

warp_remove_managed_resources() {
    if command -v masque_remove_services >/dev/null 2>&1; then
        masque_remove_services >/dev/null 2>&1 || true
    fi
    if [ ! -f "$WARP_FILE" ] && [ ! -f "$WARP_ROUTE_BACKUP" ] &&
        [ ! -f /etc/systemd/system/sbox-warp-keepalive.service ] &&
        [ ! -f /etc/init.d/sbox-warp-keepalive ]; then
        return 0
    fi
    warp_stop_service >/dev/null 2>&1 || true
    warp_remove_service >/dev/null 2>&1 || true
    _warp_slot=1
    while [ "$_warp_slot" -le 3 ]; do
        warp_free_interface "$_warp_slot"
        _warp_slot=$((_warp_slot + 1))
    done
}

warp_disable() (
    warp_lock || exit 1
    trap 'warp_unlock' EXIT
    trap 'warp_unlock; exit 1' HUP INT TERM
    warp_disable_body
)

warp_pause_body() {
    if [ ! -f "$WARP_FILE" ] || ! jq -e '.outbounds[]? | select(.tag == "sbox-warp-auto")' "$CONF_FILE" >/dev/null 2>&1; then
        err "❌ 尚未安装或启用三路 WARP"
        return 1
    fi
    _warp_cur_final=$(jq -r '.route.final // "direct"' "$CONF_FILE" 2>/dev/null || printf 'direct')
    if warp_is_paused && ! warp_is_managed_final "$_warp_cur_final"; then
        info "ℹ️ WARP 当前已处于临时暂停状态（当前出站: $_warp_cur_final）"
        return 0
    fi
    if [ ! -f "$WARP_ROUTE_BACKUP" ]; then
        mkdir -p "$WARP_DIR" || return 1
        chmod 700 "$WARP_DIR" 2>/dev/null || true
        if ! warp_is_managed_final "$_warp_cur_final" && [ -n "$_warp_cur_final" ]; then
            printf '%s\n' "$_warp_cur_final" > "$WARP_ROUTE_BACKUP" || return 1
        else
            printf 'direct\n' > "$WARP_ROUTE_BACKUP" || return 1
        fi
        chmod 600 "$WARP_ROUTE_BACKUP" 2>/dev/null || true
    fi
    _warp_target=$(warp_fallback_target)
    if [ "$_warp_cur_final" != "$_warp_target" ]; then
        if ! warp_switch_route_final "$_warp_target"; then
            err "❌ 切换出站至 $_warp_target 失败，未暂停 WARP"
            return 1
        fi
    fi
    mkdir -p "$WARP_DIR" || return 1
    chmod 700 "$WARP_DIR" 2>/dev/null || true
    date '+%Y-%m-%d %H:%M:%S' > "$WARP_PAUSE_FLAG" || return 1
    chmod 600 "$WARP_PAUSE_FLAG" 2>/dev/null || true
    warp_log "已临时暂停 WARP，默认出站切换为 ${_warp_target}"
    info "✅ 已临时暂停 WARP（当前出站: ${_warp_target}），sboxwg1/2/3 接口与配置已保留，可随时一键恢复"
}

warp_pause() (
    warp_lock || exit 1
    trap 'warp_unlock' EXIT
    trap 'warp_unlock; exit 1' HUP INT TERM
    warp_pause_body
)

warp_resume_body() {
    if [ ! -f "$WARP_FILE" ] || ! jq -e '.outbounds[]? | select(.tag == "sbox-warp-auto")' "$CONF_FILE" >/dev/null 2>&1; then
        err "❌ 未检测到 sbox-warp-auto 出站，请先安装 / 启用三路 WARP"
        return 1
    fi
    _warp_restore_target="sbox-warp-auto"
    _warp_pin=$(warp_get_pin_lane 2>/dev/null || true)
    if [ -n "$_warp_pin" ] && jq -e --arg tag "$_warp_pin" '.outbounds[]? | select(.tag == $tag)' "$CONF_FILE" >/dev/null 2>&1; then
        _warp_restore_target="$_warp_pin"
    fi
    _warp_cur_final=$(jq -r '.route.final // "direct"' "$CONF_FILE" 2>/dev/null || printf 'direct')
    if ! warp_is_paused && [ "$_warp_cur_final" = "$_warp_restore_target" ]; then
        info "ℹ️ WARP 当前已处于启用状态"
        return 0
    fi
    if [ "$_warp_cur_final" != "$_warp_restore_target" ]; then
        if ! warp_switch_route_final "$_warp_restore_target"; then
            err "❌ 切回 ${_warp_restore_target} 失败，WARP 保持暂停状态"
            return 1
        fi
    fi
    rm -f "$WARP_PAUSE_FLAG"
    warp_write_fallback_state "warp" 0 0 0 || true
    warp_log "已恢复 WARP 出站 (route.final=${_warp_restore_target})"
    info "✅ 已恢复三路 WARP 出站 (${_warp_restore_target})"
}

warp_resume() (
    warp_lock || exit 1
    trap 'warp_unlock' EXIT
    trap 'warp_unlock; exit 1' HUP INT TERM
    warp_resume_body
)

warp_toggle_pause() {
    if warp_is_paused; then
        warp_resume
    else
        warp_pause
    fi
}

warp_refresh_slot_ip() {
    _warp_slot="$1"
    _warp_max_tries="$2"
    _warp_check_mode="${3:-v4}"
    _warp_yt_aaaa="${4:-}"
    _warp_iface=$(warp_interface_name "$_warp_slot")
    _warp_old_account=$(warp_account_json "$_warp_slot" 2>/dev/null || true)
    if [ -z "$_warp_old_account" ]; then
        warn "⚠️ 通道 $_warp_slot 尚未注册账号，跳过"
        return 1
    fi
    _warp_old_endpoint=$(printf '%s\n' "$_warp_old_account" | jq -r '.endpoint // empty')
    [ -n "$_warp_old_endpoint" ] || _warp_old_endpoint=$(warp_initial_endpoint "$_warp_slot")
    if [ "$_warp_check_mode" = "yt" ]; then
        _warp_init_ip=$(warp_read_exit_ip "$_warp_iface" 6 2>/dev/null || true)
        info "通道 $_warp_slot 当前 IPv6: ${_warp_init_ip:-未知}，最多尝试刷新 ${_warp_max_tries} 次"
    else
        _warp_init_ip=$(warp_read_exit_ip "$_warp_iface" 4 2>/dev/null || true)
        case "$_warp_check_mode" in
            endpoint) info "通道 $_warp_slot 当前 IPv4: ${_warp_init_ip:-未知}（仅轮换端点，不重注册账号）" ;;
            v4-reg)   info "通道 $_warp_slot 当前 IPv4: ${_warp_init_ip:-未知}（直接换号重注册，最多 ${_warp_max_tries} 次）" ;;
            *)        info "通道 $_warp_slot 当前 IPv4: ${_warp_init_ip:-未知}（先切端点尝试，未变再换号重注册，最多 ${_warp_max_tries} 次）" ;;
        esac
    fi

    # 阶段 1：免重注册先尝试轮换 Anycast 端点（v4 / endpoint 模式）
    if [ "$_warp_check_mode" = "v4" ] || [ "$_warp_check_mode" = "endpoint" ]; then
        _warp_ep_pool=$(warp_active_pool)
        _warp_ep_cur="$_warp_old_endpoint"
        for _warp_ep_try in $_warp_ep_pool; do
            [ "$_warp_ep_try" = "$_warp_ep_cur" ] && continue
            info "通道 $_warp_slot 尝试切换端点（不换号）: $_warp_ep_try"
            if warp_apply_interface "$_warp_slot" "$_warp_ep_try"; then
                sleep 1
                _warp_ep_ip=$(warp_read_exit_ip "$_warp_iface" 4 2>/dev/null || true)
                if [ -n "$_warp_ep_ip" ] && { [ -z "$_warp_init_ip" ] || [ "$_warp_ep_ip" != "$_warp_init_ip" ]; }; then
                    warp_update_account_state "$_warp_slot" "$_warp_ep_try" 0 0 0 >/dev/null 2>&1 || true
                    warp_log "通道 $_warp_slot 切换端点换 IP 成功 (${_warp_init_ip:-未知} -> $_warp_ep_ip, 端点=$_warp_ep_try)"
                    info "✅ 通道 $_warp_slot 免重注册换 IP 成功: ${_warp_init_ip:-未知} -> $_warp_ep_ip（端点: $_warp_ep_try）"
                    return 0
                elif [ -n "$_warp_ep_ip" ]; then
                    info "   端点 $_warp_ep_try 探测 IPv4 仍为: $_warp_ep_ip"
                fi
            fi
        done
        # 端点均未换出新 IPv4，先恢复原端点
        warp_apply_interface "$_warp_slot" "$_warp_old_endpoint" >/dev/null 2>&1 || true
        if [ "$_warp_check_mode" = "endpoint" ]; then
            warn "⚠️ 通道 $_warp_slot 已试遍端点池，IPv4 仍为 ${_warp_init_ip:-未知}（Cloudflare 同 PoP 常见，可改选换号重试或切换其他通道）"
            return 1
        fi
        info "ℹ️ 通道 $_warp_slot 仅换端点未改变 IPv4，进入换号重注册流程..."
    fi

    # 阶段 2：换号重注册（每次顺带轮换下一个端点增加换出不同出口的概率）
    _warp_try=1
    _warp_next_ep="$_warp_old_endpoint"
    while [ "$_warp_try" -le "$_warp_max_tries" ]; do
        [ "$_warp_try" -le 1 ] || sleep 2
        info "通道 $_warp_slot 正在进行第 ${_warp_try}/${_warp_max_tries} 次换号刷新..."
        _warp_new_account=$(warp_register_account "$_warp_slot" || true)
        if [ -z "$_warp_new_account" ]; then
            warn "⚠️ 通道 $_warp_slot 第 ${_warp_try} 次注册未成功"
            _warp_try=$((_warp_try + 1))
            continue
        fi
        _warp_next_ep=$(warp_next_endpoint "$_warp_next_ep")
        _warp_new_endpoint="${_warp_next_ep:-$(printf '%s\n' "$_warp_new_account" | jq -r '.endpoint // empty')}"
        [ -n "$_warp_new_endpoint" ] || _warp_new_endpoint="$_warp_old_endpoint"
        _warp_new_account=$(printf '%s\n' "$_warp_new_account" | jq -c --arg ep "$_warp_new_endpoint" '.endpoint = $ep')
        if ! warp_save_account "$_warp_slot" "$_warp_new_account" || ! warp_apply_interface "$_warp_slot" "$_warp_new_endpoint"; then
            warp_save_account "$_warp_slot" "$_warp_old_account" >/dev/null 2>&1 || true
            warp_apply_interface "$_warp_slot" "$_warp_old_endpoint" >/dev/null 2>&1 || true
            warn "⚠️ 通道 $_warp_slot 第 ${_warp_try} 次应用新账号失败，已保持原账号"
            _warp_try=$((_warp_try + 1))
            continue
        fi
        sleep 1
        if [ "$_warp_check_mode" = "yt" ]; then
            _warp_new_ip=$(warp_read_exit_ip "$_warp_iface" 6 2>/dev/null || true)
            if [ -z "$_warp_new_ip" ]; then
                sleep 2
                _warp_new_ip=$(warp_read_exit_ip "$_warp_iface" 6 2>/dev/null || true)
            fi
        else
            _warp_new_ip=$(warp_read_exit_ip "$_warp_iface" 4 2>/dev/null || true)
        fi
        if [ -z "$_warp_new_ip" ]; then
            warp_save_account "$_warp_slot" "$_warp_old_account" >/dev/null 2>&1 || true
            warp_apply_interface "$_warp_slot" "$_warp_old_endpoint" >/dev/null 2>&1 || true
            warn "⚠️ 通道 $_warp_slot 第 ${_warp_try} 次新账号出口探测失败，已回退原账号"
            _warp_try=$((_warp_try + 1))
            continue
        fi
        _warp_old_account="$_warp_new_account"
        _warp_old_endpoint="$_warp_new_endpoint"

        if [ "$_warp_check_mode" = "yt" ]; then
            _warp_yt_code=$(yt_guard_probe_wg_slot "$_warp_slot" "$_warp_yt_aaaa")
            if [ "$_warp_yt_code" != "403" ] && ! yt_guard_is_transient_code "$_warp_yt_code"; then
                warp_log "YouTube 403 自愈成功: Kernel-通道${_warp_slot} (${_warp_init_ip:-未知} -> $_warp_new_ip, 状态=${_warp_yt_code})"
                info "✅ 通道 $_warp_slot 刷新成功: ${_warp_init_ip:-未知} -> $_warp_new_ip (YouTube=${_warp_yt_code})"
                return 0
            fi
            warn "⚠️ 通道 $_warp_slot 第 ${_warp_try}/${_warp_max_tries} 次换号后 YouTube 仍返回 ${_warp_yt_code} (IPv6: $_warp_new_ip)"
        else
            if [ -z "$_warp_init_ip" ] || [ "$_warp_new_ip" != "$_warp_init_ip" ]; then
                warp_log "通道 $_warp_slot 刷新 IP 成功 (${_warp_init_ip:-未知} -> $_warp_new_ip，第 ${_warp_try}/${_warp_max_tries} 次)"
                info "✅ 通道 $_warp_slot 刷新 IP 成功: ${_warp_init_ip:-未知} -> $_warp_new_ip（第 ${_warp_try} 次）"
                return 0
            fi
            warn "⚠️ 通道 $_warp_slot 第 ${_warp_try}/${_warp_max_tries} 次分配到相同 IPv4: $_warp_new_ip"
        fi
        _warp_try=$((_warp_try + 1))
    done

    if [ "$_warp_check_mode" = "yt" ]; then
        warn "⚠️ 通道 $_warp_slot 已尝试 ${_warp_max_tries} 次，未脱离 YouTube 403（Cloudflare 同 PoP 可能持续分配受限 IPv6 段，建议改用 sbox warp yt-stack v4）"
    else
        warn "⚠️ 通道 $_warp_slot 已尝试 ${_warp_max_tries} 次，未完成刷新（Cloudflare 同 PoP 可能持续分配相同 IPv4）"
    fi
    return 1
}

warp_refresh_ips() {
    if [ ! -f "$WARP_FILE" ]; then
        info "尚未配置 sing-box 内核态 WARP"
        return 0
    fi
    _warp_raw_slots="${1:-}"
    _warp_max_tries="${2:-}"
    _warp_mode="${3:-}"
    _warp_interactive=0
    if [ -z "$_warp_raw_slots" ]; then
        _warp_interactive=1
        ask "请输入要刷新的通道号（点分割，如 1.3，回车默认 1）: "
        _warp_raw_slots="${REPLY:-1}"
    fi
    if [ "$_warp_interactive" = "1" ] && [ -z "$_warp_mode" ]; then
        menu_title "选择换 IPv4 方式"
        menu_option 1 "先切端点尝试，未变再换号重注册（推荐默认）"
        menu_option 2 "仅轮换 Anycast 端点（不重注册账号）"
        menu_option 3 "直接换号重注册（跳过端点尝试）"
        menu_option 0 "取消"
        ask "请选择 [0-3] (回车默认 1): "
        case "$(printf '%s' "${REPLY:-1}" | tr -d ' \t\r')" in
            1) _warp_mode="v4" ;;
            2) _warp_mode="endpoint" ;;
            3) _warp_mode="v4-reg" ;;
            *) return 0 ;;
        esac
    fi
    [ -n "$_warp_mode" ] || _warp_mode="v4"
    case "$_warp_mode" in
        v4|endpoint|v4-reg) ;;
        *) err "❌ 无效刷新模式: $_warp_mode（仅支持 v4 / endpoint / v4-reg）"; return 1 ;;
    esac
    if [ "$_warp_mode" = "endpoint" ]; then
        _warp_max_tries=1
    elif [ -z "$_warp_max_tries" ]; then
        ask "请输入重注册最大尝试次数 [默认 3]: "
        _warp_max_tries="${REPLY:-3}"
    fi
    case "$_warp_max_tries" in
        ''|*[!0-9]*|0)
            err "❌ 尝试次数必须为正整数"
            return 1
            ;;
    esac
    if [ "$_warp_max_tries" -gt 10 ]; then
        warn "⚠️ 尝试次数上限为 10，已自动调整为 10"
        _warp_max_tries=10
    fi

    _warp_slots=""
    for _warp_token in $(printf '%s' "$_warp_raw_slots" | tr '.,' '  '); do
        case "$_warp_token" in
            1|2|3)
                case " $_warp_slots " in
                    *" $_warp_token "*) ;;
                    *) _warp_slots="${_warp_slots:+$_warp_slots }$_warp_token" ;;
                esac
                ;;
            "") ;;
            *)
                err "❌ 无效通道号: $_warp_token（仅支持 1、2、3）"
                return 1
                ;;
        esac
    done
    if [ -z "$_warp_slots" ]; then
        err "❌ 未输入有效通道号"
        return 1
    fi

    (
        warp_prepare_store || exit 1
        warp_lock || exit 1
        trap 'warp_unlock' EXIT
        trap 'warp_unlock; exit 1' HUP INT TERM
        for _warp_slot in $_warp_slots; do
            warp_refresh_slot_ip "$_warp_slot" "$_warp_max_tries" "$_warp_mode" || true
        done
    )
    warp_invalidate_exit_ip_cache
}

run_warp_install_flow() {
    line
    warn "此操作会注册 3 个 WARP 账号、创建独立内核 WireGuard 接口，并让 sing-box 节点出站启用 WARP 自动容灾。"
    warn "现有 warp 接口、系统默认路由和 SSH 回程路由会保持原样。"
    confirm "继续配置三路内核态 WARP？" || return 0
    warp_install
}

menu_masque_refresh_flow() {
    command -v warp_load_mode_env >/dev/null 2>&1 && warp_load_mode_env
    _mq_tgt="main"
    if masque_is_dual_arch; then
        ask "刷新目标 [1=仅主路(默认) / 2=仅备路 / all=滚动全刷]: "
        _mq_tgt=$(printf '%s' "${REPLY:-main}" | tr -d ' \t\r')
    fi
    case "$_mq_tgt" in
        1|main) _mq_tgt="main" ;;
        2|backup) _mq_tgt="backup" ;;
        all) _mq_tgt="all" ;;
        *) warn "无效目标: $_mq_tgt"; pause; return 1 ;;
    esac
    menu_title "选择 MASQUE 刷新 / 换 IP 方式"
    menu_option 1 "仅重启换 IP（不重注册，校验 IPv4 变化，最多重试 3 次）"
    menu_option 2 "单次重启刷新（不重注册，回显双栈变化）"
    menu_option 3 "重新注册换新账号（带备份回滚，校验 IPv4 变化）"
    menu_option 0 "取消"
    ask "请选择 [0-3] (回车默认 1): "
    case "$(printf '%s' "${REPLY:-1}" | tr -d ' \t\r')" in
        1)
            ask "最大重试次数 [默认 3，上限 10]: "
            _mq_n=$(printf '%s' "${REPLY:-3}" | tr -d ' \t\r')
            masque_refresh_ips "$_mq_tgt" "v4" "$_mq_n" || true
            warp_invalidate_exit_ip_cache
            pause
            ;;
        2)
            masque_refresh_ips "$_mq_tgt" "any" 1 || true
            warp_invalidate_exit_ip_cache
            pause
            ;;
        3)
            ask "重注册最大尝试次数 [默认 3，上限 10]: "
            _mq_n=$(printf '%s' "${REPLY:-3}" | tr -d ' \t\r')
            masque_reregister "$_mq_tgt" "$_mq_n" "v4" || true
            warp_invalidate_exit_ip_cache
            pause
            ;;
        *) return 0 ;;
    esac
}

menu_masque_reregister_flow() {
    command -v warp_load_mode_env >/dev/null 2>&1 && warp_load_mode_env
    _mq_tgt="main"
    if masque_is_dual_arch; then
        ask "重注册目标 [1=仅主路(默认) / 2=仅备路 / all=主备全部]: "
        _mq_tgt=$(printf '%s' "${REPLY:-main}" | tr -d ' \t\r')
    fi
    case "$_mq_tgt" in
        1|main) _mq_tgt="main" ;;
        2|backup) _mq_tgt="backup" ;;
        all) _mq_tgt="all" ;;
        *) warn "无效目标: $_mq_tgt"; return 1 ;;
    esac
    ask "校验目标 [v4=换新IPv4(默认) / v6=换新IPv6 / any=注册一次即停]: "
    _mq_m=$(printf '%s' "${REPLY:-v4}" | tr -d ' \t\r')
    _mq_n=1
    if [ "$_mq_m" != "any" ]; then
        ask "最大尝试次数 [默认 3，上限 10]: "
        _mq_n=$(printf '%s' "${REPLY:-3}" | tr -d ' \t\r')
    fi
    masque_reregister "$_mq_tgt" "$_mq_n" "$_mq_m"
    warp_invalidate_exit_ip_cache
}

menu_warp_advanced() {
    while true; do
        command -v warp_load_mode_env >/dev/null 2>&1 && warp_load_mode_env
        if [ "$WARP_MODE" = "masque" ]; then
            menu_title "WARP 高级设置 · MASQUE (usque)"
            menu_option 1 "安装 / 切换 MASQUE 子模式（双路热备 / 单路）"
            menu_option 2 "重新注册 MASQUE 账号（支持单路与失败回滚）"
            menu_option 3 "切换回「三路内核态 WireGuard UDP」"
            if [ "$MASQUE_ARCH" = "nativetun-dual" ]; then
                _mq_bak_lbl="H3 -> 切换为 H2(--http2)"
                [ "${MASQUE_TUN_BAK_PROTO:-h3}" = "http2" ] && _mq_bak_lbl="H2(--http2) -> 切换为 H3"
                menu_option 4 "切换 nativetun 备路协议（${_mq_bak_lbl}）"
                menu_option 5 "${C_R}彻底卸载 MASQUE${C_N}（先安全切回直连再清理）"
                menu_option 0 "返回"
                ask_menu "请选择 [0-5]: "
            else
                menu_option 4 "${C_R}彻底卸载 MASQUE${C_N}（先安全切回直连再清理）"
                menu_option 0 "返回"
                ask_menu "请选择 [0-4]: "
            fi
            _wa_sel="$REPLY"
            case "$_wa_sel" in
                1)
                    if ! masque_choose_arch_menu; then
                        info "已取消"
                    else
                        masque_install "$MASQUE_ARCH_SEL"
                    fi
                    pause
                    ;;
                2) menu_masque_reregister_flow; pause ;;
                3) run_warp_install_flow; pause ;;
                4)
                    if [ "$MASQUE_ARCH" = "nativetun-dual" ]; then
                        masque_toggle_tun_backup_proto
                        pause
                    elif confirm "将先安全切回直连并彻底清理 usque 服务、配置与二进制。继续？"; then
                        masque_uninstall
                        pause
                        return 0
                    else
                        info "已取消卸载"
                        pause
                    fi
                    ;;
                5)
                    if [ "$MASQUE_ARCH" = "nativetun-dual" ]; then
                        if confirm "将先安全切回直连并彻底清理 usque 服务、配置与二进制。继续？"; then
                            masque_uninstall
                            pause
                            return 0
                        else
                            info "已取消卸载"
                        fi
                        pause
                    else
                        warn "无效输入: $_wa_sel"
                    fi
                    ;;
                0|q|Q) return 0 ;;
                *) warn "无效输入: $_wa_sel" ;;
            esac
        else
            menu_title "WARP 高级设置 · WireGuard UDP"
            menu_option 1 "安装 / 重新启用三路内核态 WARP"
            menu_option 2 "立即执行一次保活修复"
            menu_option 3 "开启本机控制口 Clash API（实时显示胜出通道）"
            menu_option 4 "切换为「WARP MASQUE (usque)」模式（UDP 被封推荐）"
            menu_option 5 "${C_R}停用并移除 WARP 接口${C_N}（恢复原出站）"
            menu_option 0 "返回"
            ask_menu "请选择 [0-5]: "
            _wa_sel="$REPLY"
            case "$_wa_sel" in
                1) run_warp_install_flow; pause ;;
                2) warp_repair_once; pause ;;
                3) warp_enable_clash_api; pause ;;
                4)
                    if ! masque_choose_arch_menu; then
                        info "已取消"
                    else
                        masque_install "$MASQUE_ARCH_SEL"
                    fi
                    pause
                    ;;
                5)
                    if confirm "将恢复 sing-box 原有出站并删除 sboxwg1/2/3。继续？"; then
                        warp_disable
                        pause
                        return 0
                    else
                        info "已取消停用操作"
                    fi
                    pause
                    ;;
                0|q|Q) return 0 ;;
                *) warn "无效输入: $_wa_sel" ;;
            esac
        fi
    done
}

warp_get_yt_stack() {
    [ -f "$WARP_YT_STACK_FILE" ] || { printf 'auto\n'; return 0; }
    _ys_val=$(tr -d ' \t\r\n' < "$WARP_YT_STACK_FILE" 2>/dev/null || true)
    case "$_ys_val" in
        v4|v6) printf '%s\n' "$_ys_val" ;;
        *) printf 'auto\n' ;;
    esac
}

warp_yt_stack_label() {
    case "${1:-$(warp_get_yt_stack)}" in
        v4) printf '强制 IPv4' ;;
        v6) printf '强制 IPv6' ;;
        *)  printf '跟随全局' ;;
    esac
}

warp_yt_stack_badge() {
    case "$(warp_get_yt_stack)" in
        v4) printf '强制 V4' ;;
        v6) printf '强制 V6' ;;
        *)  printf '跟随全局' ;;
    esac
}

warp_show_yt_stack_summary() {
    if [ "$WARP_MODE" != "masque" ] && [ ! -f "$WARP_FILE" ]; then
        return 0
    fi
    _ys_cur=$(warp_get_yt_stack)
    case "$_ys_cur" in
        v4) _ys_txt="${C_G}强制 IPv4${C_N} ${C_D}(youtube / googlevideo 等)${C_N}" ;;
        v6) _ys_txt="${C_C}强制 IPv6${C_N} ${C_D}(youtube / googlevideo 等)${C_N}" ;;
        *)  _ys_txt="${C_D}跟随全局策略${C_N}" ;;
    esac
    printf '  %bYT 栈%b %b\n' "$C_D" "$C_N" "$_ys_txt"
}

warp_set_yt_stack_file() {
    _ys_target="$1"
    mkdir -p "$WARP_DIR" 2>/dev/null || return 1
    chmod 700 "$WARP_DIR" 2>/dev/null || true
    case "$_ys_target" in
        auto)
            rm -f "$WARP_YT_STACK_FILE"
            ;;
        v4|v6)
            printf '%s\n' "$_ys_target" > "$WARP_YT_STACK_FILE" || return 1
            chmod 600 "$WARP_YT_STACK_FILE" 2>/dev/null || true
            ;;
        *)
            return 1
            ;;
    esac
}

warp_yt_stack_status() {
    _ys_mode=$(warp_get_yt_stack)
    _ys_final="未知"
    _ys_rule_info="未写入托管规则"
    if [ -f "$CONF_FILE" ] && detect_json_tool >/dev/null 2>&1; then
        if [ "$JSON_ENGINE" = "python3" ]; then
            _ys_meta=$(python3 - "$CONF_FILE" <<'PYEOF' 2>/dev/null || true
import json, sys
yt = {"youtube.com","googlevideo.com","ytimg.com","ggpht.com","youtu.be","youtube-nocookie.com","youtubei.googleapis.com"}
with open(sys.argv[1], "r", encoding="utf-8") as f:
    cfg = json.load(f)
route = cfg.get("route") or {}
final = route.get("final") or ""
strat = ""
ob = ""
for r in (route.get("rules") or []):
    ds = r.get("domain_suffix") or []
    if isinstance(ds, list) and set(ds) == yt:
        if r.get("action") == "resolve" and r.get("strategy") in ("ipv4_only", "ipv6_only"):
            strat = r.get("strategy", "")
        elif r.get("action") == "route":
            ob = r.get("outbound", "")
print(f"{final}|{strat}|{ob}")
PYEOF
)
        else
            _ys_meta=$(jq -r '
              ["youtube.com","googlevideo.com","ytimg.com","ggpht.com","youtu.be","youtube-nocookie.com","youtubei.googleapis.com"] as $ytd
              | ($ytd | sort) as $ytd_s
              | (.route.final // "") as $f
              | ([.route.rules[]? | select(((.domain_suffix // []) | type == "array") and (((.domain_suffix // []) | sort) == $ytd_s) and .action == "resolve" and (.strategy == "ipv4_only" or .strategy == "ipv6_only")) | .strategy] | .[0] // "") as $st
              | ([.route.rules[]? | select(((.domain_suffix // []) | type == "array") and (((.domain_suffix // []) | sort) == $ytd_s) and .action == "route") | .outbound] | .[0] // "") as $ob
              | "\($f)|\($st)|\($ob)"
            ' "$CONF_FILE" 2>/dev/null || true)
        fi
        _ys_final=$(printf '%s' "$_ys_meta" | cut -d'|' -f1)
        _ys_strat=$(printf '%s' "$_ys_meta" | cut -d'|' -f2)
        _ys_ob=$(printf '%s' "$_ys_meta" | cut -d'|' -f3)
        if [ -n "$_ys_strat" ]; then
            _ys_rule_info="已生效 (${_ys_strat} -> ${_ys_ob:-$_ys_final})"
        else
            _ys_rule_info="无独立规则（跟随全局策略）"
        fi
    fi
    menu_title "YouTube 出口协议栈"
    echo "  当前偏好  : $(warp_yt_stack_label "$_ys_mode") (${_ys_mode})"
    echo "  route.final: ${_ys_final:-未知}"
    echo "  配置状态  : ${_ys_rule_info}"
    echo "  覆盖域名  : youtube.com / googlevideo.com / ytimg.com / ggpht.com / youtu.be / youtube-nocookie.com / youtubei.googleapis.com"
    echo "  命令行用法: sbox warp yt-stack [auto|v4|v6|status|menu]"
}

warp_apply_yt_stack() {
    _ys_raw="${1:-}"
    case "$_ys_raw" in
        v4|4|ipv4|V4) _ys_target="v4" ;;
        v6|6|ipv6|V6) _ys_target="v6" ;;
        auto|0|follow|default|off) _ys_target="auto" ;;
        *)
            err "用法: sbox warp yt-stack [auto|v4|v6|status|menu]"
            return 2
            ;;
    esac

    _ys_prev=$(warp_get_yt_stack)
    if ! warp_set_yt_stack_file "$_ys_target"; then
        err "❌ 写入 YouTube 出口栈配置失败: $WARP_YT_STACK_FILE"
        return 1
    fi

    if [ ! -f "$CONF_FILE" ]; then
        info "✅ 已记录 YouTube 出口栈偏好为「$(warp_yt_stack_label "$_ys_target")」，安装完成后自动生效"
        return 0
    fi

    warp_load_mode_env
    _ys_arch=""
    [ "$WARP_MODE" = "masque" ] && _ys_arch="$MASQUE_ARCH"

    _ys_bak="${CONF_FILE}.bak.ytstack.$(date +%Y%m%d%H%M%S)"
    _ys_tmp="${CONF_DIR}/config.ytstack.$$"
    cp -p "$CONF_FILE" "$_ys_bak" 2>/dev/null || {
        warp_set_yt_stack_file "$_ys_prev" >/dev/null 2>&1 || true
        err "❌ 备份配置文件失败"
        return 1
    }

    if ! json_reconcile_warp_rules "$CONF_FILE" "$_ys_tmp" "$_ys_arch" "" "$_ys_target"; then
        rm -f "$_ys_tmp" "$_ys_bak"
        warp_set_yt_stack_file "$_ys_prev" >/dev/null 2>&1 || true
        err "❌ 生成 YouTube 出口栈规则失败，已恢复原状态"
        return 1
    fi

    if ! "$CORE_BIN" check -c "$_ys_tmp" >/dev/null 2>&1; then
        "$CORE_BIN" check -c "$_ys_tmp" 2>&1 || true
        rm -f "$_ys_tmp" "$_ys_bak"
        warp_set_yt_stack_file "$_ys_prev" >/dev/null 2>&1 || true
        err "❌ 配置校验失败，已回滚（未改动运行中配置）"
        return 1
    fi

    if ! warp_commit_config "$_ys_tmp"; then
        cp -p "$_ys_bak" "$CONF_FILE" 2>/dev/null || true
        rm -f "$_ys_bak"
        warp_set_yt_stack_file "$_ys_prev" >/dev/null 2>&1 || true
        err "❌ 应用配置并重启 sing-box 失败，已自动回滚"
        return 1
    fi
    rm -f "$_ys_bak"

    _ys_cur_final="direct"
    if detect_json_tool >/dev/null 2>&1; then
        if [ "$JSON_ENGINE" = "python3" ]; then
            _ys_cur_final=$(python3 -c 'import json,sys; print((json.load(open(sys.argv[1], encoding="utf-8")).get("route") or {}).get("final") or "direct")' "$CONF_FILE" 2>/dev/null || printf 'direct')
        else
            _ys_cur_final=$(jq -r '.route.final // "direct"' "$CONF_FILE" 2>/dev/null || printf 'direct')
        fi
    fi
    if ! warp_is_managed_final "$_ys_cur_final"; then
        warn "ℹ️ 当前未处于 WARP 托管出口 (${_ys_cur_final:-direct})，已保存偏好「$(warp_yt_stack_label "$_ys_target")」，恢复或启用 WARP 后自动生效"
        return 0
    fi

    warp_log "切换 YouTube 出口协议栈为 $(warp_yt_stack_label "$_ys_target") (${_ys_target})"
    info "✅ YouTube 出口协议栈已切换为: $(warp_yt_stack_label "$_ys_target")（全局策略保持不变）"
    if [ "$_ys_target" = "v4" ] && command -v yt_guard_is_enabled >/dev/null 2>&1 && yt_guard_is_enabled; then
        warn "ℹ️ 提示：YouTube 403 自动守护当前仍处于开启状态（仅检测 IPv6），如固定走 V4 可按需在菜单 [5] 关闭"
    fi
    return 0
}

menu_warp_yt_stack() {
    while true; do
        menu_title "YouTube 出口协议栈 [$(warp_yt_stack_badge)]"
        menu_option 1 "跟随全局" "不添加独立规则，跟随全局 DNS 解析策略"
        menu_option 2 "强制 IPv4" "仅 YouTube 域名走 WARP IPv4（避开 V6 403/断连）"
        menu_option 3 "强制 IPv6" "仅 YouTube 域名走 WARP IPv6（全局 V4 时可用）"
        menu_option 4 "查看当前状态" "查看偏好与 config.json 实际生效规则"
        menu_option 0 "返回"
        ask_menu "请选择 [0-4]: "
        case "$REPLY" in
            1) warp_apply_yt_stack auto || true; pause ;;
            2) warp_apply_yt_stack v4 || true; pause ;;
            3) warp_apply_yt_stack v6 || true; pause ;;
            4) warp_yt_stack_status; pause ;;
            0|q|Q) return 0 ;;
            *) warn "无效输入"; pause ;;
        esac
    done
}

warp_yt_stack_command() {
    _ys_sub="${1:-status}"
    case "$_ys_sub" in
        status) warp_yt_stack_status ;;
        menu)   menu_warp_yt_stack ;;
        auto|v4|v6|4|6|ipv4|ipv6|V4|V6|follow|default|off)
            warp_apply_yt_stack "$_ys_sub"
            ;;
        *)
            err "用法: sbox warp yt-stack [auto|v4|v6|status|menu]"
            return 2
            ;;
    esac
}

run_warp_setup() {
    if [ "${1:-}" = "auto" ]; then
        warp_install
        return $?
    fi
    while true; do
        command -v warp_load_mode_env >/dev/null 2>&1 && warp_load_mode_env
        _yt_badge=""
        command -v yt_guard_badge >/dev/null 2>&1 && _yt_badge=" [$(yt_guard_badge)]"
        if [ "$WARP_MODE" = "masque" ]; then
            menu_title "WARP 出口管理 · MASQUE (usque)"
            warp_show_channel_summary
            if [ "$MASQUE_ARCH" = "dual" ] || [ "$MASQUE_ARCH" = "l4-socks" ]; then
                echo "  注：dual 主路与 l4-socks 仅转发 TCP；需原生 UDP 时可切 nativetun 或单路 socks。"
            fi
        else
            menu_title "WARP 出口管理 · WireGuard UDP"
            warp_show_channel_summary
        fi
        menu_option 1 "刷新 / 更换出口 IP" "先免注册尝试，或重注册校验 IPv4"
        menu_option 2 "切换出口通道 / 锁定" "手动选主备或 1/2/3，或恢复自动"
        menu_option 3 "查看通道详情与日志" "状态明细与最近 40 行 WARP 日志"
        if warp_is_paused; then
            menu_option 4 "恢复 WARP 出口" "切回自动优选或已锁定通道"
        else
            menu_option 4 "暂停 WARP 出口" "临时切回直连，保留账号与接口"
        fi
        menu_option 5 "YouTube 403 自动守护${_yt_badge}"
        menu_option 6 "YouTube 出口栈 [$(warp_yt_stack_badge)]" "独立强制 YouTube 走 WARP V4 / V6"
        menu_option 7 "高级设置" "换模式 / 架构 / 保活 / 重注册 / 卸载"
        menu_option 0 "返回主菜单"
        ask_menu "请选择 [0-7]: "
        _warp_choice="$REPLY"
        case "$_warp_choice" in
            1)
                if [ "$WARP_MODE" = "masque" ]; then
                    menu_masque_refresh_flow
                else
                    warp_refresh_ips
                    warp_invalidate_exit_ip_cache
                    pause
                fi
                ;;
            2) menu_warp_switch_lane ;;
            3)
                if [ "$WARP_MODE" = "masque" ]; then
                    masque_status
                else
                    warp_status
                fi
                echo ""
                menu_section "最近 WARP 日志（末 40 行）"
                tail -n 40 "$WARP_LOG" 2>/dev/null || warn "暂无 WARP 日志"
                pause
                ;;
            4)
                if [ "$WARP_MODE" = "masque" ]; then
                    if warp_is_paused; then masque_resume; else masque_pause; fi
                else
                    warp_toggle_pause
                fi
                warp_invalidate_exit_ip_cache
                pause
                ;;
            5) yt_guard_menu ;;
            6) menu_warp_yt_stack ;;
            7) menu_warp_advanced; warp_invalidate_exit_ip_cache ;;
            0|q|Q) return 0 ;;
            *) warn "无效输入: $_warp_choice"; pause ;;
        esac
    done
}

warp_command() {
    command -v warp_load_mode_env >/dev/null 2>&1 && warp_load_mode_env
    _warp_command="${1:-menu}"
    case "$_warp_command" in
        menu) run_warp_setup ;;
        install) run_warp_install_flow ;;
        status)
            if [ "$WARP_MODE" = "masque" ] && command -v masque_status >/dev/null 2>&1; then
                masque_status
            else
                warp_status
            fi
            ;;
        repair) warp_repair_once ;;
        switch)
            shift
            warp_switch_active_lane "$@"
            ;;
        refresh)
            shift
            if [ "$WARP_MODE" = "masque" ] && command -v masque_refresh_ips >/dev/null 2>&1; then
                masque_refresh_ips "$@"
            else
                warp_refresh_ips "$@"
            fi
            ;;
        yt-guard)
            shift
            yt_guard_command "$@"
            ;;
        yt-stack)
            shift
            warp_yt_stack_command "$@"
            ;;
        pause)
            if [ "$WARP_MODE" = "masque" ] && command -v masque_pause >/dev/null 2>&1; then
                masque_pause
            else
                warp_pause
            fi
            ;;
        resume)
            if [ "$WARP_MODE" = "masque" ] && command -v masque_resume >/dev/null 2>&1; then
                masque_resume
            else
                warp_resume
            fi
            ;;
        api) warp_enable_clash_api ;;
        disable)
            if [ "$WARP_MODE" = "masque" ] && command -v masque_uninstall >/dev/null 2>&1; then
                confirm "将恢复 sing-box 原有出站并卸载 MASQUE。继续？" && masque_uninstall
            else
                confirm "将恢复 sing-box 原有出站并删除 sboxwg1/2/3。继续？" && warp_disable
            fi
            ;;
        masque)
            _mq_sub="${2:-}"
            case "$_mq_sub" in
                ""|install) masque_install "" ;;
                nativetun-dual|nativetun|dual|l4-socks|socks|socks-http2) masque_install "$_mq_sub" ;;
                bak-proto) masque_toggle_tun_backup_proto ;;
                status) masque_status ;;
                reregister) masque_reregister "${3:-all}" "${4:-3}" "${5:-v4}" ;;
                pause) masque_pause ;;
                resume) masque_resume ;;
                uninstall) masque_uninstall ;;
                *) err "用法: sbox warp masque [nativetun-dual|nativetun|dual|l4-socks|socks|socks-http2|bak-proto|status|reregister [all|main|backup] [次数] [v4|v6|any]|pause|resume|uninstall]"; return 2 ;;
            esac
            ;;
        mq-tun-up)
            masque_tun_apply_slot "${2:-1}"
            ;;
        daemon) warp_daemon ;;
        log) tail -n 100 "$WARP_LOG" 2>/dev/null || warn "暂无 WARP 保活日志" ;;
        *)
            err "用法: sbox warp [menu|install|status|repair|switch [1|2|3|auto]|refresh|yt-guard|yt-stack [auto|v4|v6|status]|pause|resume|api|disable|masque|daemon|log]"
            return 2
            ;;
    esac
}
