# ------------------------------------------------------------------------------
# WARP MASQUE (usque) 双模支持：单路 / 双路异构热备、动态内存档位与生命周期管理
# ------------------------------------------------------------------------------

WARP_MODE_ENV="${WARP_DIR}/mode.env"
MASQUE_BIN="/usr/local/bin/usque"
MASQUE_HOOK_BIN="/usr/local/bin/sbox-usque-hook"
MASQUE_WATCHDOG_BIN="/usr/local/bin/sbox-usque-watchdog"
MASQUE_WATCHDOG_SVC="sbox-usque-watchdog"
MASQUE_WATCHDOG_VER="4"
MASQUE_CONF_MAIN="${WARP_DIR}/masque-primary.json"
MASQUE_CONF_BACKUP="${WARP_DIR}/masque-backup.json"
MASQUE_BASE_PORT="40000"
MASQUE_TUN_IFACE_MAIN="sboxmq1"
MASQUE_TUN_IFACE_BACKUP="sboxmq2"
MASQUE_TUN_TABLE_MAIN="52201"
MASQUE_TUN_TABLE_BACKUP="52202"
MASQUE_TRACE_V4="https://1.1.1.1/cdn-cgi/trace"
MASQUE_TRACE_V6="https://[2606:4700:4700::1111]/cdn-cgi/trace"

WARP_MODE="wg"
MASQUE_ARCH="dual"
MASQUE_TUN_BAK_PROTO="h3"
MASQUE_PORT_MAIN="40000"
MASQUE_PORT_BACKUP="40001"
MASQUE_EXIT_CACHE_AT=0
MASQUE_EXIT_CACHE_MAIN=""
MASQUE_EXIT_CACHE_BACKUP=""

masque_is_tun_arch() {
    case "${1:-$MASQUE_ARCH}" in
        nativetun|nativetun-dual) return 0 ;;
        *) return 1 ;;
    esac
}

masque_is_dual_arch() {
    case "${1:-$MASQUE_ARCH}" in
        dual|nativetun-dual) return 0 ;;
        *) return 1 ;;
    esac
}

masque_has_ipv4_default_route() {
    command -v ip >/dev/null 2>&1 || return 1
    [ -n "$(ip -4 route show default 2>/dev/null | head -n1)" ] || \
        [ -n "$(ip -4 route show table main default 2>/dev/null | head -n1)" ]
}

warp_load_mode_env() {
    WARP_MODE="wg"
    MASQUE_ARCH="dual"
    MASQUE_TUN_BAK_PROTO="h3"
    MASQUE_PORT_MAIN="40000"
    MASQUE_PORT_BACKUP="40001"
    if [ -f "$WARP_MODE_ENV" ]; then
        # shellcheck disable=SC1090
        . "$WARP_MODE_ENV" 2>/dev/null || true
    fi
    case "$WARP_MODE" in
        wg|masque) ;;
        *) WARP_MODE="wg" ;;
    esac
    case "$MASQUE_ARCH" in
        nativetun-dual|nativetun|dual|l4-socks|socks|socks-http2) ;;
        *) MASQUE_ARCH="dual" ;;
    esac
    case "$MASQUE_TUN_BAK_PROTO" in
        h3|http2) ;;
        *) MASQUE_TUN_BAK_PROTO="h3" ;;
    esac
    case "$MASQUE_PORT_MAIN" in ''|*[!0-9]*) MASQUE_PORT_MAIN="40000" ;; esac
    case "$MASQUE_PORT_BACKUP" in ''|*[!0-9]*) MASQUE_PORT_BACKUP="40001" ;; esac
}

warp_save_mode_env() {
    mkdir -p "$WARP_DIR" || return 1
    chmod 700 "$WARP_DIR" 2>/dev/null || true
    _mq_tmp="${WARP_MODE_ENV}.tmp.$$"
    cat > "$_mq_tmp" <<EOF
WARP_MODE="${WARP_MODE}"
MASQUE_ARCH="${MASQUE_ARCH}"
MASQUE_TUN_BAK_PROTO="${MASQUE_TUN_BAK_PROTO}"
MASQUE_PORT_MAIN="${MASQUE_PORT_MAIN}"
MASQUE_PORT_BACKUP="${MASQUE_PORT_BACKUP}"
EOF
    chmod 600 "$_mq_tmp" 2>/dev/null || true
    mv -f "$_mq_tmp" "$WARP_MODE_ENV"
}

masque_arch_label() {
    case "$1" in
        nativetun-dual)
            _mq_bp="H3"
            [ "${MASQUE_TUN_BAK_PROTO:-h3}" = "http2" ] && _mq_bp="H2"
            printf '双路 nativetun (sboxmq1 H3 + sboxmq2 %s, 原生TCP+UDP)' "$_mq_bp"
            ;;
        nativetun)   printf '单路 nativetun (sboxmq1 H3, 原生TCP+UDP, ~14MB)' ;;
        dual)        printf '双路异构热备 (l4-socks主 + socks--http2备, 主路仅TCP)' ;;
        l4-socks)    printf '单路 l4-socks (UDP 443, 仅TCP, 最低开销)' ;;
        socks)       printf '单路 socks (UDP 443, 完整TCP+UDP)' ;;
        socks-http2) printf '单路 socks --http2 (TCP 443, 全UDP封禁兜底)' ;;
        *)           printf '%s' "$1" ;;
    esac
}

masque_ensure_deps() {
    _mq_need=""
    for _mq_cmd in curl unzip jq; do
        command -v "$_mq_cmd" >/dev/null 2>&1 || _mq_need="${_mq_need} $_mq_cmd"
    done
    [ -z "$_mq_need" ] && return 0
    info "📦 正在安装 MASQUE 所需依赖:${_mq_need}..."
    case "$OS_TYPE" in
        alpine|debian)
            install_pkg curl ca-certificates unzip jq || return 1
            ;;
        *)
            err "❌ MASQUE 模式仅支持 Alpine、Debian 与 Ubuntu"
            return 1
            ;;
    esac
}

# 检测宿主机是否具备 nativetun 能力：/dev/net/tun + 完整 iproute2 (ip tuntap) + ip rule 权限 + usque nativetun
masque_supports_nativetun() {
    [ -c /dev/net/tun ] || return 1
    command -v ip >/dev/null 2>&1 || return 1
    ip tuntap list >/dev/null 2>&1 || return 1
    if [ -x "$MASQUE_BIN" ]; then
        "$MASQUE_BIN" nativetun --help >/dev/null 2>&1 || return 1
    fi
    # 轻量 ip rule 权限试探（在空闲 pref 上添加并立即清理，防止部分 LXC 禁止策略路由）
    _mq_test_pref=10999
    _mq_rules=$(ip -4 rule show 2>/dev/null || true)
    while printf '%s\n' "$_mq_rules" | grep -q "^${_mq_test_pref}:"; do
        _mq_test_pref=$((_mq_test_pref - 1))
        [ "$_mq_test_pref" -lt 10900 ] && return 1
    done
    ip -4 rule add pref "$_mq_test_pref" oif lo table 52299 >/dev/null 2>&1 || return 1
    ip -4 rule del pref "$_mq_test_pref" oif lo table 52299 >/dev/null 2>&1 || true
    return 0
}

masque_detect_arch() {
    case "$(uname -m)" in
        x86_64|amd64)  printf 'amd64\n' ;;
        aarch64|arm64) printf 'arm64\n' ;;
        *)
            err "❌ 不支持的 CPU 架构: $(uname -m)（usque 仅提供 amd64 / arm64）"
            return 1
            ;;
    esac
}

masque_ensure_bin() {
    if [ -x "$MASQUE_BIN" ]; then
        return 0
    fi
    masque_ensure_deps || return 1
    _mq_arch=$(masque_detect_arch) || return 1
    _mq_api="https://api.github.com/repos/Diniboy1123/usque/releases/latest"
    _mq_dl_url=""

    info "⬇️  正在获取 usque 最新版本信息 (${_mq_arch})..."
    _mq_json=$(curl -fsSL --connect-timeout 8 --max-time 15 "$_mq_api" 2>/dev/null || true)
    if [ -n "$_mq_json" ]; then
        _mq_dl_url=$(printf '%s' "$_mq_json" | jq -r --arg a "$_mq_arch" '
            [.assets[]? | select(.name | test("linux.*" + $a + "\\.zip$"; "i")) | .browser_download_url][0] // empty
        ' 2>/dev/null || true)
    fi

    if [ -z "$_mq_dl_url" ]; then
        warn "⚠️ GitHub API 不可用或触发限流，改用 releases/latest 重定向解析版本号..."
        _mq_redir=$(curl -sIL -o /dev/null -w '%{url_effective}' --connect-timeout 8 --max-time 15 \
            "https://github.com/Diniboy1123/usque/releases/latest" 2>/dev/null || true)
        _mq_tag="${_mq_redir##*/}"
        _mq_ver="${_mq_tag#v}"
        if [ -z "$_mq_ver" ] || [ "$_mq_ver" = "latest" ]; then
            err "❌ 无法解析 usque 最新版本号，请检查网络连通性"
            return 1
        fi
        _mq_dl_url="https://github.com/Diniboy1123/usque/releases/download/${_mq_tag}/usque_${_mq_ver}_linux_${_mq_arch}.zip"
    fi

    _mq_dl_url="${GH_PROXY:-}${_mq_dl_url}"
    _mq_workdir="/tmp/usque_dl.$$"
    mkdir -p "$_mq_workdir" || return 1
    info "⬇️  正在下载 usque: $_mq_dl_url"
    if ! curl -fsSL --connect-timeout 10 --max-time 60 "$_mq_dl_url" -o "${_mq_workdir}/usque.zip"; then
        rm -rf "$_mq_workdir"
        err "❌ 下载 usque 压缩包失败"
        return 1
    fi
    if ! unzip -oq "${_mq_workdir}/usque.zip" -d "$_mq_workdir"; then
        rm -rf "$_mq_workdir"
        err "❌ 解压 usque 压缩包失败"
        return 1
    fi
    _mq_extracted=$(find "$_mq_workdir" -type f -name 'usque' 2>/dev/null | head -n 1 || true)
    if [ -z "$_mq_extracted" ] || [ ! -s "$_mq_extracted" ]; then
        rm -rf "$_mq_workdir"
        err "❌ 压缩包中未找到 usque 二进制文件"
        return 1
    fi
    mv -f "$_mq_extracted" "$MASQUE_BIN" && chmod 755 "$MASQUE_BIN"
    rm -rf "$_mq_workdir"
    info "✅ usque 已安装至 $MASQUE_BIN"
}

masque_port_in_use() {
    _mq_p="$1"
    if command -v ss >/dev/null 2>&1; then
        ss -lnt 2>/dev/null | grep -Eq "[:.]${_mq_p}[[:space:]]" && return 0
    elif command -v netstat >/dev/null 2>&1; then
        netstat -lnt 2>/dev/null | grep -Eq "[:.]${_mq_p}[[:space:]]" && return 0
    fi
    return 1
}

masque_pick_port() {
    _mq_start="${1:-$MASQUE_BASE_PORT}"
    _mq_skip="${2:-0}"
    _mq_p="$_mq_start"
    _mq_end=$((_mq_start + 200))
    while [ "$_mq_p" -le "$_mq_end" ]; do
        if [ "$_mq_p" != "$_mq_skip" ] && ! masque_port_in_use "$_mq_p"; then
            printf '%s\n' "$_mq_p"
            return 0
        fi
        _mq_p=$((_mq_p + 1))
    done
    printf '%s\n' "$_mq_start"
}

# 取 min(物理内存, cgroup 限额)，兼容 cgroup v1/v2 无上限占位值
masque_total_mem_mib() {
    _mq_phys_kb=$(awk '/^MemTotal:/{print $2; exit}' /proc/meminfo 2>/dev/null || echo 0)
    _mq_phys_mib=0
    case "$_mq_phys_kb" in ''|*[!0-9]*) _mq_phys_kb=0 ;; esac
    [ "$_mq_phys_kb" -gt 0 ] && _mq_phys_mib=$((_mq_phys_kb / 1024))

    _mq_cg_mib=0
    _mq_raw=""
    if [ -r /sys/fs/cgroup/memory.max ]; then
        _mq_raw=$(cat /sys/fs/cgroup/memory.max 2>/dev/null || true)
    elif [ -r /sys/fs/cgroup/memory/memory.limit_in_bytes ]; then
        _mq_raw=$(cat /sys/fs/cgroup/memory/memory.limit_in_bytes 2>/dev/null || true)
    fi
    case "$_mq_raw" in
        ''|max|*[!0-9]*) ;;
        *)
            if [ "$_mq_raw" -gt 0 ] 2>/dev/null; then
                _mq_tmp_mib=$((_mq_raw / 1048576))
                # 忽略 Linux cgroup v1 常见无上限超大值 (如 9223372036854771712)
                if [ "$_mq_tmp_mib" -gt 0 ] && [ "$_mq_tmp_mib" -le 131072 ]; then
                    _mq_cg_mib="$_mq_tmp_mib"
                fi
            fi
            ;;
    esac

    if [ "$_mq_phys_mib" -gt 0 ] && [ "$_mq_cg_mib" -gt 0 ]; then
        if [ "$_mq_cg_mib" -lt "$_mq_phys_mib" ]; then
            printf '%s\n' "$_mq_cg_mib"
        else
            printf '%s\n' "$_mq_phys_mib"
        fi
    elif [ "$_mq_cg_mib" -gt 0 ]; then
        printf '%s\n' "$_mq_cg_mib"
    elif [ "$_mq_phys_mib" -gt 0 ]; then
        printf '%s\n' "$_mq_phys_mib"
    else
        printf '128\n'
    fi
}

# 输出格式: "<GOMEMLIMIT>|<GOGC>|<MemoryHigh>|<MemoryMax>"
masque_calc_mem_tier() {
    _mq_role="${1:-single}"
    _mq_mem=$(masque_total_mem_mib)
    if [ "$_mq_mem" -le 192 ]; then
        case "$_mq_role" in
            dual-main)   printf '34MiB|100|42M|54M\n' ;;
            dual-backup) printf '20MiB|50|28M|40M\n' ;;
            *)           printf '40MiB|100|48M|64M\n' ;;
        esac
    elif [ "$_mq_mem" -le 384 ]; then
        case "$_mq_role" in
            dual-main)   printf '48MiB|100|60M|80M\n' ;;
            dual-backup) printf '20MiB|50|28M|40M\n' ;;
            *)           printf '56MiB|100|68M|92M\n' ;;
        esac
    elif [ "$_mq_mem" -le 768 ]; then
        case "$_mq_role" in
            dual-main)   printf '64MiB|100|80M|112M\n' ;;
            dual-backup) printf '28MiB|50|36M|52M\n' ;;
            *)           printf '80MiB|100|96M|128M\n' ;;
        esac
    else
        case "$_mq_role" in
            dual-main)   printf '96MiB|100|128M|192M\n' ;;
            dual-backup) printf '36MiB|100|48M|64M\n' ;;
            *)           printf '112MiB|100|144M|224M\n' ;;
        esac
    fi
}

masque_tune_udp_buf() {
    command -v sysctl >/dev/null 2>&1 || return 0
    _mq_rmem=$(sysctl -n net.core.rmem_max 2>/dev/null || echo 0)
    _mq_wmem=$(sysctl -n net.core.wmem_max 2>/dev/null || echo 0)
    case "$_mq_rmem" in ''|*[!0-9]*) _mq_rmem=0 ;; esac
    case "$_mq_wmem" in ''|*[!0-9]*) _mq_wmem=0 ;; esac
    if [ "$_mq_rmem" -lt 2621440 ]; then
        sysctl -w net.core.rmem_max=2621440 >/dev/null 2>&1 || true
    fi
    if [ "$_mq_wmem" -lt 2621440 ]; then
        sysctl -w net.core.wmem_max=2621440 >/dev/null 2>&1 || true
    fi
}

# 安全注册：先写入临时配置，成功且非空合法 JSON 后再原子替换，防止限流丢号
masque_register_config() {
    _mq_target="$1"
    mkdir -p "$WARP_DIR" || return 1
    chmod 700 "$WARP_DIR" 2>/dev/null || true
    _mq_tmp="${_mq_target}.reg.$$"
    rm -f "$_mq_tmp"
    info "📝 正在注册 Cloudflare WARP MASQUE 账号 ($(basename "$_mq_target"))..."
    if ! "$MASQUE_BIN" -c "$_mq_tmp" register --accept-tos >/dev/null 2>&1; then
        rm -f "$_mq_tmp"
        err "❌ MASQUE 账号注册失败（可能触发 Cloudflare 频率限制），保留原有配置"
        return 1
    fi
    if [ ! -s "$_mq_tmp" ] || ! jq -e 'type == "object"' "$_mq_tmp" >/dev/null 2>&1; then
        rm -f "$_mq_tmp"
        err "❌ 生成的 MASQUE 配置校验失败，已回滚"
        return 1
    fi
    chmod 600 "$_mq_tmp" 2>/dev/null || true
    mv -f "$_mq_tmp" "$_mq_target"
    info "✅ MASQUE 配置已就绪: $_mq_target"
}

masque_ensure_configs() {
    _mq_arch="${1:-$MASQUE_ARCH}"
    if [ ! -s "$MASQUE_CONF_MAIN" ]; then
        masque_register_config "$MASQUE_CONF_MAIN" || return 1
    fi
    if masque_is_dual_arch "$_mq_arch" && [ ! -s "$MASQUE_CONF_BACKUP" ]; then
        masque_register_config "$MASQUE_CONF_BACKUP" || return 1
    fi
    return 0
}

masque_tun_iface_for_slot() {
    case "$1" in
        2|backup) printf '%s\n' "$MASQUE_TUN_IFACE_BACKUP" ;;
        *)        printf '%s\n' "$MASQUE_TUN_IFACE_MAIN" ;;
    esac
}

masque_tun_table_for_slot() {
    case "$1" in
        2|backup) printf '%s\n' "$MASQUE_TUN_TABLE_BACKUP" ;;
        *)        printf '%s\n' "$MASQUE_TUN_TABLE_MAIN" ;;
    esac
}

masque_tun_conf_for_slot() {
    case "$1" in
        2|backup) printf '%s\n' "$MASQUE_CONF_BACKUP" ;;
        *)        printf '%s\n' "$MASQUE_CONF_MAIN" ;;
    esac
}

# 幂等创建/修复单路持久化 TUN 网卡与 oif 独立策略路由表（供 start_pre 与 --on-connect 无参钩子调用）
masque_tun_apply_slot() {
    _mq_slot="${1:-1}"
    _mq_iface=$(masque_tun_iface_for_slot "$_mq_slot")
    _mq_table=$(masque_tun_table_for_slot "$_mq_slot")
    _mq_conf=$(masque_tun_conf_for_slot "$_mq_slot")
    [ -s "$_mq_conf" ] || { err "❌ 缺少 MASQUE 配置文件: $_mq_conf"; return 1; }

    _mq_v4=$(jq -r '.ipv4 // .v4 // empty' "$_mq_conf" 2>/dev/null | head -n1 || true)
    _mq_v6=$(jq -r '.ipv6 // .v6 // empty' "$_mq_conf" 2>/dev/null | head -n1 || true)
    _mq_v4="${_mq_v4%%/*}"
    _mq_v6="${_mq_v6%%/*}"
    [ -n "$_mq_v4" ] || _mq_v4="172.16.0.2"

    _mq_v4_routes=$(ip -4 route show table "$_mq_table" 2>/dev/null || true)
    if [ -n "$_mq_v4_routes" ] && ! printf '%s\n' "$_mq_v4_routes" | grep -q "^default dev ${_mq_iface}"; then
        err "❌ 路由表 $_mq_table 已被占用，拒绝覆盖现有路由"
        return 1
    fi
    _mq_v6_routes=$(ip -6 route show table "$_mq_table" 2>/dev/null || true)
    if [ -n "$_mq_v6_routes" ] && ! printf '%s\n' "$_mq_v6_routes" | grep -q "^default dev ${_mq_iface}"; then
        err "❌ IPv6 路由表 $_mq_table 已被占用，拒绝覆盖现有路由"
        return 1
    fi

    if ! ip link show dev "$_mq_iface" >/dev/null 2>&1; then
        ip tuntap add dev "$_mq_iface" mode tun || {
            err "❌ 无法创建持久化 TUN 网卡 $_mq_iface"
            return 1
        }
    fi
    if command -v sysctl >/dev/null 2>&1; then
        sysctl -w "net.ipv4.conf.${_mq_iface}.rp_filter=2" >/dev/null 2>&1 || true
    fi
    ip -4 address replace "${_mq_v4}/32" dev "$_mq_iface" || return 1
    ip link set mtu 1280 up dev "$_mq_iface" || return 1
    ip -4 route replace default dev "$_mq_iface" table "$_mq_table" || return 1
    warp_add_policy_rule 4 "$_mq_iface" "$_mq_table" || return 1

    if [ -n "$_mq_v6" ]; then
        if ip -6 address replace "${_mq_v6}/128" dev "$_mq_iface" 2>/dev/null; then
            ip -6 route replace default dev "$_mq_iface" table "$_mq_table" || return 1
            warp_add_policy_rule 6 "$_mq_iface" "$_mq_table" || return 1
        fi
    fi
    return 0
}

masque_tun_cleanup_slot() {
    _mq_slot="${1:-1}"
    _mq_iface=$(masque_tun_iface_for_slot "$_mq_slot")
    _mq_table=$(masque_tun_table_for_slot "$_mq_slot")
    command -v ip >/dev/null 2>&1 || return 0
    while ip -4 rule del oif "$_mq_iface" table "$_mq_table" 2>/dev/null; do :; done
    while ip -6 rule del oif "$_mq_iface" table "$_mq_table" 2>/dev/null; do :; done
    ip -4 route flush table "$_mq_table" 2>/dev/null || true
    ip -6 route flush table "$_mq_table" 2>/dev/null || true
    ip link set dev "$_mq_iface" down 2>/dev/null || true
    ip link del dev "$_mq_iface" 2>/dev/null || true
}

masque_tun_cleanup_all() {
    masque_tun_cleanup_slot 1
    masque_tun_cleanup_slot 2
}

masque_write_hook_script() {
    cat > "$MASQUE_HOOK_BIN" <<EOF
#!/bin/sh
# sbox WARP MASQUE nativetun 事件钩子：connect 路由对账 / disconnect 毫秒级秒切备路（严禁阻塞与慢探测，始终 exit 0）

MODE_ENV="${WARP_MODE_ENV}"
CONF_FILE="${CONF_FILE}"
EOF
    cat >> "$MASQUE_HOOK_BIN" <<'EOF'
_evt="${USQUE_EVENT:-connect}"
_iface="${USQUE_IFACE:-}"

case "$_evt" in
    disconnect)
        [ "$_iface" = "sboxmq1" ] || exit 0
        [ -d /sys/class/net/sboxmq2 ] || exit 0
        MASQUE_ARCH=""
        [ -f "$MODE_ENV" ] && . "$MODE_ENV" 2>/dev/null || true
        [ "$MASQUE_ARCH" = "nativetun-dual" ] || exit 0
        [ -f "$CONF_FILE" ] || exit 0
        command -v jq >/dev/null 2>&1 && command -v curl >/dev/null 2>&1 || exit 0

        _ctrl=$(jq -r '.experimental.clash_api.external_controller // empty' "$CONF_FILE" 2>/dev/null || true)
        [ -n "$_ctrl" ] || exit 0
        case "$_ctrl" in
            :*) _ctrl="127.0.0.1${_ctrl}" ;;
            0.0.0.0:*) _ctrl="127.0.0.1:${_ctrl#0.0.0.0:}" ;;
            \[::\]:*) _ctrl="127.0.0.1:${_ctrl#\[::\]:}" ;;
        esac
        _secret=$(jq -r '.experimental.clash_api.secret // empty' "$CONF_FILE" 2>/dev/null || true)
        if [ -n "$_secret" ]; then
            _resp=$(curl -fsS --connect-timeout 1 --max-time 2 \
                -H "Authorization: Bearer ${_secret}" \
                "http://${_ctrl}/proxies/sbox-warp-auto" 2>/dev/null || true)
        else
            _resp=$(curl -fsS --connect-timeout 1 --max-time 2 \
                "http://${_ctrl}/proxies/sbox-warp-auto" 2>/dev/null || true)
        fi
        _now=$(printf '%s' "$_resp" | jq -r '.now // empty' 2>/dev/null || true)
        [ "$_now" = "sbox-warp-2" ] && exit 0
        if [ -n "$_secret" ]; then
            curl -fsS -X PUT --connect-timeout 1 --max-time 2 \
                -H "Authorization: Bearer ${_secret}" \
                -H "Content-Type: application/json" \
                -d '{"name":"sbox-warp-2"}' \
                "http://${_ctrl}/proxies/sbox-warp-auto" >/dev/null 2>&1 || true
        else
            curl -fsS -X PUT --connect-timeout 1 --max-time 2 \
                -H "Content-Type: application/json" \
                -d '{"name":"sbox-warp-2"}' \
                "http://${_ctrl}/proxies/sbox-warp-auto" >/dev/null 2>&1 || true
        fi
        exit 0
        ;;
    ""|connect)
        case "$_iface" in
            sboxmq1) /usr/local/bin/sbox warp mq-tun-up 1 >/dev/null 2>&1 || true ;;
            sboxmq2) /usr/local/bin/sbox warp mq-tun-up 2 >/dev/null 2>&1 || true ;;
        esac
        exit 0
        ;;
    *)
        exit 0
        ;;
esac
EOF
    chmod +x "$MASQUE_HOOK_BIN"
}

masque_exec_args_for_role() {
    _mq_role="$1"
    _mq_arch="$2"
    _mq_port="$3"
    case "$_mq_role" in
        backup)
            case "$_mq_arch" in
                nativetun-dual)
                    _mq_h2=""
                    [ "${MASQUE_TUN_BAK_PROTO:-h3}" = "http2" ] && masque_has_ipv4_default_route && _mq_h2=" --http2"
                    printf '%s -c %s nativetun --interface-name %s --persist --always-reconnect --no-iproute2 --keepalive-period 30s%s --on-connect %s --on-disconnect %s\n' \
                        "$MASQUE_BIN" "$MASQUE_CONF_BACKUP" "$MASQUE_TUN_IFACE_BACKUP" "$_mq_h2" "$MASQUE_HOOK_BIN" "$MASQUE_HOOK_BIN"
                    ;;
                *)
                    printf '%s -c %s socks --http2 -b 127.0.0.1 -p %s\n' "$MASQUE_BIN" "$MASQUE_CONF_BACKUP" "$_mq_port"
                    ;;
            esac
            ;;
        *)
            case "$_mq_arch" in
                nativetun|nativetun-dual)
                    printf '%s -c %s nativetun --interface-name %s --persist --always-reconnect --no-iproute2 --keepalive-period 30s --on-connect %s --on-disconnect %s\n' \
                        "$MASQUE_BIN" "$MASQUE_CONF_MAIN" "$MASQUE_TUN_IFACE_MAIN" "$MASQUE_HOOK_BIN" "$MASQUE_HOOK_BIN"
                    ;;
                dual|l4-socks)
                    printf '%s -c %s l4-socks -b 127.0.0.1 -p %s\n' "$MASQUE_BIN" "$MASQUE_CONF_MAIN" "$_mq_port"
                    ;;
                socks)
                    printf '%s -c %s socks -b 127.0.0.1 -p %s\n' "$MASQUE_BIN" "$MASQUE_CONF_MAIN" "$_mq_port"
                    ;;
                socks-http2)
                    printf '%s -c %s socks --http2 -b 127.0.0.1 -p %s\n' "$MASQUE_BIN" "$MASQUE_CONF_MAIN" "$_mq_port"
                    ;;
            esac
            ;;
    esac
}

masque_write_one_systemd() {
    _mq_svc="$1"
    _mq_desc="$2"
    _mq_exec="$3"
    _mq_tier="$4"
    _mq_pre="${5:-}"
    _mq_gomem=$(printf '%s' "$_mq_tier" | cut -d'|' -f1)
    _mq_gogc=$(printf '%s' "$_mq_tier" | cut -d'|' -f2)
    _mq_mhigh=$(printf '%s' "$_mq_tier" | cut -d'|' -f3)
    _mq_mmax=$(printf '%s' "$_mq_tier" | cut -d'|' -f4)
    _mq_pre_line=""
    [ -n "$_mq_pre" ] && _mq_pre_line="ExecStartPre=${_mq_pre}"

    cat > "/etc/systemd/system/${_mq_svc}.service" <<EOF
[Unit]
Description=${_mq_desc}
After=network-online.target
Wants=network-online.target
Before=sing-box.service

[Service]
Type=simple
User=root
Environment="GOMEMLIMIT=${_mq_gomem}"
Environment="GOGC=${_mq_gogc}"
${_mq_pre_line}
ExecStart=${_mq_exec}
Restart=always
RestartSec=3
TasksMax=64
Nice=5
OOMScoreAdjust=200
MemoryHigh=${_mq_mhigh}
MemoryMax=${_mq_mmax}
StandardOutput=null
StandardError=null
NoNewPrivileges=true

[Install]
WantedBy=multi-user.target
EOF
    if [ -z "$_mq_pre_line" ]; then
        sed '/^[[:space:]]*$/d' "/etc/systemd/system/${_mq_svc}.service" > "/etc/systemd/system/${_mq_svc}.service.clean" && \
            mv -f "/etc/systemd/system/${_mq_svc}.service.clean" "/etc/systemd/system/${_mq_svc}.service"
    fi
}

masque_write_one_openrc() {
    _mq_svc="$1"
    _mq_desc="$2"
    _mq_conf="$3"
    _mq_subargs="$4"
    _mq_gomem="$5"
    _mq_gogc="$6"
    _mq_pre="${7:-}"

    cat > "/etc/init.d/${_mq_svc}" <<EOF
#!/sbin/openrc-run
name="${_mq_svc}"
description="${_mq_desc}"
export GOMEMLIMIT="${_mq_gomem}"
export GOGC="${_mq_gogc}"
command="${MASQUE_BIN}"
command_args="-c ${_mq_conf} ${_mq_subargs}"
supervisor="supervise-daemon"
respawn_delay=3
respawn_max=0
pidfile="/run/${_mq_svc}.pid"
output_log="/dev/null"
error_log="/dev/null"

depend() {
    need net
    before sing-box
}
EOF
    if [ -n "$_mq_pre" ]; then
        cat >> "/etc/init.d/${_mq_svc}" <<EOF

start_pre() {
    ${_mq_pre}
}
EOF
    fi
    chmod +x "/etc/init.d/${_mq_svc}"
}

masque_openrc_subargs() {
    _mq_role="$1"
    _mq_arch="$2"
    _mq_port="$3"
    case "$_mq_role" in
        backup)
            case "$_mq_arch" in
                nativetun-dual)
                    _mq_h2=""
                    [ "${MASQUE_TUN_BAK_PROTO:-h3}" = "http2" ] && masque_has_ipv4_default_route && _mq_h2=" --http2"
                    printf 'nativetun --interface-name %s --persist --always-reconnect --no-iproute2 --keepalive-period 30s%s --on-connect %s --on-disconnect %s\n' \
                        "$MASQUE_TUN_IFACE_BACKUP" "$_mq_h2" "$MASQUE_HOOK_BIN" "$MASQUE_HOOK_BIN"
                    ;;
                *)
                    printf 'socks --http2 -b 127.0.0.1 -p %s\n' "$_mq_port"
                    ;;
            esac
            ;;
        *)
            case "$_mq_arch" in
                nativetun|nativetun-dual)
                    printf 'nativetun --interface-name %s --persist --always-reconnect --no-iproute2 --keepalive-period 30s --on-connect %s --on-disconnect %s\n' \
                        "$MASQUE_TUN_IFACE_MAIN" "$MASQUE_HOOK_BIN" "$MASQUE_HOOK_BIN"
                    ;;
                dual|l4-socks) printf 'l4-socks -b 127.0.0.1 -p %s\n' "$_mq_port" ;;
                socks)         printf 'socks -b 127.0.0.1 -p %s\n' "$_mq_port" ;;
                socks-http2)   printf 'socks --http2 -b 127.0.0.1 -p %s\n' "$_mq_port" ;;
            esac
            ;;
    esac
}

masque_write_watchdog_script() {
    cat > "$MASQUE_WATCHDOG_BIN" <<EOF
#!/bin/sh
# SBOX_WATCHDOG_VER=${MASQUE_WATCHDOG_VER}
# sbox WARP MASQUE 轻量防假死与主备切换守护（支持 socks 与 nativetun，做进程自愈与 selector 幂等切备/回切）

MODE_ENV="${WARP_MODE_ENV}"
PAUSE_FLAG="${WARP_PAUSE_FLAG}"
PIN_FILE="${WARP_PIN_FILE}"
CONF_FILE="${CONF_FILE}"
TUN_IFACE_MAIN="${MASQUE_TUN_IFACE_MAIN}"
TUN_IFACE_BACKUP="${MASQUE_TUN_IFACE_BACKUP}"
EOF
    cat >> "$MASQUE_WATCHDOG_BIN" <<'EOF'
TRACE_URL="https://www.cloudflare.com/cdn-cgi/trace"

WARP_MODE="wg"
MASQUE_ARCH="dual"
MASQUE_PORT_MAIN="40000"
MASQUE_PORT_BACKUP="40001"
if [ -f "$MODE_ENV" ]; then
    . "$MODE_ENV" 2>/dev/null || true
fi
case "$MASQUE_PORT_MAIN" in ''|*[!0-9]*) MASQUE_PORT_MAIN="40000" ;; esac
case "$MASQUE_PORT_BACKUP" in ''|*[!0-9]*) MASQUE_PORT_BACKUP="40001" ;; esac

if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
    WD_INIT="systemd"
elif command -v rc-service >/dev/null 2>&1; then
    WD_INIT="openrc"
else
    exit 0
fi

_is_tun_arch() {
    case "$MASQUE_ARCH" in
        nativetun|nativetun-dual) return 0 ;;
        *) return 1 ;;
    esac
}

_is_dual_arch() {
    case "$MASQUE_ARCH" in
        dual|nativetun-dual) return 0 ;;
        *) return 1 ;;
    esac
}

_probe_lane() {
    if _is_tun_arch; then
        _pl_if="$TUN_IFACE_MAIN"
        [ "$1" = "backup" ] && _pl_if="$TUN_IFACE_BACKUP"
        curl -fsS --interface "$_pl_if" --connect-timeout 3 --max-time 6 -o /dev/null "$TRACE_URL" >/dev/null 2>&1
    else
        _pl_p="$MASQUE_PORT_MAIN"
        [ "$1" = "backup" ] && _pl_p="$MASQUE_PORT_BACKUP"
        curl -fsS --socks5-hostname "127.0.0.1:${_pl_p}" --connect-timeout 3 --max-time 6 -o /dev/null "$TRACE_URL" >/dev/null 2>&1
    fi
}

_probe_direct() {
    curl -fsS --noproxy '*' --connect-timeout 3 --max-time 5 -o /dev/null "$TRACE_URL" >/dev/null 2>&1
}

_restart_svc() {
    case "$WD_INIT" in
        systemd) systemctl restart "${1}.service" >/dev/null 2>&1 || true ;;
        openrc)  rc-service "$1" restart >/dev/null 2>&1 || true ;;
    esac
}

# 动态读取 config.json 的 Clash API 地址与 secret，幂等切换 sbox-warp-auto（先读 .now，不一致才 PUT）
_clash_ensure_target() {
    _ct_target="$1"
    [ -n "$_ct_target" ] && [ -f "$CONF_FILE" ] || return 0
    command -v jq >/dev/null 2>&1 || return 0
    _ct_ctrl=$(jq -r '.experimental.clash_api.external_controller // empty' "$CONF_FILE" 2>/dev/null || true)
    [ -n "$_ct_ctrl" ] || return 0
    case "$_ct_ctrl" in
        :*) _ct_ctrl="127.0.0.1${_ct_ctrl}" ;;
        0.0.0.0:*) _ct_ctrl="127.0.0.1:${_ct_ctrl#0.0.0.0:}" ;;
        \[::\]:*) _ct_ctrl="127.0.0.1:${_ct_ctrl#\[::\]:}" ;;
    esac
    _ct_secret=$(jq -r '.experimental.clash_api.secret // empty' "$CONF_FILE" 2>/dev/null || true)
    if [ -n "$_ct_secret" ]; then
        _ct_resp=$(curl -fsS --connect-timeout 1 --max-time 2 \
            -H "Authorization: Bearer ${_ct_secret}" \
            "http://${_ct_ctrl}/proxies/sbox-warp-auto" 2>/dev/null || true)
    else
        _ct_resp=$(curl -fsS --connect-timeout 1 --max-time 2 \
            "http://${_ct_ctrl}/proxies/sbox-warp-auto" 2>/dev/null || true)
    fi
    [ -n "$_ct_resp" ] || return 0
    _ct_now=$(printf '%s' "$_ct_resp" | jq -r '.now // empty' 2>/dev/null || true)
    [ "$_ct_now" = "$_ct_target" ] && return 0
    if [ -n "$_ct_secret" ]; then
        curl -fsS -X PUT --connect-timeout 1 --max-time 2 \
            -H "Authorization: Bearer ${_ct_secret}" \
            -H "Content-Type: application/json" \
            -d "{\"name\":\"${_ct_target}\"}" \
            "http://${_ct_ctrl}/proxies/sbox-warp-auto" >/dev/null 2>&1 || true
    else
        curl -fsS -X PUT --connect-timeout 1 --max-time 2 \
            -H "Content-Type: application/json" \
            -d "{\"name\":\"${_ct_target}\"}" \
            "http://${_ct_ctrl}/proxies/sbox-warp-auto" >/dev/null 2>&1 || true
    fi
}

_next_cooldown() {
    case "$1" in
        0)    echo 300 ;;
        300)  echo 900 ;;
        *)    echo 1800 ;;
    esac
}

main_fail=0
main_cd=0
main_next_ts=0
bak_cd=0
bak_next_ts=0
tick=0

sleep 15

while true; do
    if [ "$WARP_MODE" != "masque" ] || [ -f "$PAUSE_FLAG" ]; then
        sleep 30
        continue
    fi

    now=$(date +%s 2>/dev/null || echo 0)

    # 1. 主路每 30s 巡检一次（故障 30s 内切备，连败 6 次 = 3 分钟且经防误杀后重启）
    _pin_lane=""
    [ -f "$PIN_FILE" ] && _pin_lane=$(tr -d ' \t\r\n' < "$PIN_FILE" 2>/dev/null || true)
    if _probe_lane "main"; then
        main_fail=0
        main_cd=0
        main_next_ts=0
        if _is_dual_arch; then
            if [ "$_pin_lane" = "sbox-warp-2" ] && _probe_lane "backup"; then
                _clash_ensure_target "sbox-warp-2"
            else
                _clash_ensure_target "sbox-warp-1"
            fi
        fi
    else
        main_fail=$((main_fail + 1))
        bak_ok=0
        if _is_dual_arch && _probe_lane "backup"; then
            bak_ok=1
            # 每轮幂等切备：即便故障期间 sing-box 重启重置 selector，30s 内也会自动补切
            _clash_ensure_target "sbox-warp-2"
        fi
        if [ "$main_fail" -ge 6 ] && [ "$now" -ge "$main_next_ts" ]; then
            net_ok=0
            if [ "$bak_ok" -eq 1 ]; then
                net_ok=1
            elif _probe_direct; then
                net_ok=1
            fi
            if [ "$net_ok" -eq 1 ]; then
                _restart_svc "sbox-usque"
                main_cd=$(_next_cooldown "$main_cd")
                main_next_ts=$((now + main_cd))
            fi
        fi
    fi

    # 2. 备路每 20 轮（约 10 分钟）低频巡检一次（仅双路模式）
    if _is_dual_arch && [ $((tick % 20)) -eq 0 ]; then
        if _probe_lane "backup"; then
            bak_cd=0
            bak_next_ts=0
        else
            # 单次失败不直接重启也不等下一轮 10 分钟：原地间隔 5s 补探 2 次确认
            sleep 5
            if _probe_lane "backup"; then
                bak_cd=0
                bak_next_ts=0
            else
                sleep 5
                if _probe_lane "backup"; then
                    bak_cd=0
                    bak_next_ts=0
                elif [ "$now" -ge "$bak_next_ts" ]; then
                    net_ok=0
                    if _probe_lane "main" || _probe_direct; then
                        net_ok=1
                    fi
                    if [ "$net_ok" -eq 1 ]; then
                        _restart_svc "sbox-usque-backup"
                        bak_cd=$(_next_cooldown "$bak_cd")
                        bak_next_ts=$((now + bak_cd))
                    fi
                fi
            fi
        fi
    fi

    tick=$((tick + 1))
    [ "$tick" -ge 1000000 ] && tick=0
    sleep 30
done
EOF
    chmod +x "$MASQUE_WATCHDOG_BIN"
}

masque_write_watchdog_service() {
    _wd_after="sbox-usque.service"
    masque_is_dual_arch && _wd_after="sbox-usque.service sbox-usque-backup.service"
    case "$INIT" in
        systemd)
            cat > "/etc/systemd/system/${MASQUE_WATCHDOG_SVC}.service" <<EOF
[Unit]
Description=sbox WARP MASQUE anti-hang watchdog
After=network-online.target ${_wd_after}
Wants=network-online.target

[Service]
Type=simple
User=root
ExecStart=${MASQUE_WATCHDOG_BIN}
Restart=always
RestartSec=5
TasksMax=32
Nice=5
OOMScoreAdjust=300
MemoryHigh=12M
MemoryMax=24M
StandardOutput=null
StandardError=null

[Install]
WantedBy=multi-user.target
EOF
            ;;
        openrc)
            cat > "/etc/init.d/${MASQUE_WATCHDOG_SVC}" <<EOF
#!/sbin/openrc-run
name="${MASQUE_WATCHDOG_SVC}"
description="sbox WARP MASQUE anti-hang watchdog"
command="${MASQUE_WATCHDOG_BIN}"
supervisor="supervise-daemon"
respawn_delay=5
respawn_max=0
pidfile="/run/${MASQUE_WATCHDOG_SVC}.pid"
output_log="/dev/null"
error_log="/dev/null"

depend() {
    need net
    after sbox-usque
}
EOF
            chmod +x "/etc/init.d/${MASQUE_WATCHDOG_SVC}"
            ;;
    esac
}

masque_install_services() {
    warp_load_mode_env
    if masque_is_dual_arch; then
        _mq_tier_main=$(masque_calc_mem_tier "dual-main")
        _mq_tier_bak=$(masque_calc_mem_tier "dual-backup")
    else
        _mq_tier_main=$(masque_calc_mem_tier "single")
        _mq_tier_bak=""
    fi

    _mq_exec_main=$(masque_exec_args_for_role "main" "$MASQUE_ARCH" "$MASQUE_PORT_MAIN")
    _mq_exec_bak=""
    masque_is_dual_arch && _mq_exec_bak=$(masque_exec_args_for_role "backup" "$MASQUE_ARCH" "$MASQUE_PORT_BACKUP")

    _mq_pre_main=""
    _mq_pre_bak=""
    if masque_is_tun_arch; then
        masque_write_hook_script || return 1
        _mq_pre_main="/usr/local/bin/sbox warp mq-tun-up 1"
        [ "$MASQUE_ARCH" = "nativetun-dual" ] && _mq_pre_bak="/usr/local/bin/sbox warp mq-tun-up 2"
    fi

    masque_write_watchdog_script || return 1

    case "$INIT" in
        systemd)
            masque_write_one_systemd "sbox-usque" "sbox WARP MASQUE primary (usque)" "$_mq_exec_main" "$_mq_tier_main" "$_mq_pre_main"
            if masque_is_dual_arch; then
                masque_write_one_systemd "sbox-usque-backup" "sbox WARP MASQUE backup (usque)" "$_mq_exec_bak" "$_mq_tier_bak" "$_mq_pre_bak"
                _mq_wants="sbox-usque.service sbox-usque-backup.service"
            else
                if [ -f /etc/systemd/system/sbox-usque-backup.service ]; then
                    systemctl disable --now sbox-usque-backup.service >/dev/null 2>&1 || true
                    rm -f /etc/systemd/system/sbox-usque-backup.service
                fi
                _mq_wants="sbox-usque.service"
            fi
            masque_write_watchdog_service
            mkdir -p /etc/systemd/system/sing-box.service.d || return 1
            cat > /etc/systemd/system/sing-box.service.d/10-sbox-warp.conf <<EOF
[Unit]
Wants=${_mq_wants}
After=${_mq_wants}
EOF
            systemctl daemon-reload
            systemctl enable sbox-usque.service >/dev/null 2>&1 || return 1
            masque_is_dual_arch && { systemctl enable sbox-usque-backup.service >/dev/null 2>&1 || return 1; }
            systemctl enable "${MASQUE_WATCHDOG_SVC}.service" >/dev/null 2>&1 || true
            return 0
            ;;
        openrc)
            _mq_gomem_main=$(printf '%s' "$_mq_tier_main" | cut -d'|' -f1)
            _mq_gogc_main=$(printf '%s' "$_mq_tier_main" | cut -d'|' -f2)
            _mq_sub_main=$(masque_openrc_subargs "main" "$MASQUE_ARCH" "$MASQUE_PORT_MAIN")
            masque_write_one_openrc "sbox-usque" "sbox WARP MASQUE primary (usque)" "$MASQUE_CONF_MAIN" "$_mq_sub_main" "$_mq_gomem_main" "$_mq_gogc_main" "$_mq_pre_main"
            rc-update add sbox-usque default >/dev/null 2>&1 || true
            if masque_is_dual_arch; then
                _mq_gomem_bak=$(printf '%s' "$_mq_tier_bak" | cut -d'|' -f1)
                _mq_gogc_bak=$(printf '%s' "$_mq_tier_bak" | cut -d'|' -f2)
                _mq_sub_bak=$(masque_openrc_subargs "backup" "$MASQUE_ARCH" "$MASQUE_PORT_BACKUP")
                masque_write_one_openrc "sbox-usque-backup" "sbox WARP MASQUE backup (usque)" "$MASQUE_CONF_BACKUP" "$_mq_sub_bak" "$_mq_gomem_bak" "$_mq_gogc_bak" "$_mq_pre_bak"
                rc-update add sbox-usque-backup default >/dev/null 2>&1 || true
            else
                if [ -f /etc/init.d/sbox-usque-backup ]; then
                    rc-service sbox-usque-backup stop >/dev/null 2>&1 || true
                    rc-update del sbox-usque-backup default >/dev/null 2>&1 || true
                    rm -f /etc/init.d/sbox-usque-backup
                fi
            fi
            masque_write_watchdog_service
            rc-update add "$MASQUE_WATCHDOG_SVC" default >/dev/null 2>&1 || true
            return 0
            ;;
        *)
            err "❌ 未检测到 systemd 或 OpenRC，无法托管 MASQUE 后台服务"
            return 1
            ;;
    esac
}

masque_service_action() {
    _mq_act="$1"
    warp_load_mode_env
    case "$INIT" in
        systemd)
            if [ "$_mq_act" = "restart" ] || [ "$_mq_act" = "start" ]; then
                systemctl "$_mq_act" sbox-usque.service || return 1
                if masque_is_dual_arch; then
                    systemctl "$_mq_act" sbox-usque-backup.service || return 1
                fi
                [ -f "/etc/systemd/system/${MASQUE_WATCHDOG_SVC}.service" ] && \
                    systemctl "$_mq_act" "${MASQUE_WATCHDOG_SVC}.service" >/dev/null 2>&1 || true
            else
                systemctl "$_mq_act" "${MASQUE_WATCHDOG_SVC}.service" >/dev/null 2>&1 || true
                systemctl "$_mq_act" sbox-usque.service >/dev/null 2>&1 || true
                systemctl "$_mq_act" sbox-usque-backup.service >/dev/null 2>&1 || true
            fi
            ;;
        openrc)
            if [ "$_mq_act" = "restart" ] || [ "$_mq_act" = "start" ]; then
                rc-service sbox-usque "$_mq_act" || return 1
                if masque_is_dual_arch; then
                    rc-service sbox-usque-backup "$_mq_act" || return 1
                fi
                [ -f "/etc/init.d/${MASQUE_WATCHDOG_SVC}" ] && \
                    rc-service "$MASQUE_WATCHDOG_SVC" "$_mq_act" >/dev/null 2>&1 || true
            else
                [ -f "/etc/init.d/${MASQUE_WATCHDOG_SVC}" ] && rc-service "$MASQUE_WATCHDOG_SVC" "$_mq_act" >/dev/null 2>&1 || true
                rc-service sbox-usque "$_mq_act" >/dev/null 2>&1 || true
                [ -f /etc/init.d/sbox-usque-backup ] && rc-service sbox-usque-backup "$_mq_act" >/dev/null 2>&1 || true
            fi
            ;;
        *) return 1 ;;
    esac
}

masque_stop_services() {
    case "$INIT" in
        systemd)
            systemctl stop "${MASQUE_WATCHDOG_SVC}.service" >/dev/null 2>&1 || true
            systemctl stop sbox-usque.service >/dev/null 2>&1 || true
            systemctl stop sbox-usque-backup.service >/dev/null 2>&1 || true
            ;;
        openrc)
            [ -f "/etc/init.d/${MASQUE_WATCHDOG_SVC}" ] && rc-service "$MASQUE_WATCHDOG_SVC" stop >/dev/null 2>&1 || true
            [ -f /etc/init.d/sbox-usque ] && rc-service sbox-usque stop >/dev/null 2>&1 || true
            [ -f /etc/init.d/sbox-usque-backup ] && rc-service sbox-usque-backup stop >/dev/null 2>&1 || true
            ;;
    esac
}

masque_remove_services() {
    masque_stop_services
    case "$INIT" in
        systemd)
            if [ -f "/etc/systemd/system/${MASQUE_WATCHDOG_SVC}.service" ]; then
                systemctl disable "${MASQUE_WATCHDOG_SVC}.service" >/dev/null 2>&1 || true
                rm -f "/etc/systemd/system/${MASQUE_WATCHDOG_SVC}.service"
            fi
            if [ -f /etc/systemd/system/sbox-usque.service ]; then
                systemctl disable sbox-usque.service >/dev/null 2>&1 || true
                rm -f /etc/systemd/system/sbox-usque.service
            fi
            if [ -f /etc/systemd/system/sbox-usque-backup.service ]; then
                systemctl disable sbox-usque-backup.service >/dev/null 2>&1 || true
                rm -f /etc/systemd/system/sbox-usque-backup.service
            fi
            rm -f /etc/systemd/system/sing-box.service.d/10-sbox-warp.conf
            rmdir /etc/systemd/system/sing-box.service.d 2>/dev/null || true
            systemctl daemon-reload >/dev/null 2>&1 || true
            ;;
        openrc)
            if [ -f "/etc/init.d/${MASQUE_WATCHDOG_SVC}" ]; then
                rc-update del "$MASQUE_WATCHDOG_SVC" default >/dev/null 2>&1 || true
                rm -f "/etc/init.d/${MASQUE_WATCHDOG_SVC}"
            fi
            if [ -f /etc/init.d/sbox-usque ]; then
                rc-update del sbox-usque default >/dev/null 2>&1 || true
                rm -f /etc/init.d/sbox-usque
            fi
            if [ -f /etc/init.d/sbox-usque-backup ]; then
                rc-update del sbox-usque-backup default >/dev/null 2>&1 || true
                rm -f /etc/init.d/sbox-usque-backup
            fi
            ;;
    esac
    rm -f "$MASQUE_WATCHDOG_BIN" "$MASQUE_HOOK_BIN"
    masque_tun_cleanup_all
}

masque_service_state() {
    _mq_svc="$1"
    case "$INIT" in
        systemd)
            if systemctl is-active --quiet "${_mq_svc}.service" 2>/dev/null; then
                printf '运行中'
            else
                printf '未运行'
            fi
            ;;
        openrc)
            if [ -f "/etc/init.d/${_mq_svc}" ] && rc-service "$_mq_svc" status >/dev/null 2>&1; then
                printf '运行中'
            else
                printf '未运行'
            fi
            ;;
        *) printf '未知' ;;
    esac
}

masque_build_singbox_config() {
    _mq_tmp="$1"
    warp_load_mode_env
    if [ ! -f "$WARP_ROUTE_BACKUP" ]; then
        _mq_prev=$(jq -r '.route.final // "direct"' "$CONF_FILE") || return 1
        [ "$_mq_prev" = "sbox-warp-auto" ] && _mq_prev="direct"
        printf '%s\n' "$_mq_prev" > "$WARP_ROUTE_BACKUP" || return 1
        chmod 600 "$WARP_ROUTE_BACKUP" 2>/dev/null || true
    fi
    _mq_ctrl=$(jq -r '.experimental.clash_api.external_controller // empty' "$CONF_FILE" 2>/dev/null || true)
    _mq_secret=$(jq -r '.experimental.clash_api.secret // empty' "$CONF_FILE" 2>/dev/null || true)
    if [ -z "$_mq_ctrl" ]; then
        _mq_ctrl="127.0.0.1:$(warp_pick_local_port)"
        [ -n "$_mq_secret" ] || _mq_secret=$(warp_gen_secret)
    fi

    _mq_mid="${_mq_tmp}.mid.$$"
    if [ "$MASQUE_ARCH" = "nativetun-dual" ]; then
        jq --arg if1 "$MASQUE_TUN_IFACE_MAIN" --arg if2 "$MASQUE_TUN_IFACE_BACKUP" \
           --arg ctrl "$_mq_ctrl" --arg secret "$_mq_secret" '
            .outbounds = ((.outbounds // []) | map(select(
                (.tag // "") != "sbox-warp-auto" and
                (.tag // "") != "sbox-warp-1" and
                (.tag // "") != "sbox-warp-2" and
                (.tag // "") != "sbox-warp-3"
            ))) + [
                {
                    type: "direct",
                    tag: "sbox-warp-1",
                    bind_interface: $if1
                },
                {
                    type: "direct",
                    tag: "sbox-warp-2",
                    bind_interface: $if2
                },
                {
                    type: "selector",
                    tag: "sbox-warp-auto",
                    outbounds: ["sbox-warp-1", "sbox-warp-2"],
                    default: "sbox-warp-1"
                }
            ]
            | .route = (.route // {})
            | .route.final = "sbox-warp-auto"
            | .experimental = (.experimental // {})
            | .experimental.clash_api = ((.experimental.clash_api // {}) + (
                if (.experimental.clash_api.external_controller // "") == "" then
                    { external_controller: $ctrl } + (if $secret != "" then { secret: $secret } else {} end)
                else {} end
            ))
        ' "$CONF_FILE" > "$_mq_mid" || { rm -f "$_mq_mid"; return 1; }
    elif [ "$MASQUE_ARCH" = "nativetun" ]; then
        jq --arg if1 "$MASQUE_TUN_IFACE_MAIN" \
           --arg ctrl "$_mq_ctrl" --arg secret "$_mq_secret" '
            .outbounds = ((.outbounds // []) | map(select(
                (.tag // "") != "sbox-warp-auto" and
                (.tag // "") != "sbox-warp-1" and
                (.tag // "") != "sbox-warp-2" and
                (.tag // "") != "sbox-warp-3"
            ))) + [
                {
                    type: "direct",
                    tag: "sbox-warp-1",
                    bind_interface: $if1
                },
                {
                    type: "urltest",
                    tag: "sbox-warp-auto",
                    outbounds: ["sbox-warp-1"],
                    url: "https://www.cloudflare.com/cdn-cgi/trace",
                    interval: "3m",
                    tolerance: 50,
                    idle_timeout: "30m"
                }
            ]
            | .route = (.route // {})
            | .route.final = "sbox-warp-auto"
            | .experimental = (.experimental // {})
            | .experimental.clash_api = ((.experimental.clash_api // {}) + (
                if (.experimental.clash_api.external_controller // "") == "" then
                    { external_controller: $ctrl } + (if $secret != "" then { secret: $secret } else {} end)
                else {} end
            ))
        ' "$CONF_FILE" > "$_mq_mid" || { rm -f "$_mq_mid"; return 1; }
    elif [ "$MASQUE_ARCH" = "dual" ]; then
        jq --argjson p1 "$MASQUE_PORT_MAIN" --argjson p2 "$MASQUE_PORT_BACKUP" \
           --arg ctrl "$_mq_ctrl" --arg secret "$_mq_secret" '
            .outbounds = ((.outbounds // []) | map(select(
                (.tag // "") != "sbox-warp-auto" and
                (.tag // "") != "sbox-warp-1" and
                (.tag // "") != "sbox-warp-2" and
                (.tag // "") != "sbox-warp-3"
            ))) + [
                {
                    type: "socks",
                    tag: "sbox-warp-1",
                    server: "127.0.0.1",
                    server_port: $p1,
                    version: "5"
                },
                {
                    type: "socks",
                    tag: "sbox-warp-2",
                    server: "127.0.0.1",
                    server_port: $p2,
                    version: "5"
                },
                {
                    type: "selector",
                    tag: "sbox-warp-auto",
                    outbounds: ["sbox-warp-1", "sbox-warp-2"],
                    default: "sbox-warp-1"
                }
            ]
            | .route = (.route // {})
            | .route.final = "sbox-warp-auto"
            | .experimental = (.experimental // {})
            | .experimental.clash_api = ((.experimental.clash_api // {}) + (
                if (.experimental.clash_api.external_controller // "") == "" then
                    { external_controller: $ctrl } + (if $secret != "" then { secret: $secret } else {} end)
                else {} end
            ))
        ' "$CONF_FILE" > "$_mq_mid" || { rm -f "$_mq_mid"; return 1; }
    else
        jq --argjson p1 "$MASQUE_PORT_MAIN" \
           --arg ctrl "$_mq_ctrl" --arg secret "$_mq_secret" '
            .outbounds = ((.outbounds // []) | map(select(
                (.tag // "") != "sbox-warp-auto" and
                (.tag // "") != "sbox-warp-1" and
                (.tag // "") != "sbox-warp-2" and
                (.tag // "") != "sbox-warp-3"
            ))) + [
                {
                    type: "socks",
                    tag: "sbox-warp-1",
                    server: "127.0.0.1",
                    server_port: $p1,
                    version: "5"
                },
                {
                    type: "urltest",
                    tag: "sbox-warp-auto",
                    outbounds: ["sbox-warp-1"],
                    url: "https://www.cloudflare.com/cdn-cgi/trace",
                    interval: "3m",
                    tolerance: 50,
                    idle_timeout: "30m"
                }
            ]
            | .route = (.route // {})
            | .route.final = "sbox-warp-auto"
            | .experimental = (.experimental // {})
            | .experimental.clash_api = ((.experimental.clash_api // {}) + (
                if (.experimental.clash_api.external_controller // "") == "" then
                    { external_controller: $ctrl } + (if $secret != "" then { secret: $secret } else {} end)
                else {} end
            ))
        ' "$CONF_FILE" > "$_mq_mid" || { rm -f "$_mq_mid"; return 1; }
    fi
    if json_reconcile_warp_rules "$_mq_mid" "$_mq_tmp" "$MASQUE_ARCH"; then
        rm -f "$_mq_mid"
        return 0
    fi
    rm -f "$_mq_mid"
    return 1
}

# 输出格式: "<v4_ip>|<v6_ip>|<warp_state>"
masque_probe_port() {
    _mq_p="$1"
    _mq_ptmp=$(mktemp -d "${TMPDIR:-/tmp}/sbox-mq-p.XXXXXX" 2>/dev/null || printf '/tmp/sbox-mq-p.%s' "$$")
    mkdir -p "$_mq_ptmp" 2>/dev/null || true
    case "$_mq_p" in
        ''|*[!0-9]*)
            (curl -fsS --interface "$_mq_p" --connect-timeout 2 --max-time 3 "$MASQUE_TRACE_V4" > "${_mq_ptmp}/v4" 2>/dev/null || true) &
            _mq_p4=$!
            (curl -fsS --interface "$_mq_p" --connect-timeout 2 --max-time 3 "$MASQUE_TRACE_V6" > "${_mq_ptmp}/v6" 2>/dev/null || true) &
            _mq_p6=$!
            ;;
        *)
            (curl -fsS --socks5-hostname "127.0.0.1:${_mq_p}" --connect-timeout 2 --max-time 3 "$MASQUE_TRACE_V4" > "${_mq_ptmp}/v4" 2>/dev/null || true) &
            _mq_p4=$!
            (curl -fsS --socks5-hostname "127.0.0.1:${_mq_p}" --connect-timeout 2 --max-time 3 "$MASQUE_TRACE_V6" > "${_mq_ptmp}/v6" 2>/dev/null || true) &
            _mq_p6=$!
            ;;
    esac
    wait "$_mq_p4" 2>/dev/null || true
    wait "$_mq_p6" 2>/dev/null || true

    _mq_t4=$(cat "${_mq_ptmp}/v4" 2>/dev/null || true)
    _mq_t6=$(cat "${_mq_ptmp}/v6" 2>/dev/null || true)
    rm -rf "$_mq_ptmp"

    _mq_v4=""
    _mq_w4=""
    if [ -n "$_mq_t4" ]; then
        _mq_v4=$(printf '%s\n' "$_mq_t4" | sed -n 's/^ip=//p' | head -n 1)
        _mq_w4=$(printf '%s\n' "$_mq_t4" | sed -n 's/^warp=//p' | head -n 1)
    fi

    _mq_v6=""
    _mq_w6=""
    if [ -n "$_mq_t6" ]; then
        _mq_v6=$(printf '%s\n' "$_mq_t6" | sed -n 's/^ip=//p' | head -n 1)
        _mq_w6=$(printf '%s\n' "$_mq_t6" | sed -n 's/^warp=//p' | head -n 1)
    fi

    _mq_wok="off"
    if [ "$_mq_w4" = "on" ] || [ "$_mq_w4" = "plus" ] || [ "$_mq_w6" = "on" ] || [ "$_mq_w6" = "plus" ]; then
        _mq_wok="on"
    fi
    printf '%s|%s|%s\n' "${_mq_v4:-未获取}" "${_mq_v6:-未获取}" "$_mq_wok"
}

masque_lane_target() {
    if masque_is_tun_arch; then
        masque_tun_iface_for_slot "${1:-main}"
    elif [ "${1:-main}" = "backup" ]; then
        printf '%s\n' "$MASQUE_PORT_BACKUP"
    else
        printf '%s\n' "$MASQUE_PORT_MAIN"
    fi
}

masque_lane_disp() {
    if masque_is_tun_arch; then
        masque_tun_iface_for_slot "${1:-main}"
    elif [ "${1:-main}" = "backup" ]; then
        printf ':%s\n' "$MASQUE_PORT_BACKUP"
    else
        printf ':%s\n' "$MASQUE_PORT_MAIN"
    fi
}

masque_collect_exit_cache() {
    warp_load_mode_env
    _mq_now=$(date +%s)
    _mq_disk_cache="/tmp/.sbox_masque_exit_cache"
    case "$MASQUE_EXIT_CACHE_AT" in ''|*[!0-9]*) MASQUE_EXIT_CACHE_AT=0 ;; esac
    if [ -s "$_mq_disk_cache" ] && [ "$MASQUE_EXIT_CACHE_AT" -ne 0 ] && [ $((_mq_now - MASQUE_EXIT_CACHE_AT)) -lt 120 ] && [ -n "$MASQUE_EXIT_CACHE_MAIN" ]; then
        return 0
    fi
    if [ -s "$_mq_disk_cache" ]; then
        _mq_dc_at=$(sed -n '1p' "$_mq_disk_cache" 2>/dev/null || echo 0)
        _mq_dc_arch=$(sed -n '2p' "$_mq_disk_cache" 2>/dev/null || true)
        case "$_mq_dc_at" in ''|*[!0-9]*) _mq_dc_at=0 ;; esac
        if [ "$_mq_dc_at" -gt 0 ] && [ $((_mq_now - _mq_dc_at)) -lt 120 ] && [ "$_mq_dc_arch" = "$MASQUE_ARCH" ]; then
            MASQUE_EXIT_CACHE_MAIN=$(sed -n '3p' "$_mq_disk_cache" 2>/dev/null || true)
            MASQUE_EXIT_CACHE_BACKUP=$(sed -n '4p' "$_mq_disk_cache" 2>/dev/null || true)
            if [ -n "$MASQUE_EXIT_CACHE_MAIN" ]; then
                MASQUE_EXIT_CACHE_AT="$_mq_dc_at"
                return 0
            fi
        fi
    fi
    _mq_tmpdir=$(mktemp -d "${TMPDIR:-/tmp}/sbox-mq-ip.XXXXXX") || return 1
    if [ "$(masque_service_state sbox-usque)" = "运行中" ]; then
        (masque_probe_port "$(masque_lane_target main)" > "${_mq_tmpdir}/main") &
    else
        printf '未运行|未运行|off\n' > "${_mq_tmpdir}/main"
    fi
    if masque_is_dual_arch; then
        if [ "$(masque_service_state sbox-usque-backup)" = "运行中" ]; then
            (masque_probe_port "$(masque_lane_target backup)" > "${_mq_tmpdir}/bak") &
        else
            printf '未运行|未运行|off\n' > "${_mq_tmpdir}/bak"
        fi
    fi
    wait
    MASQUE_EXIT_CACHE_MAIN=$(cat "${_mq_tmpdir}/main" 2>/dev/null || printf '未获取|未获取|off')
    if masque_is_dual_arch; then
        MASQUE_EXIT_CACHE_BACKUP=$(cat "${_mq_tmpdir}/bak" 2>/dev/null || printf '未获取|未获取|off')
    else
        MASQUE_EXIT_CACHE_BACKUP=""
    fi
    rm -rf "$_mq_tmpdir"
    MASQUE_EXIT_CACHE_AT="$_mq_now"
    {
        printf '%s\n%s\n%s\n%s\n' "$_mq_now" "$MASQUE_ARCH" "$MASQUE_EXIT_CACHE_MAIN" "$MASQUE_EXIT_CACHE_BACKUP"
    } > "$_mq_disk_cache" 2>/dev/null || true
    chmod 600 "$_mq_disk_cache" 2>/dev/null || true
}

masque_sbox_ipv6_exit() {
    masque_collect_exit_cache >/dev/null 2>&1 || return 1
    _mq_v6_1=${MASQUE_EXIT_CACHE_MAIN#*|}
    _mq_v6_1=${_mq_v6_1%%|*}
    if is_public_ipv6 "$_mq_v6_1"; then
        printf '%s\n' "$_mq_v6_1"
        return 0
    fi
    if [ -n "$MASQUE_EXIT_CACHE_BACKUP" ]; then
        _mq_v6_2=${MASQUE_EXIT_CACHE_BACKUP#*|}
        _mq_v6_2=${_mq_v6_2%%|*}
        if is_public_ipv6 "$_mq_v6_2"; then
            printf '%s\n' "$_mq_v6_2"
            return 0
        fi
    fi
    return 1
}

masque_show_channel_summary() {
    warp_load_mode_env
    masque_collect_exit_cache >/dev/null 2>&1 || true
    _mq_default=$(jq -r '.route.final // "direct"' "$CONF_FILE" 2>/dev/null || printf '未知')
    if [ "$_mq_default" = "sbox-warp-auto" ]; then
        printf '  WARP 模式  MASQUE (usque) · %s\n' "$(masque_arch_label "$MASQUE_ARCH")"
        _mq_active=$(warp_query_active_lane 2>/dev/null || true)
        if [ -n "$_mq_active" ]; then
            _mq_pin_note=""
            _mq_pin_val=$(warp_get_pin_lane 2>/dev/null || true)
            [ "$_mq_pin_val" = "sbox-warp-${_mq_active}" ] && _mq_pin_note=" ${C_Y}(已锁定)${C_N}"
            printf '  当前胜出  %b[%s]%b sbox-warp-%s%b\n' "$C_G" "$_mq_active" "$C_N" "$_mq_active" "$_mq_pin_note"
        fi
    elif warp_is_paused; then
        printf '  WARP 模式  MASQUE (usque 已暂停，当前出站: %s)\n' "$_mq_default"
    else
        printf '  WARP 模式  MASQUE (usque，当前出站: %s)\n' "$_mq_default"
    fi

    if masque_is_dual_arch; then
        _mq_mg=$(masque_read_svc_mem_gc "sbox-usque" "$(masque_calc_mem_tier "dual-main")")
        _mq_bg=$(masque_read_svc_mem_gc "sbox-usque-backup" "$(masque_calc_mem_tier "dual-backup")")
        printf '  %b内存配额%b  主路 %b%s%b %b(GOGC=%s)%b  %b|%b  备路 %b%s%b %b(GOGC=%s)%b\n' \
            "$C_D" "$C_N" "$C_G" "${_mq_mg%%|*}" "$C_N" "$C_D" "${_mq_mg##*|}" "$C_N" \
            "$C_L" "$C_N" "$C_Y" "${_mq_bg%%|*}" "$C_N" "$C_D" "${_mq_bg##*|}" "$C_N"
    else
        _mq_mg=$(masque_read_svc_mem_gc "sbox-usque" "$(masque_calc_mem_tier "single")")
        printf '  %b内存配额%b  单路 %b%s%b %b(GOGC=%s)%b\n' \
            "$C_D" "$C_N" "$C_G" "${_mq_mg%%|*}" "$C_N" "$C_D" "${_mq_mg##*|}" "$C_N"
    fi

    _mq_delay1=""
    _mq_delay2=""
    if command -v warp_query_outbound_delay >/dev/null 2>&1; then
        if masque_is_dual_arch; then
            _mq_dtmp=$(mktemp -d "${TMPDIR:-/tmp}/sbox-mq-d.XXXXXX" 2>/dev/null || printf '/tmp/sbox-mq-d.%s' "$$")
            mkdir -p "$_mq_dtmp" 2>/dev/null || true
            (warp_query_outbound_delay "sbox-warp-1" > "${_mq_dtmp}/d1" 2>/dev/null || true) &
            _mq_dp1=$!
            (warp_query_outbound_delay "sbox-warp-2" > "${_mq_dtmp}/d2" 2>/dev/null || true) &
            _mq_dp2=$!
            wait "$_mq_dp1" 2>/dev/null || true
            wait "$_mq_dp2" 2>/dev/null || true
            _mq_delay1=$(cat "${_mq_dtmp}/d1" 2>/dev/null || true)
            _mq_delay2=$(cat "${_mq_dtmp}/d2" 2>/dev/null || true)
            rm -rf "$_mq_dtmp"
        else
            _mq_delay1=$(warp_query_outbound_delay "sbox-warp-1" 2>/dev/null || true)
        fi
    fi

    _mq_st1=$(masque_service_state "sbox-usque")
    if [ "$_mq_st1" = "运行中" ]; then
        _mq_badge1="${C_G}● 运行中${C_N}"
    else
        _mq_badge1="${C_R}○ ${_mq_st1}${C_N}"
    fi
    _mq_v4_1=${MASQUE_EXIT_CACHE_MAIN%%|*}
    _mq_r_1=${MASQUE_EXIT_CACHE_MAIN#*|}
    _mq_v6_1=${_mq_r_1%%|*}
    _mq_lat1=""
    [ -n "$_mq_delay1" ] && _mq_lat1=" ${C_D}(${_mq_delay1}ms)${C_N}"
    printf '  %b[主路]%b %-7s (%b) %bIPv4%b %b%-15s%b %bIPv6%b %b%s%b%b\n' \
        "$C_G" "$C_N" "$(masque_lane_disp main)" "$_mq_badge1" "$C_D" "$C_N" "$C_W" "${_mq_v4_1:-未获取}" "$C_N" "$C_D" "$C_N" "$C_W" "${_mq_v6_1:-未获取}" "$C_N" "$_mq_lat1"
    if masque_is_dual_arch; then
        _mq_st2=$(masque_service_state "sbox-usque-backup")
        if [ "$_mq_st2" = "运行中" ]; then
            _mq_badge2="${C_Y}◎ 热备${C_N}"
        else
            _mq_badge2="${C_R}○ ${_mq_st2}${C_N}"
        fi
        _mq_v4_2=${MASQUE_EXIT_CACHE_BACKUP%%|*}
        _mq_r_2=${MASQUE_EXIT_CACHE_BACKUP#*|}
        _mq_v6_2=${_mq_r_2%%|*}
        _mq_lat2=""
        [ -n "$_mq_delay2" ] && _mq_lat2=" ${C_D}(${_mq_delay2}ms)${C_N}"
        printf '  %b[备路]%b %-7s (%b) %bIPv4%b %b%-15s%b %bIPv6%b %b%s%b%b\n' \
            "$C_Y" "$C_N" "$(masque_lane_disp backup)" "$_mq_badge2" "$C_D" "$C_N" "$C_W" "${_mq_v4_2:-未获取}" "$C_N" "$C_D" "$C_N" "$C_W" "${_mq_v6_2:-未获取}" "$C_N" "$_mq_lat2"
    fi
    if ! masque_is_tun_arch && masque_supports_nativetun >/dev/null 2>&1; then
        printf '  %b优化提示%b  检测到 TUN 就绪，可在 WARP 菜单 [6] 高级设置 -> [1] 切往高性能 nativetun-dual\n' "$C_Y" "$C_N"
    fi
}

masque_wait_tunnel_ready() {
    _mq_wt_p="$1"
    _mq_wt_mode="${2:-any}"
    _mq_wt_try=0
    while [ "$_mq_wt_try" -lt 5 ]; do
        _mq_wt_res=$(masque_probe_port "$_mq_wt_p")
        _mq_wt_v4="${_mq_wt_res%%|*}"
        _mq_wt_rest="${_mq_wt_res#*|}"
        _mq_wt_v6="${_mq_wt_rest%%|*}"
        _mq_wt_wok="${_mq_wt_rest#*|}"
        if [ "$_mq_wt_wok" = "on" ]; then
            case "$_mq_wt_mode" in
                v4)
                    if [ -n "$_mq_wt_v4" ] && [ "$_mq_wt_v4" != "未获取" ]; then
                        return 0
                    fi
                    ;;
                v6)
                    if [ -n "$_mq_wt_v6" ] && [ "$_mq_wt_v6" != "未获取" ]; then
                        return 0
                    fi
                    ;;
                *)
                    if { [ -n "$_mq_wt_v4" ] && [ "$_mq_wt_v4" != "未获取" ]; } || \
                       { [ -n "$_mq_wt_v6" ] && [ "$_mq_wt_v6" != "未获取" ]; }; then
                        return 0
                    fi
                    ;;
            esac
        fi
        sleep 2
        _mq_wt_try=$((_mq_wt_try + 1))
    done
    return 1
}

masque_verify_port_ready() {
    _mq_vp_p="$1"
    _mq_vp_try=0
    while [ "$_mq_vp_try" -lt 4 ]; do
        _mq_vp_res=$(masque_probe_port "$_mq_vp_p")
        _mq_vp_wok="${_mq_vp_res##*|}"
        if [ "$_mq_vp_wok" = "on" ]; then
            return 0
        fi
        sleep 2
        _mq_vp_try=$((_mq_vp_try + 1))
    done
    return 1
}

masque_stop_legacy_wg() {
    if [ -f /etc/systemd/system/sbox-warp-keepalive.service ] || [ -f /etc/init.d/sbox-warp-keepalive ]; then
        info "🔄 正在停用旧内核态 WireGuard WARP 服务与接口..."
        warp_stop_service >/dev/null 2>&1 || true
        warp_remove_service >/dev/null 2>&1 || true
        warp_cleanup_interfaces >/dev/null 2>&1 || true
    fi
}

masque_install_body() {
    _mq_target_arch="${1:-}"
    _mq_allow_fallback="${2:-1}"
    warp_load_mode_env
    if [ -n "$_mq_target_arch" ]; then
        MASQUE_ARCH="$_mq_target_arch"
    elif [ "$WARP_MODE" != "masque" ]; then
        if masque_supports_nativetun >/dev/null 2>&1; then
            MASQUE_ARCH="nativetun-dual"
        else
            MASQUE_ARCH="dual"
        fi
    fi

    [ -f "$CONF_FILE" ] || { err "❌ 未找到 sing-box 配置文件: $CONF_FILE"; return 1; }
    masque_ensure_deps || return 1
    masque_ensure_bin || return 1
    masque_tune_udp_buf

    if masque_is_tun_arch && ! masque_supports_nativetun >/dev/null 2>&1; then
        _mq_fb="dual"
        [ "$MASQUE_ARCH" = "nativetun" ] && _mq_fb="l4-socks"
        warn "⚠️ 当前宿主机不支持 /dev/net/tun、iproute2 或 ip rule 策略路由，自动降级为 ${_mq_fb} 架构"
        MASQUE_ARCH="$_mq_fb"
    fi

    if [ "$MASQUE_ARCH" = "nativetun-dual" ] && [ "${MASQUE_TUN_BAK_PROTO:-h3}" = "http2" ] && ! masque_has_ipv4_default_route; then
        warn "⚠️ 检测到纯 IPv6 宿主机（无 IPv4 默认路由），备路不支持 --http2，已自动回退为双 H3"
        MASQUE_TUN_BAK_PROTO="h3"
    fi

    masque_ensure_configs "$MASQUE_ARCH" || return 1

    # 若原端口未被我方服务占用则复用，否则分配新端口（仅 socks 架构需要）
    if ! masque_is_tun_arch; then
        if [ -z "$MASQUE_PORT_MAIN" ] || { [ "$(masque_service_state sbox-usque)" != "运行中" ] && masque_port_in_use "$MASQUE_PORT_MAIN"; }; then
            MASQUE_PORT_MAIN=$(masque_pick_port "$MASQUE_BASE_PORT" 0)
        fi
        if [ "$MASQUE_ARCH" = "dual" ]; then
            if [ -z "$MASQUE_PORT_BACKUP" ] || [ "$MASQUE_PORT_BACKUP" = "$MASQUE_PORT_MAIN" ] || \
               { [ "$(masque_service_state sbox-usque-backup)" != "运行中" ] && masque_port_in_use "$MASQUE_PORT_BACKUP"; }; then
                MASQUE_PORT_BACKUP=$(masque_pick_port $((MASQUE_PORT_MAIN + 1)) "$MASQUE_PORT_MAIN")
            fi
        fi
    fi

    WARP_MODE="masque"
    warp_save_mode_env || return 1

    masque_stop_legacy_wg
    masque_stop_services
    masque_tun_cleanup_all

    if ! masque_install_services; then
        err "❌ 安装 MASQUE 系统服务失败"
        return 1
    fi
    if ! masque_service_action start; then
        err "❌ 启动 usque 服务失败"
        masque_stop_services
        if masque_is_tun_arch && [ "$_mq_allow_fallback" = "1" ]; then
            _mq_fb="dual"
            [ "$MASQUE_ARCH" = "nativetun" ] && _mq_fb="l4-socks"
            warn "⚠️ nativetun 启动或建卡失败，正在自动回滚并降级为 ${_mq_fb}..."
            masque_tun_cleanup_all
            masque_install_body "$_mq_fb" "0"
            return $?
        fi
        return 1
    fi

    info "🔍 正在验证 MASQUE 隧道出口连通性..."
    _mq_main_tgt=$(masque_lane_target main)
    if ! masque_verify_port_ready "$_mq_main_tgt"; then
        err "❌ 主路 ($(masque_lane_disp main)) 未能通过 WARP 出口验证"
        masque_stop_services
        if masque_is_tun_arch && [ "$_mq_allow_fallback" = "1" ]; then
            _mq_fb="dual"
            [ "$MASQUE_ARCH" = "nativetun" ] && _mq_fb="l4-socks"
            warn "⚠️ nativetun 隧道验证未通过，正在自动回滚并降级为 ${_mq_fb}..."
            masque_tun_cleanup_all
            masque_install_body "$_mq_fb" "0"
            return $?
        fi
        if [ "$MASQUE_ARCH" != "socks-http2" ]; then
            warn "💡 若宿主机同时封禁了 UDP 443，可尝试切换为「单路 socks --http2 (TCP 443)」"
        fi
        return 1
    fi
    if masque_is_dual_arch; then
        if ! masque_verify_port_ready "$(masque_lane_target backup)"; then
            warn "⚠️ 备路 ($(masque_lane_disp backup)) 暂未就绪，请稍后在状态面板复查"
        fi
    fi

    _mq_tmp="${CONF_DIR}/config.masque.new.$$"
    if ! masque_build_singbox_config "$_mq_tmp"; then
        rm -f "$_mq_tmp"
        err "❌ 生成 sing-box MASQUE 出站配置失败"
        return 1
    fi
    if ! "$CORE_BIN" check -c "$_mq_tmp"; then
        rm -f "$_mq_tmp"
        err "❌ sing-box 配置校验失败，原配置未更改"
        return 1
    fi
    if ! warp_commit_config "$_mq_tmp"; then
        err "❌ 应用 sing-box 配置失败，已回滚"
        return 1
    fi

    rm -f "$WARP_PAUSE_FLAG" "$WARP_PIN_FILE"
    command -v yt_guard_on_mode_switch >/dev/null 2>&1 && yt_guard_on_mode_switch "masque"
    info "✅ WARP MASQUE (${MASQUE_ARCH}) 已接入 sing-box (tag: sbox-warp-auto)"
}

masque_install() (
    _mq_arch_arg="${1:-}"
    warp_lock || exit 1
    trap 'warp_unlock' EXIT
    trap 'warp_unlock; exit 1' HUP INT TERM
    masque_install_body "$_mq_arch_arg"
)

masque_read_svc_mem_gc() {
    _mq_svc="$1"
    _mq_fallback="$2"
    _mq_f_gomem=$(printf '%s' "$_mq_fallback" | cut -d'|' -f1)
    _mq_f_gogc=$(printf '%s' "$_mq_fallback" | cut -d'|' -f2)
    _mq_r_gomem=""
    _mq_r_gogc=""
    if [ -f "/etc/systemd/system/${_mq_svc}.service" ]; then
        _mq_r_gomem=$(sed -n 's/^Environment="GOMEMLIMIT=\([^"]*\)"/\1/p' "/etc/systemd/system/${_mq_svc}.service" 2>/dev/null | head -n1)
        _mq_r_gogc=$(sed -n 's/^Environment="GOGC=\([^"]*\)"/\1/p' "/etc/systemd/system/${_mq_svc}.service" 2>/dev/null | head -n1)
    elif [ -f "/etc/init.d/${_mq_svc}" ]; then
        _mq_r_gomem=$(sed -n 's/^export GOMEMLIMIT="\([^"]*\)"/\1/p' "/etc/init.d/${_mq_svc}" 2>/dev/null | head -n1)
        _mq_r_gogc=$(sed -n 's/^export GOGC="\([^"]*\)"/\1/p' "/etc/init.d/${_mq_svc}" 2>/dev/null | head -n1)
    fi
    printf '%s|%s\n' "${_mq_r_gomem:-$_mq_f_gomem}" "${_mq_r_gogc:-$_mq_f_gogc}"
}

masque_status() {
    warp_load_mode_env
    menu_title "WARP MASQUE (usque) 状态"
    printf '  运行架构  %s\n' "$(masque_arch_label "$MASQUE_ARCH")"
    _mq_mem=$(masque_total_mem_mib)
    printf '  内存检测  %s MiB\n' "$_mq_mem"

    if masque_is_dual_arch; then
        _mq_mg=$(masque_read_svc_mem_gc "sbox-usque" "$(masque_calc_mem_tier "dual-main")")
        _mq_bg=$(masque_read_svc_mem_gc "sbox-usque-backup" "$(masque_calc_mem_tier "dual-backup")")
        printf '  %b内存配额%b  主路 %b%s%b %b(GOGC=%s)%b  %b|%b  备路 %b%s%b %b(GOGC=%s)%b\n' \
            "$C_D" "$C_N" "$C_G" "${_mq_mg%%|*}" "$C_N" "$C_D" "${_mq_mg##*|}" "$C_N" \
            "$C_L" "$C_N" "$C_Y" "${_mq_bg%%|*}" "$C_N" "$C_D" "${_mq_bg##*|}" "$C_N"
    else
        _mq_mg=$(masque_read_svc_mem_gc "sbox-usque" "$(masque_calc_mem_tier "single")")
        printf '  %b内存配额%b  单路 %b%s%b %b(GOGC=%s)%b\n' \
            "$C_D" "$C_N" "$C_G" "${_mq_mg%%|*}" "$C_N" "$C_D" "${_mq_mg##*|}" "$C_N"
    fi

    _mq_st1=$(masque_service_state "sbox-usque")
    _mq_p1=$(masque_probe_port "$(masque_lane_target main)")
    _mq_v4_1=${_mq_p1%%|*}
    _mq_rest_1=${_mq_p1#*|}
    _mq_v6_1=${_mq_rest_1%%|*}
    _mq_w_1=${_mq_rest_1##*|}
    printf '  [主路]    %-15s | 服务: %s | warp=%s | IPv4: %s | IPv6: %s\n' \
        "$(masque_lane_disp main)" "$_mq_st1" "$_mq_w_1" "$_mq_v4_1" "$_mq_v6_1"

    if masque_is_dual_arch; then
        _mq_st2=$(masque_service_state "sbox-usque-backup")
        _mq_p2=$(masque_probe_port "$(masque_lane_target backup)")
        _mq_v4_2=${_mq_p2%%|*}
        _mq_rest_2=${_mq_p2#*|}
        _mq_v6_2=${_mq_rest_2%%|*}
        _mq_w_2=${_mq_rest_2##*|}
        printf '  [备路]    %-15s | 服务: %s | warp=%s | IPv4: %s | IPv6: %s\n' \
            "$(masque_lane_disp backup)" "$_mq_st2" "$_mq_w_2" "$_mq_v4_2" "$_mq_v6_2"
    fi
}

masque_restart_one_svc() {
    _mq_svc="$1"
    case "$INIT" in
        systemd) systemctl restart "${_mq_svc}.service" ;;
        openrc)  rc-service "$_mq_svc" restart ;;
        *) return 1 ;;
    esac
}

masque_refresh_one_nolock() {
    _mq_role="$1"
    _mq_keep_backup="${2:-0}"
    _mq_mode="${3:-any}"
    _mq_max_tries="${4:-1}"
    case "$_mq_max_tries" in ''|*[!0-9]*|0) _mq_max_tries=1 ;; esac
    [ "$_mq_max_tries" -gt 10 ] && _mq_max_tries=10
    warp_load_mode_env
    _mq_did_failover=0
    _mq_pin_val=$(warp_get_pin_lane 2>/dev/null || true)
    if [ "$_mq_role" = "backup" ]; then
        _mq_svc="sbox-usque-backup"
        _mq_port=$(masque_lane_target backup)
        _mq_lbl="备路($(masque_lane_disp backup))"
    else
        _mq_svc="sbox-usque"
        _mq_port=$(masque_lane_target main)
        _mq_lbl="主路($(masque_lane_disp main))"
        if masque_is_dual_arch && [ "$(masque_service_state sbox-usque-backup)" = "运行中" ] && command -v warp_clash_api_select >/dev/null 2>&1; then
            warp_clash_api_select "sbox-warp-auto" "sbox-warp-2" >/dev/null 2>&1 && _mq_did_failover=1 || true
        fi
    fi

    _mq_old_res=$(masque_probe_port "$_mq_port")
    _mq_old_v4=${_mq_old_res%%|*}
    _mq_old_rest=${_mq_old_res#*|}
    _mq_old_v6=${_mq_old_rest%%|*}
    [ "$_mq_old_v4" = "未获取" ] && _mq_old_v4=""
    [ "$_mq_old_v6" = "未获取" ] && _mq_old_v6=""

    _mq_rf_try=1
    _mq_new_v4=""
    _mq_new_v6=""
    _mq_changed=0
    _mq_ready=0
    while [ "$_mq_rf_try" -le "$_mq_max_tries" ]; do
        _mq_ready=0
        [ "$_mq_rf_try" -le 1 ] || sleep 2
        if [ "$_mq_max_tries" -gt 1 ]; then
            info "🔄 正在第 ${_mq_rf_try}/${_mq_max_tries} 次重启 MASQUE ${_mq_lbl} 服务以更换出口 IP（不重注册）..."
        else
            info "🔄 正在重启 MASQUE ${_mq_lbl} 服务以更换出口 IP（保留原账号）..."
        fi
        if ! masque_restart_one_svc "$_mq_svc"; then
            err "❌ 重启 ${_mq_svc} 失败"
            _mq_rf_try=$((_mq_rf_try + 1))
            continue
        fi
        if ! masque_wait_tunnel_ready "$_mq_port" "$_mq_mode"; then
            warn "⚠️ MASQUE ${_mq_lbl} 隧道就绪探测超时，请检查服务状态"
            _mq_rf_try=$((_mq_rf_try + 1))
            continue
        fi
        _mq_ready=1
        rm -f /tmp/.sbox_masque_exit_cache 2>/dev/null || true
        _mq_new_res=$(masque_probe_port "$_mq_port")
        _mq_new_v4=${_mq_new_res%%|*}
        _mq_new_rest=${_mq_new_res#*|}
        _mq_new_v6=${_mq_new_rest%%|*}
        [ "$_mq_new_v4" = "未获取" ] && _mq_new_v4=""
        [ "$_mq_new_v6" = "未获取" ] && _mq_new_v6=""

        case "$_mq_mode" in
            v4)
                if [ -n "$_mq_new_v4" ] && { [ -z "$_mq_old_v4" ] || [ "$_mq_new_v4" != "$_mq_old_v4" ]; }; then
                    _mq_changed=1
                    break
                fi
                if [ "$_mq_rf_try" -lt "$_mq_max_tries" ]; then
                    warn "⚠️ ${_mq_lbl} 第 ${_mq_rf_try}/${_mq_max_tries} 次重启后 IPv4 仍为 ${_mq_new_v4:-未知}，继续重试..."
                fi
                ;;
            v6)
                if [ -n "$_mq_new_v6" ] && { [ -z "$_mq_old_v6" ] || [ "$_mq_new_v6" != "$_mq_old_v6" ]; }; then
                    _mq_changed=1
                    break
                fi
                if [ "$_mq_rf_try" -lt "$_mq_max_tries" ]; then
                    warn "⚠️ ${_mq_lbl} 第 ${_mq_rf_try}/${_mq_max_tries} 次重启后 IPv6 仍为 ${_mq_new_v6:-未知}，继续重试..."
                fi
                ;;
            *)
                _mq_changed=1
                break
                ;;
        esac
        _mq_rf_try=$((_mq_rf_try + 1))
    done

    if [ "$_mq_role" != "backup" ] && [ "$_mq_did_failover" = "1" ] && [ "$_mq_keep_backup" != "1" ] && [ "$_mq_pin_val" != "sbox-warp-2" ]; then
        warp_clash_api_select "sbox-warp-auto" "sbox-warp-1" >/dev/null 2>&1 || true
    fi

    if [ "$_mq_ready" != "1" ]; then
        return 1
    fi
    warp_log "MASQUE ${_mq_lbl} 重启刷新完成 (IPv4: ${_mq_old_v4:-未知} -> ${_mq_new_v4:-未知} | IPv6: ${_mq_old_v6:-未知} -> ${_mq_new_v6:-未知})"
    if [ "$_mq_changed" = "1" ]; then
        info "✅ MASQUE ${_mq_lbl} 已就绪: IPv4 ${_mq_old_v4:-未知} -> ${_mq_new_v4:-未知} | IPv6 ${_mq_old_v6:-未知} -> ${_mq_new_v6:-未知}"
        return 0
    fi
    if [ "$_mq_mode" = "v4" ]; then
        warn "⚠️ MASQUE ${_mq_lbl} 重启 ${_mq_max_tries} 次后 IPv4 仍为 ${_mq_new_v4:-未知}（IPv6: ${_mq_old_v6:-未知} -> ${_mq_new_v6:-未知}）"
        warn "   提示：Cloudflare 同 PoP 共享 NAT 常见固定 IPv4，可改选「单路重注册」或「切换到另一路出口」。"
    else
        warn "⚠️ MASQUE ${_mq_lbl} 重启 ${_mq_max_tries} 次后 IPv6 仍为 ${_mq_new_v6:-未知}（IPv4: ${_mq_old_v4:-未知} -> ${_mq_new_v4:-未知}）"
    fi
    return 1
}

masque_refresh_ips() (
    warp_lock || exit 1
    trap 'warp_unlock' EXIT
    trap 'warp_unlock; exit 1' HUP INT TERM
    warp_load_mode_env
    if warp_is_paused; then
        warn "⚠️ MASQUE 当前处于暂停状态，请先恢复后再刷新 IP"
        exit 1
    fi
    _mq_target="${1:-all}"
    _mq_mode="${2:-any}"
    _mq_tries="${3:-3}"
    case "$_mq_mode" in
        any|v4|v6) ;;
        *) err "用法: sbox warp refresh [all|1|2] [any|v4|v6] [次数]"; exit 2 ;;
    esac
    if [ "$_mq_mode" = "any" ]; then
        _mq_tries=1
    else
        case "$_mq_tries" in
            ''|*[!0-9]*|0)
                err "❌ 尝试次数必须为正整数"
                exit 2
                ;;
        esac
        if [ "$_mq_tries" -gt 10 ]; then
            warn "⚠️ 尝试次数上限为 10，已自动调整为 10"
            _mq_tries=10
        fi
    fi
    case "$_mq_target" in
        1|main)
            masque_refresh_one_nolock "main" 0 "$_mq_mode" "$_mq_tries" || exit 1
            ;;
        2|backup)
            masque_is_dual_arch || { err "❌ 当前非双路模式，无备路可刷新"; exit 1; }
            masque_refresh_one_nolock "backup" 0 "$_mq_mode" "$_mq_tries" || exit 1
            ;;
        ""|all)
            # 先备后主无感滚动重启，确保切换期间至少一路在线
            if masque_is_dual_arch; then
                masque_refresh_one_nolock "backup" 0 "$_mq_mode" "$_mq_tries" || true
            fi
            masque_refresh_one_nolock "main" 0 "$_mq_mode" "$_mq_tries" || exit 1
            ;;
        *)
            err "用法: sbox warp refresh [all|1|2] [any|v4|v6] [次数]"
            exit 2
            ;;
    esac
)

masque_reregister_one_nolock() {
    _mq_role="$1"
    _mq_max_tries="${2:-3}"
    _mq_mode="${3:-v4}"
    case "$_mq_max_tries" in ''|*[!0-9]*|0) _mq_max_tries=1 ;; esac
    [ "$_mq_max_tries" -gt 10 ] && _mq_max_tries=10
    warp_load_mode_env
    masque_ensure_bin || return 1

    _mq_did_failover=0
    _mq_pin_val=$(warp_get_pin_lane 2>/dev/null || true)
    if [ "$_mq_role" = "backup" ]; then
        _mq_conf="$MASQUE_CONF_BACKUP"
        _mq_svc="sbox-usque-backup"
        _mq_port=$(masque_lane_target backup)
        _mq_lbl="备路($(masque_lane_disp backup))"
    else
        _mq_conf="$MASQUE_CONF_MAIN"
        _mq_svc="sbox-usque"
        _mq_port=$(masque_lane_target main)
        _mq_lbl="主路($(masque_lane_disp main))"
        if ! warp_is_paused && masque_is_dual_arch && [ "$(masque_service_state sbox-usque-backup)" = "运行中" ] && command -v warp_clash_api_select >/dev/null 2>&1; then
            warp_clash_api_select "sbox-warp-auto" "sbox-warp-2" >/dev/null 2>&1 && _mq_did_failover=1 || true
        fi
    fi

    _mq_bak=""
    if [ -s "$_mq_conf" ]; then
        _mq_bak="${_mq_conf}.bak.$$"
        cp -f "$_mq_conf" "$_mq_bak" 2>/dev/null || _mq_bak=""
        [ -n "$_mq_bak" ] && chmod 600 "$_mq_bak" 2>/dev/null || true
    fi

    _mq_old_v4=""
    _mq_old_v6=""
    if ! warp_is_paused; then
        _mq_old_res=$(masque_probe_port "$_mq_port")
        _mq_old_v4=${_mq_old_res%%|*}
        _mq_old_rest=${_mq_old_res#*|}
        _mq_old_v6=${_mq_old_rest%%|*}
        [ "$_mq_old_v4" = "未获取" ] && _mq_old_v4=""
        [ "$_mq_old_v6" = "未获取" ] && _mq_old_v6=""
    fi

    _mq_rr_try=1
    _mq_new_v4=""
    _mq_new_v6=""
    _mq_last_good_v4="$_mq_old_v4"
    _mq_last_good_v6="$_mq_old_v6"
    _mq_ok=0
    _mq_changed=0
    while [ "$_mq_rr_try" -le "$_mq_max_tries" ]; do
        [ "$_mq_rr_try" -le 1 ] || sleep 2
        info "📝 MASQUE ${_mq_lbl} 正在进行第 ${_mq_rr_try}/${_mq_max_tries} 次重注册..."
        if ! masque_register_config "$_mq_conf"; then
            _mq_rr_try=$((_mq_rr_try + 1))
            continue
        fi
        if warp_is_paused; then
            _mq_ok=1
            _mq_changed=1
            break
        fi
        if ! masque_restart_one_svc "$_mq_svc" || ! masque_wait_tunnel_ready "$_mq_port" "$_mq_mode"; then
            warn "⚠️ ${_mq_lbl} 第 ${_mq_rr_try} 次重注册后隧道未就绪"
            if [ -n "$_mq_bak" ] && [ -s "$_mq_bak" ]; then
                cp -f "$_mq_bak" "$_mq_conf" && chmod 600 "$_mq_conf" 2>/dev/null || true
                masque_restart_one_svc "$_mq_svc" >/dev/null 2>&1 || true
                masque_wait_tunnel_ready "$_mq_port" "any" >/dev/null 2>&1 || true
                warn "↩️ 已自动回滚为上一份可用账号"
            fi
            _mq_rr_try=$((_mq_rr_try + 1))
            continue
        fi
        _mq_ok=1
        rm -f /tmp/.sbox_masque_exit_cache 2>/dev/null || true
        _mq_new_res=$(masque_probe_port "$_mq_port")
        _mq_new_v4=${_mq_new_res%%|*}
        _mq_new_rest=${_mq_new_res#*|}
        _mq_new_v6=${_mq_new_rest%%|*}
        [ "$_mq_new_v4" = "未获取" ] && _mq_new_v4=""
        [ "$_mq_new_v6" = "未获取" ] && _mq_new_v6=""
        _mq_last_good_v4="$_mq_new_v4"
        _mq_last_good_v6="$_mq_new_v6"
        if [ -n "$_mq_bak" ]; then
            cp -f "$_mq_conf" "$_mq_bak" 2>/dev/null && chmod 600 "$_mq_bak" 2>/dev/null || true
        fi

        case "$_mq_mode" in
            v4)
                if [ -n "$_mq_new_v4" ] && { [ -z "$_mq_old_v4" ] || [ "$_mq_new_v4" != "$_mq_old_v4" ]; }; then
                    _mq_changed=1
                    break
                fi
                if [ "$_mq_rr_try" -lt "$_mq_max_tries" ]; then
                    warn "⚠️ ${_mq_lbl} 第 ${_mq_rr_try}/${_mq_max_tries} 次重注册后 IPv4 仍为 ${_mq_new_v4:-未知}，继续重试..."
                fi
                ;;
            v6)
                if [ -n "$_mq_new_v6" ] && { [ -z "$_mq_old_v6" ] || [ "$_mq_new_v6" != "$_mq_old_v6" ]; }; then
                    _mq_changed=1
                    break
                fi
                if [ "$_mq_rr_try" -lt "$_mq_max_tries" ]; then
                    warn "⚠️ ${_mq_lbl} 第 ${_mq_rr_try}/${_mq_max_tries} 次重注册后 IPv6 仍为 ${_mq_new_v6:-未知}，继续重试..."
                fi
                ;;
            *)
                _mq_changed=1
                break
                ;;
        esac
        _mq_rr_try=$((_mq_rr_try + 1))
    done

    [ -n "$_mq_bak" ] && rm -f "$_mq_bak"
    if [ "$_mq_role" != "backup" ] && [ "$_mq_did_failover" = "1" ] && [ "$_mq_pin_val" != "sbox-warp-2" ]; then
        warp_clash_api_select "sbox-warp-auto" "sbox-warp-1" >/dev/null 2>&1 || true
    fi

    if warp_is_paused; then
        [ "$_mq_ok" = "1" ] && { info "✅ ${_mq_lbl} 新账号已保存（当前处于暂停状态，恢复后生效）"; return 0; }
        err "❌ ${_mq_lbl} 重注册失败，已保留原配置"
        return 1
    fi
    if [ "$_mq_ok" != "1" ]; then
        err "❌ ${_mq_lbl} 重注册未成功，已尽力保留原账号"
        return 1
    fi
    warp_log "MASQUE ${_mq_lbl} 重注册完成 (IPv4: ${_mq_old_v4:-未知} -> ${_mq_last_good_v4:-未知} | IPv6: ${_mq_old_v6:-未知} -> ${_mq_last_good_v6:-未知})"
    if [ "$_mq_changed" = "1" ]; then
        info "✅ ${_mq_lbl} 重注册生效: IPv4 ${_mq_old_v4:-未知} -> ${_mq_last_good_v4:-未知} | IPv6 ${_mq_old_v6:-未知} -> ${_mq_last_good_v6:-未知}"
        return 0
    fi
    warn "⚠️ ${_mq_lbl} 重注册 ${_mq_max_tries} 次后目标 IP 未变化（当前 IPv4: ${_mq_last_good_v4:-未知} | IPv6: ${_mq_last_good_v6:-未知}），Cloudflare 同 PoP 共享 NAT 常见。"
    return 1
}

masque_reregister() (
    warp_lock || exit 1
    trap 'warp_unlock' EXIT
    trap 'warp_unlock; exit 1' HUP INT TERM
    warp_load_mode_env
    masque_ensure_bin || exit 1
    _mq_target="${1:-all}"
    _mq_tries="${2:-3}"
    _mq_mode="${3:-v4}"
    case "$_mq_mode" in
        any|v4|v6) ;;
        *) err "用法: sbox warp masque reregister [all|main|backup] [次数] [any|v4|v6]"; exit 2 ;;
    esac
    if [ "$_mq_mode" = "any" ]; then
        _mq_tries=1
    else
        case "$_mq_tries" in
            ''|*[!0-9]*|0)
                err "❌ 尝试次数必须为正整数"
                exit 2
                ;;
        esac
        if [ "$_mq_tries" -gt 10 ]; then
            warn "⚠️ 尝试次数上限为 10，已自动调整为 10"
            _mq_tries=10
        fi
    fi
    case "$_mq_target" in
        1|main)
            masque_reregister_one_nolock "main" "$_mq_tries" "$_mq_mode" || exit 1
            ;;
        2|backup)
            masque_is_dual_arch || { err "❌ 当前非双路模式，无备路可重注册"; exit 1; }
            masque_reregister_one_nolock "backup" "$_mq_tries" "$_mq_mode" || exit 1
            ;;
        ""|all)
            if masque_is_dual_arch; then
                masque_reregister_one_nolock "backup" "$_mq_tries" "$_mq_mode" || true
            fi
            masque_reregister_one_nolock "main" "$_mq_tries" "$_mq_mode" || exit 1
            ;;
        *)
            err "用法: sbox warp masque reregister [all|main|backup] [次数] [any|v4|v6]"
            exit 2
            ;;
    esac
)

masque_pause() (
    warp_lock || exit 1
    trap 'warp_unlock' EXIT
    trap 'warp_unlock; exit 1' HUP INT TERM
    [ -f "$CONF_FILE" ] || { err "❌ 未找到 sing-box 配置"; exit 1; }
    _mq_cur=$(jq -r '.route.final // "direct"' "$CONF_FILE" 2>/dev/null || printf 'direct')
    if [ ! -f "$WARP_ROUTE_BACKUP" ]; then
        mkdir -p "$WARP_DIR" || exit 1
        if ! warp_is_managed_final "$_mq_cur" && [ -n "$_mq_cur" ]; then
            printf '%s\n' "$_mq_cur" > "$WARP_ROUTE_BACKUP" || exit 1
        else
            printf 'direct\n' > "$WARP_ROUTE_BACKUP" || exit 1
        fi
        chmod 600 "$WARP_ROUTE_BACKUP" 2>/dev/null || true
    fi
    _mq_target=$(warp_fallback_target)
    if [ "$_mq_cur" != "$_mq_target" ]; then
        warp_switch_route_final "$_mq_target" || { err "❌ 切换出站至 $_mq_target 失败"; exit 1; }
    fi
    masque_stop_services
    masque_tun_cleanup_all
    date '+%Y-%m-%d %H:%M:%S' > "$WARP_PAUSE_FLAG" || exit 1
    chmod 600 "$WARP_PAUSE_FLAG" 2>/dev/null || true
    info "✅ 已暂停 MASQUE（当前出站: ${_mq_target}），已停止 usque 进程并保留账号配置"
)

masque_resume() (
    warp_lock || exit 1
    trap 'warp_unlock' EXIT
    trap 'warp_unlock; exit 1' HUP INT TERM
    warp_load_mode_env
    masque_ensure_configs "$MASQUE_ARCH" || exit 1
    masque_install_services || exit 1
    masque_service_action start || { err "❌ 启动 usque 失败"; exit 1; }
    sleep 2
    _mq_tmp="${CONF_DIR}/config.masque.res.$$"
    masque_build_singbox_config "$_mq_tmp" && "$CORE_BIN" check -c "$_mq_tmp" >/dev/null 2>&1 && warp_commit_config "$_mq_tmp" || { rm -f "$_mq_tmp"; exit 1; }
    rm -f "$WARP_PAUSE_FLAG"
    _mq_pin_val=$(warp_get_pin_lane 2>/dev/null || true)
    if masque_is_dual_arch && [ "$_mq_pin_val" = "sbox-warp-2" ] && command -v warp_clash_api_select >/dev/null 2>&1; then
        warp_clash_api_select "sbox-warp-auto" "sbox-warp-2" >/dev/null 2>&1 || true
        info "✅ 已恢复 WARP MASQUE 出站 (sbox-warp-2，已锁定备路)"
    else
        info "✅ 已恢复 WARP MASQUE 自动出站 (sbox-warp-auto)"
    fi
)

masque_uninstall() (
    warp_lock || exit 1
    trap 'warp_unlock' EXIT
    trap 'warp_unlock; exit 1' HUP INT TERM
    if [ -f "$CONF_FILE" ] && jq -e '.outbounds[]? | select(.tag == "sbox-warp-auto")' "$CONF_FILE" >/dev/null 2>&1; then
        _mq_tmp="${CONF_DIR}/config.masque.uninst.$$"
        if warp_build_restore_config "$_mq_tmp" && "$CORE_BIN" check -c "$_mq_tmp" >/dev/null 2>&1; then
            warp_commit_config "$_mq_tmp" || warn "⚠️ 恢复 sing-box 直连出站失败，将继续清理 MASQUE 资源"
        else
            rm -f "$_mq_tmp"
        fi
    fi
    masque_remove_services
    rm -f "$MASQUE_CONF_MAIN" "$MASQUE_CONF_BACKUP" "$WARP_MODE_ENV" "$WARP_PAUSE_FLAG" "$WARP_ROUTE_BACKUP" "$WARP_PIN_FILE" "$WARP_YT_STACK_FILE" "$MASQUE_BIN"
    command -v yt_guard_uninstall >/dev/null 2>&1 && yt_guard_uninstall
    info "✅ 已彻底卸载 WARP MASQUE（sing-box 本体与入站节点不受影响）"
)

masque_toggle_tun_backup_proto() (
    warp_lock || exit 1
    trap 'warp_unlock' EXIT
    trap 'warp_unlock; exit 1' HUP INT TERM
    warp_load_mode_env
    if [ "$WARP_MODE" != "masque" ] || [ "$MASQUE_ARCH" != "nativetun-dual" ]; then
        err "❌ 仅 nativetun-dual 模式下支持切换备路协议"
        exit 1
    fi
    if [ "${MASQUE_TUN_BAK_PROTO:-h3}" = "http2" ]; then
        MASQUE_TUN_BAK_PROTO="h3"
    else
        if ! masque_has_ipv4_default_route; then
            err "❌ 当前为纯 IPv6 宿主机（无 IPv4 默认路由），usque --http2 仅支持 IPv4 端点，禁止切为 H2 以免备路失联"
            exit 1
        fi
        MASQUE_TUN_BAK_PROTO="http2"
    fi
    warp_save_mode_env || exit 1
    masque_install_services || exit 1
    if ! warp_is_paused; then
        masque_restart_one_svc "sbox-usque-backup" || exit 1
        sleep 2
        if masque_verify_port_ready "$(masque_lane_target backup)"; then
            info "✅ 备路 (sboxmq2) 已切换为 ${MASQUE_TUN_BAK_PROTO} 并通过出口校验"
        else
            warn "⚠️ 备路服务已重启为 ${MASQUE_TUN_BAK_PROTO}，请稍后在状态面板复查"
        fi
    else
        info "✅ 备路协议已保存为 ${MASQUE_TUN_BAK_PROTO}（恢复后生效）"
    fi
)

masque_choose_arch_menu() {
    MASQUE_ARCH_SEL=""
    menu_title "选择 MASQUE 运行架构"
    if masque_supports_nativetun >/dev/null 2>&1; then
        echo "  提示：检测到 /dev/net/tun 与策略路由就绪，优先推荐 nativetun（原生 TCP+UDP，180+ Mbps）。"
        menu_option 1 "双路 nativetun 双 H3（首选默认：sboxmq1+sboxmq2，180+ Mbps 无感切换）"
        menu_option 2 "单路 nativetun H3（仅 sboxmq1，~14MB 内存，原生 TCP+UDP）"
        menu_option 3 "双路 socks 异构热备（l4-socks主 + socks--http2备，无 TUN 兜底）"
        menu_option 4 "单路 l4-socks（UDP 443，仅转发 TCP，内存/CPU 最低）"
        menu_option 5 "单路 socks（UDP 443，完整 TCP + UDP 转发）"
        menu_option 6 "单路 socks --http2（TCP 443，全 UDP 被封兜底）"
        menu_option 0 "取消"
        ask "请选择 [0-6] (默认 1): "
        case "$(printf '%s' "$REPLY" | tr -d ' \t\r')" in
            ""|1) MASQUE_ARCH_SEL="nativetun-dual" ;;
            2)    MASQUE_ARCH_SEL="nativetun" ;;
            3)    MASQUE_ARCH_SEL="dual" ;;
            4)    MASQUE_ARCH_SEL="l4-socks" ;;
            5)    MASQUE_ARCH_SEL="socks" ;;
            6)    MASQUE_ARCH_SEL="socks-http2" ;;
            *)    return 1 ;;
        esac
    else
        echo "  提示：dual 主路与 l4-socks 仅转发 TCP（性能最高）；需转发 UDP 时请选单路 socks。"
        menu_option 1 "双路异构热备（推荐默认：l4-socks主 + socks--http2备，实测空载合计 ~19MB）"
        menu_option 2 "单路 l4-socks（UDP 443，仅转发 TCP，内存/CPU 最低）"
        menu_option 3 "单路 socks（UDP 443，完整 TCP + UDP 转发）"
        menu_option 4 "单路 socks --http2（TCP 443，全 UDP 被封兜底）"
        menu_option 0 "取消"
        ask "请选择 [0-4] (默认 1): "
        case "$(printf '%s' "$REPLY" | tr -d ' \t\r')" in
            ""|1) MASQUE_ARCH_SEL="dual" ;;
            2)    MASQUE_ARCH_SEL="l4-socks" ;;
            3)    MASQUE_ARCH_SEL="socks" ;;
            4)    MASQUE_ARCH_SEL="socks-http2" ;;
            *)    return 1 ;;
        esac
    fi
}
