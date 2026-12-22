#!/bin/sh
# SBOX_MENU_SCRIPT_MARKER (请勿删除此行：用于识别 /usr/local/bin/sbox 是管理脚本而非二进制)
# ==============================================================================
# 脚本名称: sbox.sh  (Alpine / Debian / Ubuntu 通用轻量 sing-box 多入站安装 + 管理脚本)
# 仓库项目: sboxwarpinone (全合一单文件版，支持内核态 WARP 多出口容灾与 age 加密内置 Origin TLS 证书)
# 版本    : 1.2.24
# 核心特性:
#   - 多入站管理：同实例原生支持 Hysteria2 / VLESS+WS (CF CDN) / VLESS+Reality 共存
#   - 新版无警告配置：完全对齐 sing-box 1.12+ / 1.14+ DNS 与 default_domain_resolver 语法
#   - 轻量 JSON 引擎：优先复用系统已有 python3 或 jq，均无时自动安装极轻量 jq (~1MB)
#   - 小内存容器保护：OpenRC / systemd 自动按容器内存上限配置 GOMEMLIMIT
#   - 加密 Origin TLS：支持内嵌经 age 加密的 Cloudflare Origin 证书，选定启用时提示输入口令解锁
#   - 双模 WARP 出口：支持「三路内核态 WireGuard UDP（默认）」与「WARP MASQUE (usque) 单路/双路热备」自由切换
#   - 配套完整生态：Reality SNI 探活优选池、CF 测速
# 文件布局:
#   /usr/local/bin/sing-box        官方 sing-box 核心二进制
#   /usr/local/bin/sbox            本管理脚本：无参数 -> 菜单；非保留参数 -> 透明转发给核心
#   /usr/local/bin/slink           快捷导出链接，等价于 `sbox link`
#   /etc/sing-box/config.json      sing-box 主配置文件（唯一事实源）
#   /etc/sing-box/certs/           HY2 自签证书与 Cloudflare Origin TLS 证书目录
#   /etc/sing-box/reality_keys.json Reality 私钥->公钥映射缓存
#   /etc/sing-box/node.env         全局策略与摘要缓存
# 常用命令:
#   首次安装 : chmod +x /root/sbox.sh && /root/sbox.sh [hy2|ws|reality] [端口] [参数...]
#   日常管理 : sbox                (弹出多入站交互菜单)
#   导出链接 : sbox link           (或 slink，导出全部业务入站链接)
#   查看节点 : sbox list           (命令行列出所有入站摘要)
#   CF 测速  : sbox speed          (默认 100MB 下载 + 50MB 上传)
# 源码构建: 由 src/*.sh 经 build.sh (及 GitHub Actions) 合并生成，请勿直接手改 sbox.sh
# ==============================================================================

export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin${PATH:+:$PATH}"

CORE_BIN="/usr/local/bin/sing-box"
CORE_PROC_NAME="sing-box"
MENU_BIN="/usr/local/bin/sbox"
SLINK_BIN="/usr/local/bin/slink"
CONF_DIR="/etc/sing-box"
CONF_FILE="/etc/sing-box/config.json"
CERT_DIR="/etc/sing-box/certs"
KEY_MAP="/etc/sing-box/reality_keys.json"
NODE_ENV="/etc/sing-box/node.env"
LOG_FILE="/var/log/sing-box.log"
SCRIPT_VERSION="1.2.24"
GH_PROXY="${GH_PROXY:-}"

# 透明转发：以 sbox 名义被调用且带非保留参数时，直接交给官方 sing-box 核心
SELF_NAME=$(basename "$0" 2>/dev/null)
if [ "$SELF_NAME" = "sbox" ]; then
    case "$1" in
        ""|menu|link|list|speed|warp|__post_update) ;;
        *)
            if [ -x "$CORE_BIN" ]; then
                exec "$CORE_BIN" "$@"
            fi
            echo "❌ 未找到 sing-box 核心: $CORE_BIN" >&2
            exit 1
            ;;
    esac
fi

IPV4=""
IPV6=""
WARP_IPV4=""
WARP_IPV6=""
STRATEGY="AsIs"
OS_TYPE=""
INIT=""
JSON_ENGINE=""

# === [module: 10_common.sh] ===
# ------------------------------------------------------------------------------
# 通用交互、系统识别与合法性校验
# ------------------------------------------------------------------------------
UI_ENV_FILE="/etc/sing-box/ui.env"
UI_COLOR_MODE="auto"
[ -f "$UI_ENV_FILE" ] && . "$UI_ENV_FILE" 2>/dev/null || true

init_colors() {
    if [ ! -t 1 ] || [ "${UI_COLOR_MODE:-auto}" = "off" ]; then
        C_R=''; C_G=''; C_Y=''; C_B=''; C_W=''; C_D=''; C_L=''; C_N=''
        return 0
    fi
    _c256=0
    case "${UI_COLOR_MODE:-auto}" in
        256) _c256=1 ;;
        16)  _c256=0 ;;
        *)
            case "${TERM:-}" in *256color*|*truecolor*) _c256=1 ;; esac
            if [ "$_c256" -eq 0 ] && command -v tput >/dev/null 2>&1; then
                _tc=$(tput colors 2>/dev/null || echo 0)
                [ "${_tc:-0}" -ge 256 ] 2>/dev/null && _c256=1
            fi
            ;;
    esac
    if [ "$_c256" -eq 1 ]; then
        C_G='\033[38;5;118m'
        C_W='\033[38;5;255m'
        C_D='\033[38;5;245m'
        C_L='\033[38;5;240m'
        C_Y='\033[38;5;214m'
        C_R='\033[38;5;203m'
        C_B='\033[38;5;118m'
        C_N='\033[0m'
    else
        C_G='\033[1;32m'; C_W='\033[1;37m'; C_D='\033[37m'; C_L='\033[2;37m'
        C_Y='\033[1;33m'; C_R='\033[1;31m'; C_B='\033[1;32m'; C_N='\033[0m'
    fi
}

init_colors

info() { printf "%b%s%b\n" "$C_G" "$*" "$C_N"; }
warn() { printf "%b%s%b\n" "$C_Y" "$*" "$C_N"; }
err()  { printf "%b%s%b\n" "$C_R" "$*" "$C_N" >&2; }
line() { printf '%b%s%b\n' "$C_L" "──────────────────────────────────────────────────────────" "$C_N"; }

menu_title() {
    printf '\n%b╭─ %b%s%b\n' "$C_L" "$C_G" "$*" "$C_N"
    printf '%b╰──────────────────────────────────────────────────────────%b\n' "$C_L" "$C_N"
}

menu_section() {
    printf '\n%b▸ %s%b\n' "$C_D" "$*" "$C_N"
}

menu_option() {
    _mo_idx="$1"
    _mo_title="$2"
    _mo_sub="${3:-}"
    if [ -n "$_mo_sub" ]; then
        printf '  %b[%s]%b  %b%b%b  %b%s%b\n' "$C_G" "$_mo_idx" "$C_N" "$C_W" "$_mo_title" "$C_N" "$C_D" "$_mo_sub" "$C_N"
    else
        printf '  %b[%s]%b  %b%b%b\n' "$C_G" "$_mo_idx" "$C_N" "$C_W" "$_mo_title" "$C_N"
    fi
}

pause() { printf "\n%b按回车返回菜单...%b" "$C_D" "$C_N"; read -r _ || exit 0; }

ask() {
    printf "%b›%b %b%s%b" "$C_G" "$C_N" "$C_W" "$1" "$C_N"
    read -r REPLY || exit 0
    REPLY=$(printf '%s' "$REPLY" | tr -d '\r')
}

ask_menu() {
    printf "%b›%b %b%s%b" "$C_G" "$C_N" "$C_W" "$1" "$C_N"
    while true; do
        read -r REPLY || exit 0
        REPLY=$(printf '%s' "$REPLY" | tr -d ' \t\r')
        [ -n "$REPLY" ] && return 0
    done
}

render_mem_bar() {
    _rm_stats=$(awk '
        /^MemTotal:/ { tot = $2 }
        /^MemAvailable:/ { avail = $2; has_avail = 1 }
        /^MemFree:/ { free = $2 }
        /^Buffers:/ { buf = $2 }
        /^Cached:/ { cache = $2 }
        END {
            if (tot <= 0) { print "0 0 0"; exit }
            if (!has_avail) avail = free + buf + cache
            used = tot - avail
            if (used < 0) used = 0
            tot_m = int(tot / 1024 + 0.5)
            used_m = int(used / 1024 + 0.5)
            pct = int(used * 100 / tot + 0.5)
            if (pct > 100) pct = 100
            printf "%d %d %d\n", used_m, tot_m, pct
        }
    ' /proc/meminfo 2>/dev/null || echo "0 0 0")
    _rm_used=${_rm_stats%% *}
    _rm_rest=${_rm_stats#* }
    _rm_tot=${_rm_rest%% *}
    _rm_pct=${_rm_rest##* }
    [ "${_rm_tot:-0}" -gt 0 ] 2>/dev/null || return 0

    _rm_fill=$(( (_rm_pct + 5) / 10 ))
    [ "$_rm_fill" -gt 10 ] && _rm_fill=10
    [ "$_rm_fill" -lt 0 ] && _rm_fill=0
    _rm_empty=$((10 - _rm_fill))

    _rm_fc="$C_G"
    if [ "$_rm_pct" -ge 90 ]; then
        _rm_fc="$C_R"
    elif [ "$_rm_pct" -ge 80 ]; then
        _rm_fc="$C_Y"
    fi

    _rm_b1=""; _rm_i=0
    while [ "$_rm_i" -lt "$_rm_fill" ]; do _rm_b1="${_rm_b1}▓"; _rm_i=$((_rm_i + 1)); done
    _rm_b2=""; _rm_i=0
    while [ "$_rm_i" -lt "$_rm_empty" ]; do _rm_b2="${_rm_b2}░"; _rm_i=$((_rm_i + 1)); done

    _rm_sb_gm="${1:-}"
    if [ -n "$_rm_sb_gm" ]; then
        printf '  %bMem%b [%b%s%b%s%b] %b%s%b/%s MiB  %b|%b  %bGOMEMLIMIT%b %b%s%b\n' \
            "$C_D" "$C_N" "$_rm_fc" "$_rm_b1" "$C_L" "$_rm_b2" "$C_N" \
            "$C_W" "$_rm_used" "$C_D" "$_rm_tot" "$C_L" "$C_N" "$C_D" "$C_N" "$C_G" "$_rm_sb_gm" "$C_N"
    else
        printf '  %bMem%b [%b%s%b%s%b] %b%s%b/%s MiB%b\n' \
            "$C_D" "$C_N" "$_rm_fc" "$_rm_b1" "$C_L" "$_rm_b2" "$C_N" \
            "$C_W" "$_rm_used" "$C_D" "$_rm_tot" "$C_N"
    fi
}

confirm() {
    ask "$1 [y/N]: "
    case "$REPLY" in y|Y|yes|YES) return 0 ;; *) return 1 ;; esac
}

need_root() {
    if [ "$(id -u)" != "0" ]; then
        err "❌ 请使用 root 用户运行"
        exit 1
    fi
}

detect_os() {
    if command -v apk >/dev/null 2>&1; then
        OS_TYPE="alpine"
    elif command -v apt-get >/dev/null 2>&1; then
        OS_TYPE="debian"
    else
        OS_TYPE="unknown"
    fi
    if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
        INIT="systemd"
    elif command -v rc-update >/dev/null 2>&1; then
        INIT="openrc"
    else
        INIT="none"
    fi
}

install_pkg() {
    case "$OS_TYPE" in
        alpine)
            apk update && apk add --no-cache "$@"
            ;;
        debian)
            export DEBIAN_FRONTEND=noninteractive
            apt-get update -y && apt-get install --no-install-recommends -y "$@"
            ;;
        *)
            err "❌ 未识别的包管理器（仅支持 Alpine apk 或 Debian/Ubuntu apt）"
            return 1
            ;;
    esac
}

install_deps() {
    if command -v curl >/dev/null 2>&1 && command -v unzip >/dev/null 2>&1; then
        return 0
    fi
    install_pkg curl unzip ca-certificates
}

is_valid_ipv4() {
    printf '%s' "$1" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$' || return 1
    printf '%s' "$1" | awk -F. '($1<=255 && $2<=255 && $3<=255 && $4<=255){ok=1} END{exit !ok}'
}

is_valid_ipv6() {
    printf '%s' "$1" | grep -Eq '^[0-9a-fA-F:]+$' && printf '%s' "$1" | grep -q ':.*:'
}

is_ip() {
    is_valid_ipv4 "$1" || is_valid_ipv6 "$1"
}

is_public_ipv4() {
    case "$1" in
        127.*|10.*|192.168.*|169.254.*|0.*) return 1 ;;
        100.6[4-9].*|100.[7-9][0-9].*|100.1[01][0-9].*|100.12[0-7].*) return 1 ;;
        172.1[6-9].*|172.2[0-9].*|172.3[01].*) return 1 ;;
    esac
    printf '%s' "$1" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$'
}

is_public_ipv6() {
    case "$1" in
        ""|::1|fe80:*|fc*|fd*) return 1 ;;
    esac
    printf '%s' "$1" | grep -q ':'
}

_cf_trace_stack() {
    _stk="$1"
    _iface="${2:-}"
    if [ -n "$_iface" ]; then
        _raw=$(curl -s "-${_stk}" --noproxy '*' --connect-timeout 2 --max-time 3 --interface "$_iface" https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null || true)
    else
        _raw=$(curl -s "-${_stk}" --noproxy '*' --connect-timeout 2 --max-time 3 https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null || true)
    fi
    _ip=$(printf '%s\n' "$_raw" | awk -F= '/^ip=/{print $2; exit}' | tr -d ' \t\r\n')
    _wp=$(printf '%s\n' "$_raw" | awk -F= '/^warp=/{print $2; exit}' | tr -d ' \t\r\n')
    if [ "$_stk" = "4" ]; then
        is_valid_ipv4 "$_ip" || _ip=""
    else
        is_valid_ipv6 "$_ip" || _ip=""
    fi
    if [ -z "$_ip" ] && [ -z "$_iface" ]; then
        if [ "$_stk" = "4" ]; then
            _ip_urls="https://checkip.amazonaws.com https://api.ipify.org https://ipinfo.io/ip https://ident.me https://icanhazip.com https://api.ip.sb/ip"
        else
            _ip_urls="https://api6.ipify.org https://ident.me https://icanhazip.com https://api.ip.sb/ip"
        fi
        for _u in $_ip_urls; do
            _cand_ip=$(curl -s "-${_stk}" --noproxy '*' --connect-timeout 2 --max-time 3 "$_u" 2>/dev/null | tr -d ' \t\r\n' || true)
            if { [ "$_stk" = "4" ] && is_valid_ipv4 "$_cand_ip"; } || { [ "$_stk" = "6" ] && is_valid_ipv6 "$_cand_ip"; }; then
                _ip="$_cand_ip"
                break
            fi
        done
        _wp="off"
    fi
    [ -n "$_ip" ] || { echo "|"; return 1; }
    printf '%s|%s\n' "$_ip" "${_wp:-off}"
}

_phys_iface_and_ip() {
    _stk="$1"
    command -v ip >/dev/null 2>&1 || return 1
    _rt=$(ip "-${_stk}" route show table main default 2>/dev/null | head -n1 || true)
    [ -n "$_rt" ] || _rt=$(ip "-${_stk}" route show default 2>/dev/null | grep -Ev 'dev (warp|wg|tun|docker|br-)' | head -n1 || true)
    _dev=$(printf '%s\n' "$_rt" | awk '{for(i=1;i<NF;i++) if($i=="dev"){print $(i+1); exit}}')
    case "$_dev" in
        ""|warp|wg*|tun*|lo|docker*) return 1 ;;
    esac
    _src=$(printf '%s\n' "$_rt" | awk '{for(i=1;i<NF;i++) if($i=="src"){print $(i+1); exit}}')
    if [ -z "$_src" ]; then
        if [ "$_stk" = "4" ]; then
            _src=$(ip -4 addr show dev "$_dev" 2>/dev/null | awk '/inet /{print $2}' | cut -d/ -f1 | head -n1)
        else
            _src=$(ip -6 addr show dev "$_dev" 2>/dev/null | awk '/inet6 / && !/fe80:/{print $2}' | cut -d/ -f1 | head -n1)
        fi
    fi
    printf '%s|%s\n' "$_dev" "$_src"
}

_detect_one_stack() {
    _stk="$1"
    if command -v ip >/dev/null 2>&1; then
        if [ -z "$(ip "-${_stk}" route show default 2>/dev/null | head -n1)" ] && \
           [ -z "$(ip "-${_stk}" route show table main default 2>/dev/null | head -n1)" ]; then
            printf '|\n'
            return 0
        fi
    fi
    _tr=$(_cf_trace_stack "$_stk" || true)
    _def_ip="${_tr%%|*}"
    _def_wp="${_tr#*|}"

    _phys=$(_phys_iface_and_ip "$_stk" || true)
    _pdev="${_phys%%|*}"
    _pip="${_phys#*|}"

    if [ "$_def_wp" = "on" ] || [ "$_def_wp" = "plus" ]; then
        _warp_ip="$_def_ip"
        _real_ip=""
        if [ "$_stk" = "4" ] && is_public_ipv4 "$_pip"; then
            _real_ip="$_pip"
        elif [ "$_stk" = "6" ] && is_public_ipv6 "$_pip"; then
            _real_ip="$_pip"
        else
            for _cand in "$_pip" "$_pdev"; do
                [ -n "$_cand" ] || continue
                _try=$(_cf_trace_stack "$_stk" "$_cand" || true)
                _tip="${_try%%|*}"
                _twp="${_try#*|}"
                if [ -n "$_tip" ] && [ "$_twp" = "off" ]; then
                    _real_ip="$_tip"
                    break
                fi
            done
        fi
        printf '%s|%s\n' "$_real_ip" "$_warp_ip"
        return 0
    fi

    if [ -z "$_def_ip" ]; then
        if [ "$_stk" = "4" ] && is_public_ipv4 "$_pip"; then
            _def_ip="$_pip"
        elif [ "$_stk" = "6" ] && is_public_ipv6 "$_pip"; then
            _def_ip="$_pip"
        fi
    fi
    printf '%s|\n' "$_def_ip"
}

detect_ip() {
    _ip_force="${1:-}"
    _ip_cache="/tmp/.sbox_ip_cache"
    _ip_now=$(date +%s)
    if [ "$_ip_force" != "force" ] && [ -s "$_ip_cache" ]; then
        _ip_cat=$(sed -n '1p' "$_ip_cache" 2>/dev/null || echo 0)
        case "$_ip_cat" in ''|*[!0-9]*) _ip_cat=0 ;; esac
        if [ "$_ip_cat" -gt 0 ] && [ $((_ip_now - _ip_cat)) -lt 1800 ]; then
            IPV4=$(sed -n '2p' "$_ip_cache" 2>/dev/null || true)
            WARP_IPV4=$(sed -n '3p' "$_ip_cache" 2>/dev/null || true)
            IPV6=$(sed -n '4p' "$_ip_cache" 2>/dev/null || true)
            WARP_IPV6=$(sed -n '5p' "$_ip_cache" 2>/dev/null || true)
            return 0
        fi
    fi

    _ip_tmp4="/tmp/.ip_det4.$$"
    _ip_tmp6="/tmp/.ip_det6.$$"
    (_detect_one_stack 4 > "$_ip_tmp4") &
    _pid4=$!
    (_detect_one_stack 6 > "$_ip_tmp6") &
    _pid6=$!
    wait "$_pid4" 2>/dev/null || true
    wait "$_pid6" 2>/dev/null || true
    _r4=$(cat "$_ip_tmp4" 2>/dev/null || true)
    _r6=$(cat "$_ip_tmp6" 2>/dev/null || true)
    rm -f "$_ip_tmp4" "$_ip_tmp6"
    IPV4="${_r4%%|*}"
    WARP_IPV4="${_r4#*|}"
    IPV6="${_r6%%|*}"
    WARP_IPV6="${_r6#*|}"
    if [ -n "$IPV4" ] || [ -n "$IPV6" ]; then
        {
            printf '%s\n%s\n%s\n%s\n%s\n' "$_ip_now" "$IPV4" "$WARP_IPV4" "$IPV6" "$WARP_IPV6"
        } > "$_ip_cache" 2>/dev/null || true
        chmod 600 "$_ip_cache" 2>/dev/null || true
    fi
}

core_pid() {
    _pname="${CORE_PROC_NAME:-xray-core}"
    for _d in /proc/[0-9]*; do
        if [ "$(cat "$_d/comm" 2>/dev/null)" = "$_pname" ]; then
            echo "${_d#/proc/}"
            return 0
        fi
    done
    return 1
}

core_version() {
    if [ -x "$CORE_BIN" ]; then
        "$CORE_BIN" version 2>/dev/null | awk '
            /^sing-box version / { print $3; found=1; exit }
            /^Xray / { print $2; found=1; exit }
            NR==1 && !found { print $2; found=1; exit }
        '
    else
        echo "未安装"
    fi
}

strategy_label() {
    case "$1" in
        AsIs)      echo "系统默认 (AsIs)" ;;
        UseIPv6v4) echo "IPv6 优先 (UseIPv6v4)" ;;
        UseIPv4v6) echo "IPv4 优先 (UseIPv4v6)" ;;
        UseIPv6)   echo "仅 IPv6 (UseIPv6)" ;;
        UseIPv4)   echo "仅 IPv4 (UseIPv4)" ;;
        *)         echo "$1" ;;
    esac
}

valid_port() {
    case "$1" in ''|*[!0-9]*) return 1 ;; esac
    [ "$1" -ge 1 ] && [ "$1" -le 65535 ]
}

valid_path() {
    case "$1" in /*) ;; *) return 1 ;; esac
    case "$1" in *' '*|*'"'*|*"'"*|*'\'*|*'|'*) return 1 ;; esac
    return 0
}

valid_uuid() {
    printf '%s' "$1" | grep -Eq '^[0-9a-fA-F]{8}-([0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$'
}

valid_strategy() {
    case "$1" in AsIs|UseIPv6v4|UseIPv4v6|UseIPv6|UseIPv4) return 0 ;; *) return 1 ;; esac
}

valid_tag() {
    [ -n "$1" ] && [ "$1" != "api" ] && printf '%s' "$1" | grep -Eq '^[a-zA-Z0-9_-]{1,32}$'
}

valid_domain() {
    printf '%s' "$1" | grep -Eq '^[a-zA-Z0-9.-]+\.[a-zA-Z]{2,}$'
}

is_tls_port_risk() {
    case "$1" in
        443|8443|2053|2083|2087|2096) return 0 ;;
        *) return 1 ;;
    esac
}

ensure_bash() {
    command -v bash >/dev/null 2>&1 && return 0
    info "📦 正在安装 bash 依赖..."
    install_pkg bash
}

# === [module: 20_json_engine.sh] ===
# ------------------------------------------------------------------------------
# sing-box 统一 JSON 引擎（优先系统已有 python3 或 jq；均无时自动安装极轻量 jq ~1MB）
# ------------------------------------------------------------------------------
detect_json_tool() {
    if command -v python3 >/dev/null 2>&1 && python3 -c 'import json,sys' >/dev/null 2>&1; then
        JSON_ENGINE="python3"
    elif command -v jq >/dev/null 2>&1; then
        JSON_ENGINE="jq"
    else
        JSON_ENGINE=""
    fi
    [ -n "$JSON_ENGINE" ]
}

ensure_json_tool() {
    detect_json_tool && return 0
    info "📦 未检测到 python3 或 jq，正在安装轻量 JSON 工具 jq..."
    install_pkg jq || return 1
    detect_json_tool
}

sb_strategy_value() {
    case "$1" in
        UseIPv6v4) echo "prefer_ipv6" ;;
        UseIPv4v6) echo "prefer_ipv4" ;;
        UseIPv6)   echo "ipv6_only" ;;
        UseIPv4)   echo "ipv4_only" ;;
        *)         echo "" ;;
    esac
}

# 按宿主机公网/默认路由协议栈选择直连 Google DoH 服务器（IP 字面量，无需 bootstrap）
sbox_google_doh_server() {
    if [ -n "${SBOX_DOH_SERVER_OVERRIDE:-}" ]; then
        printf '%s\n' "$SBOX_DOH_SERVER_OVERRIDE"
        return 0
    fi
    if [ -n "${IPV4:-}" ]; then
        printf '8.8.8.8\n'
        return 0
    fi
    if command -v ip >/dev/null 2>&1; then
        if [ -n "$(ip -4 route show default 2>/dev/null | head -n1)" ] || \
           [ -n "$(ip -4 route show table main default 2>/dev/null | head -n1)" ]; then
            printf '8.8.8.8\n'
            return 0
        fi
        if [ -n "$(ip -6 route show default 2>/dev/null | head -n1)" ] || \
           [ -n "$(ip -6 route show table main default 2>/dev/null | head -n1)" ]; then
            printf '2001:4860:4860::8888\n'
            return 0
        fi
    fi
    if [ -n "${IPV6:-}" ]; then
        printf '2001:4860:4860::8888\n'
        return 0
    fi
    printf '8.8.8.8\n'
}

# 统一幂等对账 WARP/MASQUE 相关的 dns-warp、YouTube 出口栈与 route.rules 托管规则（SSOT，兼容 python3 与 jq 双引擎）
# 用法: json_reconcile_warp_rules <in_file> <out_file> [masque_arch] [doh_server] [yt_stack]
json_reconcile_warp_rules() {
    _rec_in="$1"
    _rec_out="$2"
    _rec_arch="${3:-}"
    _rec_doh="${4:-}"
    _rec_yt="${5:-}"
    if [ -z "$_rec_arch" ] && command -v warp_load_mode_env >/dev/null 2>&1; then
        warp_load_mode_env
        [ "$WARP_MODE" = "masque" ] && _rec_arch="$MASQUE_ARCH"
    fi
    if [ -z "$_rec_yt" ]; then
        if command -v warp_get_yt_stack >/dev/null 2>&1; then
            _rec_yt=$(warp_get_yt_stack)
        elif [ -f "${CONF_DIR}/warp/yt-stack" ]; then
            _rec_yt=$(tr -d ' \t\r\n' < "${CONF_DIR}/warp/yt-stack" 2>/dev/null || true)
        fi
    fi
    case "$_rec_yt" in
        v4|v6) ;;
        *) _rec_yt="auto" ;;
    esac
    [ -n "$_rec_doh" ] || _rec_doh=$(sbox_google_doh_server)
    json_exec reconcile_warp "$_rec_in" "$_rec_out" "$_rec_doh" "$_rec_arch" "$_rec_yt"
}

# 生成全新 sing-box 1.12+/1.14+ 无警告基础配置
json_init_base_config() {
    _strat="$1"
    _out="$2"
    _sbs=$(sb_strategy_value "$_strat")
    if [ -n "$_sbs" ]; then
        _dns_line="    \"strategy\": \"$_sbs\","
        _res_line="      \"strategy\": \"$_sbs\","
    else
        _dns_line=""
        _res_line=""
    fi
    cat > "$_out" <<EOF
{
  "log": {
    "level": "warn",
    "timestamp": true
  },
  "dns": {
    "servers": [
      {
        "type": "local",
        "tag": "dns-local",
        "prefer_go": true
      }
    ],
${_dns_line}
    "final": "dns-local"
  },
  "inbounds": [],
  "outbounds": [
    {
      "type": "direct",
      "tag": "direct"
    }
  ],
  "route": {
    "rules": [
      {
        "action": "sniff"
      }
    ],
    "final": "direct",
    "default_domain_resolver": {
${_res_line}
      "server": "dns-local"
    }
  }
}
EOF
    # 移除空行（当 strategy 为空时保持 JSON 干净整洁）
    sed '/^[[:space:]]*$/d' "$_out" > "$_out.clean" && mv -f "$_out.clean" "$_out"
}

json_exec() {
    _op="$1"
    shift
    detect_json_tool || { err "❌ 缺少 JSON 工具 (python3/jq)"; return 1; }

    if [ "$_op" = "patch_strategy" ]; then
        _ps_in="$1"
        _ps_strat="$2"
        _ps_out="$3"
        _ps_mid="${_ps_out}.strat.$$"
        json_exec _patch_strategy_only "$_ps_in" "$_ps_strat" "$_ps_mid" || { rm -f "$_ps_mid"; return 1; }
        if json_reconcile_warp_rules "$_ps_mid" "$_ps_out"; then
            rm -f "$_ps_mid"
            return 0
        fi
        rm -f "$_ps_mid"
        return 1
    fi

    if [ "$JSON_ENGINE" = "python3" ]; then
        python3 - "$_op" "$@" <<'PY'
import json, re, sys

op = sys.argv[1]
args = sys.argv[2:]

def load(p):
    with open(p, "r", encoding="utf-8") as f:
        return json.load(f)

def save(p, d):
    with open(p, "w", encoding="utf-8") as f:
        json.dump(d, f, indent=2, ensure_ascii=False)
        f.write("\n")

def to_sb_strategy(s):
    return {
        "UseIPv6v4": "prefer_ipv6",
        "UseIPv4v6": "prefer_ipv4",
        "UseIPv6": "ipv6_only",
        "UseIPv4": "ipv4_only",
    }.get(s, "")

def from_sb_strategy(s):
    return {
        "prefer_ipv6": "UseIPv6v4",
        "prefer_ipv4": "UseIPv4v6",
        "ipv6_only": "UseIPv6",
        "ipv4_only": "UseIPv4",
    }.get(s, "AsIs")

def parse_ws_path(wspath):
    m = re.match(r"^([^?]*)\?ed=([0-9]+)$", wspath or "")
    if m:
        cp = m.group(1) or "/"
        return cp, int(m.group(2))
    return (wspath or "/ws"), 0

def row(idx, ib):
    proto = ib.get("type", "")
    tag = ib.get("tag", "")
    port = str(ib.get("listen_port", ""))
    tls = ib.get("tls") or {}
    tr = ib.get("transport") or {}
    users = ib.get("users") or []
    clients = str(len(users))
    u0 = users[0] if users else {}

    net = "-"
    sec = "none"
    wspath = ""
    cred = ""
    flow = ""
    sni = ""
    priv = ""
    sid = ""
    obfs_pw = ""

    if proto == "vless":
        cred = u0.get("uuid", "")
        flow = u0.get("flow", "")
        if tr.get("type") == "ws":
            net = "ws"
            sec = "tls" if tls.get("enabled") else "none"
            cp = tr.get("path", "")
            med = tr.get("max_early_data")
            if isinstance(med, int) and med > 0 and "?ed=" not in cp:
                wspath = f"{cp}?ed={med}"
            else:
                wspath = cp
        elif (tls.get("reality") or {}).get("enabled"):
            net = "tcp"
            sec = "reality"
            rl = tls.get("reality") or {}
            sni = tls.get("server_name") or (rl.get("handshake") or {}).get("server", "")
            priv = rl.get("private_key", "")
            sids = rl.get("short_id") or []
            sid = sids[0] if sids else ""
        else:
            net = "tcp"
            sec = "tls" if tls.get("enabled") else "none"
    elif proto == "hysteria2":
        net = "udp"
        sec = "tls"
        cred = u0.get("password", "")
        wspath = tls.get("certificate_path", "")
        priv = tls.get("key_path", "")
        sni = tls.get("server_name", "")
        obfs = ib.get("obfs") or {}
        if obfs.get("type") == "salamander":
            obfs_pw = obfs.get("password", "")
    else:
        net = tr.get("type") or "-"
        sec = "tls" if tls.get("enabled") else "none"

    fields = [str(idx), tag, proto, port, net, sec, wspath, cred, flow, sni, priv, sid, clients, obfs_pw]
    return "|".join(x.replace("|", "") for x in fields)

YT_STACK_DOMAINS = [
    "youtube.com",
    "googlevideo.com",
    "ytimg.com",
    "ggpht.com",
    "youtu.be",
    "youtube-nocookie.com",
    "youtubei.googleapis.com",
]
YT_STACK_DOMAIN_SET = set(YT_STACK_DOMAINS)
WARP_MANAGED_FINALS = ("sbox-warp-auto", "sbox-warp-1", "sbox-warp-2", "sbox-warp-3")

def reconcile_warp_cfg(cfg, doh_server, masque_arch, yt_stack="auto"):
    dns = cfg.setdefault("dns", {})
    route = cfg.setdefault("route", {})
    outbounds = cfg.get("outbounds") or []

    # 1. 成对清理所有 sbox 托管项（dns-warp / 托管 resolve / 托管 quic / 托管 udp / 托管 YouTube 出口栈），保留用户自定义规则
    servers = [s for s in (dns.get("servers") or []) if s.get("tag") != "dns-warp"]
    rules = []
    for r in (route.get("rules") or []):
        rk = set(r.keys())
        ds = r.get("domain_suffix") or []
        is_yt_ds = isinstance(ds, list) and len(ds) > 0 and set(ds) == YT_STACK_DOMAIN_SET
        if is_yt_ds and r.get("action") == "resolve" and r.get("strategy") in ("ipv4_only", "ipv6_only"):
            continue
        if is_yt_ds and r.get("action") == "route" and rk.issubset({"domain_suffix", "action", "outbound"}):
            continue
        if r.get("action") == "resolve" and (
            r.get("server") == "dns-warp"
            or (not r.get("server") and rk.issubset({"action", "strategy"}))
        ):
            continue
        if r.get("protocol") == "quic" and r.get("action") == "reject" and rk == {"protocol", "action"}:
            continue
        if r.get("network") == "udp" and r.get("action") == "reject" and rk == {"network", "action"}:
            continue
        if r.get("network") == "udp" and r.get("outbound") == "sbox-warp-2" and rk == {"network", "outbound"}:
            continue
        rules.append(r)

    final_tag = route.get("final", "")
    is_warp_final = final_tag in WARP_MANAGED_FINALS
    yt_mode = yt_stack if yt_stack in ("v4", "v6") else "auto"
    ob1 = next((ob for ob in outbounds if ob.get("tag") == "sbox-warp-1"), {})
    is_socks_masque = is_warp_final and ob1.get("type") == "socks"
    is_tun_masque = is_warp_final and (
        ob1.get("type") == "direct" and str(ob1.get("bind_interface") or "").startswith("sboxmq")
    )
    is_masque = is_socks_masque or is_tun_masque
    has_backup = any(
        ob.get("tag") == "sbox-warp-2" and ob.get("type") == "socks"
        for ob in outbounds
    )
    arch = masque_arch or ("dual" if (is_socks_masque and has_backup) else "")
    sbs = dns.get("strategy") or (route.get("default_domain_resolver") or {}).get("strategy", "")

    managed_rules = []
    need_dns_warp = False

    if is_masque:
        if is_socks_masque:
            if arch == "dual":
                managed_rules.append({"protocol": "quic", "action": "reject"})
            elif arch == "l4-socks":
                managed_rules.append({"network": "udp", "action": "reject"})

        if sbs in ("prefer_ipv6", "ipv6_only", "ipv4_only"):
            need_dns_warp = True

    # YouTube 独立出口栈：必须插在全局 resolve 之前，并配对终结 route 动作防止被全局 resolve 覆盖
    if is_warp_final and yt_mode in ("v4", "v6"):
        yt_strat = "ipv4_only" if yt_mode == "v4" else "ipv6_only"
        yt_resolve = {
            "domain_suffix": list(YT_STACK_DOMAINS),
            "action": "resolve",
            "strategy": yt_strat,
        }
        if is_masque:
            need_dns_warp = True
            yt_resolve["server"] = "dns-warp"
        yt_route = {
            "domain_suffix": list(YT_STACK_DOMAINS),
            "action": "route",
            "outbound": final_tag,
        }
        managed_rules.extend([yt_resolve, yt_route])

    if is_masque:
        if need_dns_warp:
            servers.append({
                "type": "https",
                "tag": "dns-warp",
                "server": doh_server or "8.8.8.8",
            })
        if sbs in ("prefer_ipv6", "ipv6_only", "ipv4_only"):
            managed_rules.append({"action": "resolve", "server": "dns-warp", "strategy": sbs})
        if is_socks_masque and arch == "dual" and has_backup:
            managed_rules.append({"network": "udp", "outbound": "sbox-warp-2"})

    if managed_rules:
        sniff_idx = next((i for i, r in enumerate(rules) if r.get("action") == "sniff"), -1)
        pos = sniff_idx + 1 if sniff_idx >= 0 else 0
        rules[pos:pos] = managed_rules

    dns["servers"] = servers
    route["rules"] = rules
    return cfg

if op == "get_strategy":
    cfg = load(args[0])
    s = (cfg.get("dns") or {}).get("strategy") or ((cfg.get("route") or {}).get("default_domain_resolver") or {}).get("strategy", "")
    print(from_sb_strategy(s))
elif op == "_patch_strategy_only":
    cfg = load(args[0])
    sbs = to_sb_strategy(args[1])
    dns = cfg.setdefault("dns", {})
    if sbs:
        dns["strategy"] = sbs
    else:
        dns.pop("strategy", None)
    ddr = cfg.setdefault("route", {}).setdefault("default_domain_resolver", {"server": "dns-local"})
    if sbs:
        ddr["strategy"] = sbs
    else:
        ddr.pop("strategy", None)
    save(args[2], cfg)
elif op == "reconcile_warp":
    cfg = load(args[0])
    doh = args[2] if len(args) > 2 else "8.8.8.8"
    arch = args[3] if len(args) > 3 else ""
    yt_stack = args[4] if len(args) > 4 else "auto"
    reconcile_warp_cfg(cfg, doh, arch, yt_stack)
    save(args[1], cfg)
elif op == "diff_warp_rules":
    a = load(args[0])
    b = load(args[1])
    qa = {"dns": a.get("dns") or {}, "rules": (a.get("route") or {}).get("rules") or []}
    qb = {"dns": b.get("dns") or {}, "rules": (b.get("route") or {}).get("rules") or []}
    sys.exit(0 if qa == qb else 1)
elif op == "mux_pending":
    cfg = load(args[0])
    for ib in cfg.get("inbounds", []):
        mx = ib.get("multiplex")
        if ib.get("type") == "vless" and not (isinstance(mx, dict) and mx.get("enabled") is True):
            sys.exit(0)
    sys.exit(1)
elif op == "enable_mux":
    cfg = load(args[0])
    for ib in cfg.get("inbounds", []):
        if ib.get("type") == "vless":
            mx = ib.get("multiplex")
            mx = mx if isinstance(mx, dict) else {}
            mx["enabled"] = True
            ib["multiplex"] = mx
    save(args[1], cfg)
elif op == "list":
    cfg = load(args[0])
    for i, ib in enumerate(cfg.get("inbounds", [])):
        print(row(i, ib))
elif op == "get":
    cfg = load(args[0])
    idx = int(args[1])
    ib = cfg["inbounds"][idx]
    print(row(idx, ib))
elif op == "port_used":
    cfg = load(args[0])
    port = str(args[1])
    excl = args[2] if len(args) > 2 else ""
    for i, ib in enumerate(cfg.get("inbounds", [])):
        if excl != "" and str(i) == excl:
            continue
        if str(ib.get("listen_port", "")) == port:
            sys.exit(0)
    sys.exit(1)
elif op == "tag_used":
    cfg = load(args[0])
    tag = args[1]
    for ib in cfg.get("inbounds", []):
        if ib.get("tag") == tag:
            sys.exit(0)
    sys.exit(1)
elif op == "add_ws":
    cfg = load(args[0])
    tag, port, wspath, uuid, out = args[1], int(args[2]), args[3], args[4], args[5]
    cp, med = parse_ws_path(wspath)
    tr = {"type": "ws", "path": cp}
    if med > 0:
        tr["max_early_data"] = med
        tr["early_data_header_name"] = "Sec-WebSocket-Protocol"
    cfg.setdefault("inbounds", []).append({
        "type": "vless",
        "tag": tag,
        "listen": "::",
        "listen_port": port,
        "users": [{"uuid": uuid}],
        "transport": tr,
        "multiplex": {"enabled": True},
    })
    save(out, cfg)
elif op == "add_reality":
    cfg = load(args[0])
    tag, port, sni, uuid, priv, sid, out = args[1], int(args[2]), args[3], args[4], args[5], args[6], args[7]
    cfg.setdefault("inbounds", []).append({
        "type": "vless",
        "tag": tag,
        "listen": "::",
        "listen_port": port,
        "users": [{"uuid": uuid, "flow": "xtls-rprx-vision"}],
        "tls": {
            "enabled": True,
            "server_name": sni,
            "reality": {
                "enabled": True,
                "handshake": {"server": sni, "server_port": 443},
                "private_key": priv,
                "short_id": [sid],
            },
        },
        "multiplex": {"enabled": True},
    })
    save(out, cfg)
elif op == "add_hy2":
    cfg = load(args[0])
    tag, port, pw, crt, key, obfs_pw, out = args[1], int(args[2]), args[3], args[4], args[5], args[6], args[7]
    ib = {
        "type": "hysteria2",
        "tag": tag,
        "listen": "::",
        "listen_port": port,
        "users": [{"password": pw}],
        "tls": {
            "enabled": True,
            "alpn": ["h3"],
            "certificate_path": crt,
            "key_path": key,
        },
    }
    if obfs_pw:
        ib["obfs"] = {"type": "salamander", "password": obfs_pw}
    cfg.setdefault("inbounds", []).append(ib)
    save(out, cfg)
elif op == "patch":
    cfg = load(args[0])
    idx, field, val, out = int(args[1]), args[2], args[3], args[4]
    ib = cfg["inbounds"][idx]
    if field == "port":
        ib["listen_port"] = int(val)
    elif field == "wspath":
        cp, med = parse_ws_path(val)
        tr = {"type": "ws", "path": cp}
        if med > 0:
            tr["max_early_data"] = med
            tr["early_data_header_name"] = "Sec-WebSocket-Protocol"
        ib["transport"] = tr
    elif field == "sni":
        tls = ib.setdefault("tls", {})
        tls["server_name"] = val
        rl = tls.get("reality") or {}
        if rl.get("enabled"):
            rl.setdefault("handshake", {})["server"] = val
            rl["handshake"]["server_port"] = 443
    elif field == "uuid":
        users = ib.get("users") or []
        if len(users) > 1:
            sys.exit(2)
        if users:
            users[0]["uuid"] = val
        else:
            ib["users"] = [{"uuid": val}]
    elif field == "password":
        users = ib.get("users") or []
        if len(users) > 1:
            sys.exit(2)
        if users:
            users[0]["password"] = val
        else:
            ib["users"] = [{"password": val}]
    elif field == "reality_keys":
        priv, sid = val.split("|", 1)
        rl = ib.setdefault("tls", {}).setdefault("reality", {})
        rl["private_key"] = priv
        rl["short_id"] = [sid]
    elif field == "ws_tls":
        crt, key = val.split("|", 1)
        ib["tls"] = {"enabled": True, "certificate_path": crt, "key_path": key}
    elif field == "hy2_obfs":
        if val:
            ib["obfs"] = {"type": "salamander", "password": val}
        else:
            ib.pop("obfs", None)
    elif field == "hy2_cert":
        crt, key = val.split("|", 1)
        ib["tls"] = {
            "enabled": True,
            "alpn": ["h3"],
            "certificate_path": crt,
            "key_path": key,
        }
    else:
        sys.exit(3)
    save(out, cfg)
elif op == "delete":
    cfg = load(args[0])
    idx, out = int(args[1]), args[2]
    del cfg["inbounds"][idx]
    save(out, cfg)
else:
    sys.exit(4)
PY
        return $?
    fi

    # jq 引擎分支（供无 python3 的极简 Debian/Alpine 系统使用）
    case "$_op" in
        get_strategy)
            jq -r '
              (.dns.strategy // .route.default_domain_resolver.strategy // "") as $s |
              if $s == "prefer_ipv6" then "UseIPv6v4"
              elif $s == "prefer_ipv4" then "UseIPv4v6"
              elif $s == "ipv6_only" then "UseIPv6"
              elif $s == "ipv4_only" then "UseIPv4"
              else "AsIs" end
            ' "$1"
            ;;
        _patch_strategy_only)
            _sbs=$(sb_strategy_value "$2")
            jq --arg s "$_sbs" '
              .dns = (.dns // {}) |
              .route = (.route // {}) |
              .route.default_domain_resolver = (.route.default_domain_resolver // {"server": "dns-local"}) |
              if $s != "" then
                .dns.strategy = $s | .route.default_domain_resolver.strategy = $s
              else
                del(.dns.strategy) | del(.route.default_domain_resolver.strategy)
              end
            ' "$1" > "$3"
            ;;
        reconcile_warp)
            _rw_doh="${3:-8.8.8.8}"
            _rw_arch="${4:-}"
            _rw_yt="${5:-auto}"
            jq --arg doh "$_rw_doh" --arg arch "$_rw_arch" --arg yt "$_rw_yt" '
              ["youtube.com","googlevideo.com","ytimg.com","ggpht.com","youtu.be","youtube-nocookie.com","youtubei.googleapis.com"] as $ytd
              | ($ytd | sort) as $ytd_s
              | (if ($yt == "v4" or $yt == "v6") then $yt else "auto" end) as $yt_mode
              | .dns = (.dns // {})
              | .route = (.route // {})
              | .dns.servers = ((.dns.servers // []) | map(select((.tag // "") != "dns-warp")))
              | .route.rules = ((.route.rules // []) | map(select(
                  (
                    (
                      ((.domain_suffix // []) | type == "array")
                      and ((.domain_suffix // []) | length > 0)
                      and (((.domain_suffix // []) | sort) == $ytd_s)
                      and (
                        ((.action // "") == "resolve" and ((.strategy // "") == "ipv4_only" or (.strategy // "") == "ipv6_only"))
                        or ((.action // "") == "route" and ((keys - ["domain_suffix", "action", "outbound"]) | length) == 0)
                      )
                    )
                    or ((.action // "") == "resolve" and (
                      (.server // "") == "dns-warp" or
                      ((.server // "") == "" and ((keys - ["action", "strategy"]) | length) == 0)
                    ))
                    or ((.protocol // "") == "quic" and (.action // "") == "reject" and ((keys - ["protocol", "action"]) | length) == 0 and (keys | length) == 2)
                    or ((.network // "") == "udp" and (.action // "") == "reject" and ((keys - ["network", "action"]) | length) == 0 and (keys | length) == 2)
                    or ((.network // "") == "udp" and (.outbound // "") == "sbox-warp-2" and ((keys - ["network", "outbound"]) | length) == 0 and (keys | length) == 2)
                  ) | not
                )))
              | (.route.final // "") as $final
              | ($final == "sbox-warp-auto" or $final == "sbox-warp-1" or $final == "sbox-warp-2" or $final == "sbox-warp-3") as $is_warp_final
              | (
                  $is_warp_final and
                  any(.outbounds[]?; (.tag // "") == "sbox-warp-1" and (.type // "") == "socks")
                ) as $is_socks_masque
              | (
                  $is_warp_final and
                  any(.outbounds[]?; (.tag // "") == "sbox-warp-1" and (.type // "") == "direct" and ((.bind_interface // "") | startswith("sboxmq")))
                ) as $is_tun_masque
              | ($is_socks_masque or $is_tun_masque) as $is_masque
              | any(.outbounds[]?; (.tag // "") == "sbox-warp-2" and (.type // "") == "socks") as $has_bak
              | (if $arch != "" then $arch elif ($is_socks_masque and $has_bak) then "dual" else "" end) as $eff_arch
              | (.dns.strategy // .route.default_domain_resolver.strategy // "") as $s
              | ($s == "prefer_ipv6" or $s == "ipv6_only" or $s == "ipv4_only") as $has_global_res
              | ($is_warp_final and ($yt_mode == "v4" or $yt_mode == "v6")) as $need_yt
              | ($is_masque and ($has_global_res or $need_yt)) as $need_dw
              | (if $need_dw then
                  .dns.servers += [{
                    type: "https",
                    tag: "dns-warp",
                    server: (if $doh != "" then $doh else "8.8.8.8" end)
                  }]
                else . end)
              | (
                  (if ($is_socks_masque and $eff_arch == "dual") then [{"protocol": "quic", "action": "reject"}]
                   elif ($is_socks_masque and $eff_arch == "l4-socks") then [{"network": "udp", "action": "reject"}]
                   else [] end)
                  + (if $need_yt then
                      [
                        (if $is_masque then
                          {"domain_suffix": $ytd, "action": "resolve", "server": "dns-warp", "strategy": (if $yt_mode == "v4" then "ipv4_only" else "ipv6_only" end)}
                         else
                          {"domain_suffix": $ytd, "action": "resolve", "strategy": (if $yt_mode == "v4" then "ipv4_only" else "ipv6_only" end)}
                         end),
                        {"domain_suffix": $ytd, "action": "route", "outbound": $final}
                      ]
                    else [] end)
                  + (if ($is_masque and $has_global_res) then [{"action": "resolve", "server": "dns-warp", "strategy": $s}] else [] end)
                  + (if ($is_socks_masque and $eff_arch == "dual" and $has_bak) then [{"network": "udp", "outbound": "sbox-warp-2"}] else [] end)
                ) as $mr
              | if ($mr | length) > 0 then
                  ((.route.rules | map(.action == "sniff") | index(true)) // -1) as $si
                  | if $si >= 0 then
                      .route.rules = (.route.rules[:($si + 1)] + $mr + .route.rules[($si + 1):])
                    else
                      .route.rules = ($mr + .route.rules)
                    end
                else . end
            ' "$1" > "$2"
            ;;
        diff_warp_rules)
            _da=$(jq -cS '{dns: (.dns // {}), rules: (.route.rules // [])}' "$1" 2>/dev/null || echo "A")
            _db=$(jq -cS '{dns: (.dns // {}), rules: (.route.rules // [])}' "$2" 2>/dev/null || echo "B")
            [ "$_da" = "$_db" ]
            ;;
        list)
            jq -r '
              .inbounds // [] | to_entries[] |
              .key as $idx | .value as $ib |
              ($ib.type // "") as $proto |
              ($ib.tag // "") as $tag |
              ($ib.listen_port // "" | tostring) as $port |
              (($ib.users // []) | length | tostring) as $clients |
              (($ib.users // [])[0] // {}) as $u0 |
              (if $proto == "vless" and ($ib.transport.type // "") == "ws" then "ws"
               elif $proto == "vless" then "tcp"
               elif $proto == "hysteria2" then "udp"
               else ($ib.transport.type // "-") end) as $net |
              (if $proto == "vless" and ($ib.tls.reality.enabled // false) == true then "reality"
               elif ($ib.tls.enabled // false) == true then "tls"
               else "none" end) as $sec |
              (if $proto == "vless" and $net == "ws" then
                 (($ib.transport.path // "") + (if (($ib.transport.max_early_data // 0) > 0) and (($ib.transport.path // "") | contains("?ed=") | not) then ("?ed=" + ($ib.transport.max_early_data | tostring)) else "" end))
               elif $proto == "hysteria2" then ($ib.tls.certificate_path // "")
               else "" end) as $wspath |
              (if $proto == "hysteria2" then ($u0.password // "") else ($u0.uuid // "") end) as $cred |
              ($u0.flow // "") as $flow |
              (if $sec == "reality" then ($ib.tls.server_name // $ib.tls.reality.handshake.server // "")
               elif $proto == "hysteria2" then ($ib.tls.server_name // "")
               else "" end) as $sni |
              (if $sec == "reality" then ($ib.tls.reality.private_key // "")
               elif $proto == "hysteria2" then ($ib.tls.key_path // "")
               else "" end) as $priv |
              (if $sec == "reality" then (($ib.tls.reality.short_id // [])[0] // "") else "" end) as $sid |
              (if ($ib.obfs.type // "") == "salamander" then ($ib.obfs.password // "") else "" end) as $obfs |
              [$idx, $tag, $proto, $port, $net, $sec, $wspath, $cred, $flow, $sni, $priv, $sid, $clients, $obfs] | map(tostring | gsub("\\|"; "")) | join("|")
            ' "$1"
            ;;
        get)
            json_exec list "$1" | awk -F'|' -v i="$2" '$1 == i { print; exit }'
            ;;
        port_used)
            _excl="${3:-}"
            jq -e --arg p "$2" --arg ex "$_excl" '
              [(.inbounds // []) | to_entries[] | select(($ex == "" or (.key | tostring) != $ex) and ((.value.listen_port | tostring) == $p))] | length > 0
            ' "$1" >/dev/null 2>&1
            ;;
        tag_used)
            jq -e --arg t "$2" '[(.inbounds // [])[] | select((.tag // "") == $t)] | length > 0' "$1" >/dev/null 2>&1
            ;;
        add_ws)
            _cp="${4%%\?ed=*}"; _med=""
            case "$4" in *\?ed=*) _med="${4#*\?ed=}" ;; esac
            [ -n "$_cp" ] || _cp="/"
            if [ -n "$_med" ] && [ "$_med" -gt 0 ] 2>/dev/null; then
                jq --arg tag "$2" --argjson port "$3" --arg cp "$_cp" --argjson med "$_med" --arg u "$5" '
                  .inbounds = ((.inbounds // []) + [{
                    type: "vless", tag: $tag, listen: "::", listen_port: $port,
                    users: [{uuid: $u}],
                    transport: {type: "ws", path: $cp, max_early_data: $med, early_data_header_name: "Sec-WebSocket-Protocol"},
                    multiplex: {enabled: true}
                  }])
                ' "$1" > "$6"
            else
                jq --arg tag "$2" --argjson port "$3" --arg cp "$4" --arg u "$5" '
                  .inbounds = ((.inbounds // []) + [{
                    type: "vless", tag: $tag, listen: "::", listen_port: $port,
                    users: [{uuid: $u}],
                    transport: {type: "ws", path: $cp},
                    multiplex: {enabled: true}
                  }])
                ' "$1" > "$6"
            fi
            ;;
        add_reality)
            jq --arg tag "$2" --argjson port "$3" --arg sni "$4" --arg u "$5" --arg priv "$6" --arg sid "$7" '
              .inbounds = ((.inbounds // []) + [{
                type: "vless", tag: $tag, listen: "::", listen_port: $port,
                users: [{uuid: $u, flow: "xtls-rprx-vision"}],
                tls: {enabled: true, server_name: $sni, reality: {enabled: true, handshake: {server: $sni, server_port: 443}, private_key: $priv, short_id: [$sid]}},
                multiplex: {enabled: true}
              }])
            ' "$1" > "$8"
            ;;
        mux_pending)
            jq -e '
              [(.inbounds // [])[] | select((.type // "") == "vless" and ((if (.multiplex | type) == "object" then (.multiplex.enabled // false) else false end) != true))] | length > 0
            ' "$1" >/dev/null 2>&1
            ;;
        enable_mux)
            jq '
              .inbounds = ((.inbounds // []) | map(
                if (.type // "") == "vless" then
                  .multiplex = ((if (.multiplex | type) == "object" then .multiplex else {} end) + {enabled: true})
                else . end
              ))
            ' "$1" > "$2"
            ;;
        add_hy2)
            if [ -n "$7" ]; then
                jq --arg tag "$2" --argjson port "$3" --arg pw "$4" --arg crt "$5" --arg key "$6" --arg obfs "$7" '
                  .inbounds = ((.inbounds // []) + [{
                    type: "hysteria2", tag: $tag, listen: "::", listen_port: $port,
                    users: [{password: $pw}],
                    obfs: {type: "salamander", password: $obfs},
                    tls: {enabled: true, alpn: ["h3"], certificate_path: $crt, key_path: $key}
                  }])
                ' "$1" > "$8"
            else
                jq --arg tag "$2" --argjson port "$3" --arg pw "$4" --arg crt "$5" --arg key "$6" '
                  .inbounds = ((.inbounds // []) + [{
                    type: "hysteria2", tag: $tag, listen: "::", listen_port: $port,
                    users: [{password: $pw}],
                    tls: {enabled: true, alpn: ["h3"], certificate_path: $crt, key_path: $key}
                  }])
                ' "$1" > "$8"
            fi
            ;;
        patch)
            _idx="$2"; _field="$3"; _val="$4"; _out="$5"
            case "$_field" in
                port)
                    jq --argjson i "$_idx" --argjson p "$_val" '.inbounds[$i].listen_port = $p' "$1" > "$_out"
                    ;;
                wspath)
                    _cp="${_val%%\?ed=*}"; _med=""
                    case "$_val" in *\?ed=*) _med="${_val#*\?ed=}" ;; esac
                    [ -n "$_cp" ] || _cp="/"
                    if [ -n "$_med" ] && [ "$_med" -gt 0 ] 2>/dev/null; then
                        jq --argjson i "$_idx" --arg cp "$_cp" --argjson med "$_med" '
                          .inbounds[$i].transport = {type: "ws", path: $cp, max_early_data: $med, early_data_header_name: "Sec-WebSocket-Protocol"}
                        ' "$1" > "$_out"
                    else
                        jq --argjson i "$_idx" --arg cp "$_val" '
                          .inbounds[$i].transport = {type: "ws", path: $cp}
                        ' "$1" > "$_out"
                    fi
                    ;;
                sni)
                    jq --argjson i "$_idx" --arg s "$_val" '
                      .inbounds[$i].tls.server_name = $s |
                      if (.inbounds[$i].tls.reality.enabled // false) == true then
                        .inbounds[$i].tls.reality.handshake.server = $s | .inbounds[$i].tls.reality.handshake.server_port = 443
                      else . end
                    ' "$1" > "$_out"
                    ;;
                uuid)
                    _cnt=$(jq -r --argjson i "$_idx" '(.inbounds[$i].users // []) | length' "$1")
                    [ "${_cnt:-0}" -le 1 ] || return 2
                    jq --argjson i "$_idx" --arg u "$_val" '.inbounds[$i].users[0].uuid = $u' "$1" > "$_out"
                    ;;
                password)
                    _cnt=$(jq -r --argjson i "$_idx" '(.inbounds[$i].users // []) | length' "$1")
                    [ "${_cnt:-0}" -le 1 ] || return 2
                    jq --argjson i "$_idx" --arg p "$_val" '.inbounds[$i].users[0].password = $p' "$1" > "$_out"
                    ;;
                reality_keys)
                    _priv="${_val%%|*}"; _sid="${_val#*|}"
                    jq --argjson i "$_idx" --arg priv "$_priv" --arg sid "$_sid" '
                      .inbounds[$i].tls.reality.private_key = $priv | .inbounds[$i].tls.reality.short_id = [$sid]
                    ' "$1" > "$_out"
                    ;;
                ws_tls)
                    _crt="${_val%%|*}"; _key="${_val#*|}"
                    jq --argjson i "$_idx" --arg crt "$_crt" --arg key "$_key" '
                      .inbounds[$i].tls = {enabled: true, certificate_path: $crt, key_path: $key}
                    ' "$1" > "$_out"
                    ;;
                hy2_obfs)
                    if [ -n "$_val" ]; then
                        jq --argjson i "$_idx" --arg o "$_val" '.inbounds[$i].obfs = {type: "salamander", password: $o}' "$1" > "$_out"
                    else
                        jq --argjson i "$_idx" 'del(.inbounds[$i].obfs)' "$1" > "$_out"
                    fi
                    ;;
                hy2_cert)
                    _crt="${_val%%|*}"; _key="${_val#*|}"
                    jq --argjson i "$_idx" --arg crt "$_crt" --arg key "$_key" '
                      .inbounds[$i].tls = {enabled: true, alpn: ["h3"], certificate_path: $crt, key_path: $key}
                    ' "$1" > "$_out"
                    ;;
                *) return 3 ;;
            esac
            ;;
        delete)
            jq --argjson i "$2" 'del(.inbounds[$i])' "$1" > "$3"
            ;;
        *)
            return 4
            ;;
    esac
}

safe_apply_patch() {
    _tmp="$1"
    [ -f "$_tmp" ] || return 1
    if [ -x "$CORE_BIN" ]; then
        if ! "$CORE_BIN" check -c "$_tmp" >/dev/null 2>&1; then
            err "❌ 配置校验失败，已自动回滚未生效！详细错误："
            "$CORE_BIN" check -c "$_tmp" 2>&1 || true
            rm -f "$_tmp"
            return 1
        fi
    fi
    if [ -f "$CONF_FILE" ]; then
        cp -a "$CONF_FILE" "${CONF_FILE}.bak.$(date +%Y%m%d%H%M%S)" 2>/dev/null || true
        ls -1t "${CONF_FILE}".bak.* 2>/dev/null | sed -n '6,$p' | xargs -r rm -f 2>/dev/null || true
    fi
    mv -f "$_tmp" "$CONF_FILE"
    chmod 644 "$CONF_FILE"
    return 0
}

# === [module: 25_sni_pool.sh] ===
# ------------------------------------------------------------------------------
# Reality SNI 备选池与 TLS 1.3 + H2 探活优选
# 扩展方式：在下方 REALITY_SNI_POOL 中每行添加一个域名，重新运行 scripts/build.sh 即可
# ------------------------------------------------------------------------------
REALITY_SNI_POOL='
mmrrc.ucdavis.edu
'

list_sni_pool() {
    printf '%s\n' "$REALITY_SNI_POOL" | sed 's/#.*$//' | tr -d ' \t\r' | grep -v '^$'
}

probe_sni_host() {
    _host="$1"
    if ! command -v curl >/dev/null 2>&1; then
        echo "fail|无curl"
        return 1
    fi
    _res=$(curl -sILm 4 --tlsv1.3 --http2 -o /dev/null \
        -w '%{http_code} %{http_version} %{time_appconnect}' \
        "https://${_host}/" 2>/dev/null || true)
    _code=$(printf '%s' "$_res" | awk '{print $1}')
    _ver=$(printf '%s' "$_res" | awk '{print $2}')
    _t=$(printf '%s' "$_res" | awk '{print $3}')
    case "$_code" in
        [1-5][0-9][0-9])
            _ms=$(awk -v t="${_t:-0}" 'BEGIN{printf "%d", t * 1000}')
            if [ "$_ver" = "2" ] || [ "$_ver" = "2.0" ]; then
                echo "ok|${_ms}|h2"
                return 0
            fi
            echo "warn|${_ms}|http${_ver:-?}"
            return 0
            ;;
        *)
            echo "fail|0|timeout"
            return 1
            ;;
    esac
}

# 交互选择 Reality SNI，成功将域名写入 SELECTED_SNI
select_reality_sni() {
    SELECTED_SNI=""
    _pool=$(list_sni_pool)
    _cnt=$(printf '%s\n' "$_pool" | grep -c . 2>/dev/null || echo 0)

    menu_title "Reality SNI · ${_cnt} 个候选域名"
    menu_option 1 "探测 TLS 1.3 / H2 连通性和延迟"
    menu_option 2 "从候选列表选择，不测速"
    menu_option 3 "手动输入域名"
    menu_option 0 "取消"
    ask "请选择 [0-3] (回车默认 1): "
    case "${REPLY:-1}" in
        1)
            echo ""
            info "🔍 正在逐一探测备选池域名（TLS 1.3 + HTTP/2）..."
            _i=0
            _best=""
            _best_ms=999999
            _cands=""
            for _h in $_pool; do
                _i=$((_i + 1))
                _r=$(probe_sni_host "$_h")
                _st="${_r%%|*}"
                _rest="${_r#*|}"
                _ms="${_rest%%|*}"
                _proto="${_rest#*|}"
                if [ "$_st" = "ok" ]; then
                    printf " [%d] %-28s -> ${C_G}✅ 可用${C_N} (%sms, %s)\n" "$_i" "$_h" "$_ms" "$_proto"
                    if [ "${_ms:-999999}" -lt "$_best_ms" ]; then
                        _best="$_h"
                        _best_ms="$_ms"
                    fi
                elif [ "$_st" = "warn" ]; then
                    printf " [%d] %-28s -> ${C_Y}⚠️ 非H2${C_N} (%sms, %s)\n" "$_i" "$_h" "$_ms" "$_proto"
                else
                    printf " [%d] %-28s -> ${C_R}❌ 不可达/不支持TLS1.3${C_N}\n" "$_i" "$_h"
                fi
                _cands="${_cands}${_i}:${_h}
"
            done
            echo ""
            if [ -n "$_best" ]; then
                ask "输入序号或自定义域名 (回车使用推荐 $_best): "
                _pick="${REPLY:-$_best}"
            else
                warn "⚠️ 备选池均未通过 TLS 1.3 + H2 探测，建议手动输入其它低延迟站点。"
                ask "输入备选池序号或自定义域名 (回车取消): "
                _pick="$REPLY"
            fi
            [ -n "$_pick" ] || return 1
            case "$_pick" in
                *[!0-9]*)
                    valid_domain "$_pick" || { err "❌ 域名格式不正确: $_pick"; return 1; }
                    SELECTED_SNI="$_pick"
                    ;;
                *)
                    SELECTED_SNI=$(printf '%s' "$_cands" | awk -F: -v n="$_pick" '$1==n{print $2; exit}')
                    [ -n "$SELECTED_SNI" ] || { err "❌ 序号不存在"; return 1; }
                    ;;
            esac
            ;;
        2)
            _i=0
            for _h in $_pool; do
                _i=$((_i + 1))
                menu_option "$_i" "$_h"
            done
            ask "请选择序号 [1-${_i}] (回车默认 1): "
            _n="${REPLY:-1}"
            SELECTED_SNI=$(printf '%s\n' "$_pool" | sed -n "${_n}p")
            [ -n "$SELECTED_SNI" ] || { err "❌ 无效序号"; return 1; }
            ;;
        3)
            ask "请输入自定义 SNI 域名 (如 www.example.com): "
            valid_domain "$REPLY" || { err "❌ 域名格式不正确"; return 1; }
            SELECTED_SNI="$REPLY"
            if command -v curl >/dev/null 2>&1; then
                _r=$(probe_sni_host "$SELECTED_SNI")
                case "$_r" in
                    ok\|*) info "✅ 探测通过: $SELECTED_SNI (${_r#*|})" ;;
                    *) warn "⚠️ 该域名在本机未通过 TLS 1.3 + H2 探测 ($_r)，若后续握手失败可再修改 SNI。" ;;
                esac
            fi
            ;;
        *)
            return 1
            ;;
    esac
    return 0
}

# === [module: 30_service.sh] ===
# ------------------------------------------------------------------------------
# 服务管理、核心下载、GOMEMLIMIT 自适应、自签证书与 Reality 密钥映射
# ------------------------------------------------------------------------------
install_sbox_deps() {
    if command -v curl >/dev/null 2>&1 && command -v tar >/dev/null 2>&1; then
        return 0
    fi
    install_pkg curl tar ca-certificates
}

ensure_openssl() {
    command -v openssl >/dev/null 2>&1 && return 0
    info "📦 正在安装 openssl 以生成自签证书..."
    install_pkg openssl
}

# 按容器 cgroup 内存上限或系统总内存计算约 50% 的 GOMEMLIMIT（小内存防 OOM）
calc_gomemlimit() {
    _bytes=""
    if [ -r /sys/fs/cgroup/memory.max ]; then
        _raw=$(cat /sys/fs/cgroup/memory.max 2>/dev/null || true)
        case "$_raw" in ''|*[!0-9]*) ;; *) _bytes="$_raw" ;; esac
    elif [ -r /sys/fs/cgroup/memory/memory.limit_in_bytes ]; then
        _raw=$(cat /sys/fs/cgroup/memory/memory.limit_in_bytes 2>/dev/null || true)
        case "$_raw" in ''|*[!0-9]*) ;; *) _bytes="$_raw" ;; esac
    fi

    _mib=0
    if [ -n "$_bytes" ] && [ "$_bytes" -gt 0 ] 2>/dev/null; then
        _mib=$((_bytes / 1048576))
    fi
    if [ "$_mib" -le 0 ] || [ "$_mib" -gt 131072 ]; then
        _kb=$(awk '/^MemTotal:/{print $2; exit}' /proc/meminfo 2>/dev/null || echo 0)
        [ "${_kb:-0}" -gt 0 ] && _mib=$((_kb / 1024))
    fi

    if [ "$_mib" -gt 0 ] && [ "$_mib" -le 192 ]; then
        command -v warp_load_mode_env >/dev/null 2>&1 && warp_load_mode_env
        if [ "${WARP_MODE:-}" = "masque" ]; then
            echo "54MiB"
        else
            _half=$((_mib / 2))
            [ "$_half" -ge 48 ] || _half=48
            echo "${_half}MiB"
        fi
    elif [ "$_mib" -gt 192 ] && [ "$_mib" -le 1024 ]; then
        _half=$((_mib / 2))
        [ "$_half" -ge 48 ] || _half=48
        echo "${_half}MiB"
    fi
}

write_service() {
    _gomem=$(calc_gomemlimit)
    case "$INIT" in
        systemd)
            {
                cat <<'EOF'
[Unit]
Description=sing-box service
After=network.target nss-lookup.target

[Service]
Type=simple
User=root
EOF
                [ -n "$_gomem" ] && echo "Environment=\"GOMEMLIMIT=${_gomem}\""
                cat <<'EOF'
ExecStart=/usr/local/bin/sing-box run -c /etc/sing-box/config.json
Restart=on-failure
RestartSec=3
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF
            } > /etc/systemd/system/sing-box.service
            systemctl daemon-reload
            systemctl enable sing-box >/dev/null 2>&1
            ;;
        openrc)
            {
                echo '#!/sbin/openrc-run'
                echo 'name="sing-box"'
                echo 'description="sing-box service"'
                [ -n "$_gomem" ] && echo "export GOMEMLIMIT=\"${_gomem}\""
                cat <<'EOF'
command="/usr/local/bin/sing-box"
command_args="run -c /etc/sing-box/config.json"
supervisor="supervise-daemon"
respawn_delay=3
respawn_max=0
pidfile="/run/sing-box.pid"
output_log="/var/log/sing-box.log"
error_log="/var/log/sing-box.log"

depend() {
    need net
    after firewall
}

start_pre() {
    if [ -f /var/log/sing-box.log ] && [ "$(wc -c < /var/log/sing-box.log)" -gt 5242880 ]; then
        : > /var/log/sing-box.log
    fi
    return 0
}
EOF
            } > /etc/init.d/sing-box
            chmod +x /etc/init.d/sing-box
            rc-update add sing-box default >/dev/null 2>&1

            mkdir -p /etc/local.d
            cat > /etc/local.d/sing-box.start <<'EOF'
#!/bin/sh
sleep 1
rc-service sing-box status >/dev/null 2>&1 || rc-service sing-box restart
EOF
            chmod +x /etc/local.d/sing-box.start
            rc-update add local default >/dev/null 2>&1
            _openrc_install_logrotate
            ;;
        *)
            warn "⚠️ 未检测到 systemd 或 OpenRC，将以 nohup 后台方式运行（重启后需手动执行 sbox -> [4] 服务与核心 启动）"
            ;;
    esac
}

svc() {
    case "$INIT" in
        systemd)
            systemctl "$1" sing-box
            ;;
        openrc)
            rc-service sing-box "$1"
            ;;
        *)
            case "$1" in
                stop)
                    pkill -x sing-box 2>/dev/null || killall sing-box 2>/dev/null || true
                    ;;
                start|restart)
                    pkill -x sing-box 2>/dev/null || killall sing-box 2>/dev/null || true
                    sleep 1
                    _gomem=$(calc_gomemlimit)
                    if [ -n "$_gomem" ]; then
                        GOMEMLIMIT="$_gomem" nohup "$CORE_BIN" run -c "$CONF_FILE" >>"$LOG_FILE" 2>&1 &
                    else
                        nohup "$CORE_BIN" run -c "$CONF_FILE" >>"$LOG_FILE" 2>&1 &
                    fi
                    ;;
                status)
                    core_pid >/dev/null
                    ;;
            esac
            ;;
    esac
}

show_log() {
    _n="${1:-50}"
    if [ "$INIT" = "systemd" ]; then
        journalctl -u sing-box -n "$_n" --no-pager 2>/dev/null
    elif [ -f "$LOG_FILE" ]; then
        tail -n "$_n" "$LOG_FILE"
    else
        warn "暂无日志文件: $LOG_FILE"
    fi
}

restart_and_check() {
    svc restart >/dev/null 2>&1
    sleep 1
    if core_pid >/dev/null; then
        info "✅ sing-box 已重启并正常运行"
        return 0
    fi
    err "❌ sing-box 启动失败，最近日志："
    show_log 20
    return 1
}

fetch_latest_singbox_ver() {
    if [ -n "${SINGBOX_VER:-}" ]; then
        printf '%s\n' "${SINGBOX_VER#v}"
        return 0
    fi
    _eff=$(curl -fsSLI -o /dev/null -w '%{url_effective}' --max-time 8 "${GH_PROXY}https://github.com/SagerNet/sing-box/releases/latest" 2>/dev/null || true)
    _ver=$(printf '%s' "$_eff" | sed -n 's|.*/tag/v\?\([^/?#]*\).*|\1|p')
    if [ -z "$_ver" ]; then
        _ver=$(curl -fsSL --max-time 8 "https://api.github.com/repos/SagerNet/sing-box/releases/latest" 2>/dev/null | sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"v\?\([^"]*\)".*/\1/p' | head -n1)
    fi
    if [ -z "$_ver" ]; then
        _ver=$(curl -fsSL --max-time 10 "https://formulae.brew.sh/api/formula/sing-box.json" 2>/dev/null | sed -n 's/.*"stable"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n1)
    fi
    printf '%s\n' "$_ver"
}

download_core() {
    case "$(uname -m)" in
        x86_64|amd64)  SARCH="amd64" ;;
        aarch64|arm64) SARCH="arm64" ;;
        *) err "❌ 不支持的系统架构: $(uname -m)"; return 1 ;;
    esac
    _ver=$(fetch_latest_singbox_ver)
    [ -n "$_ver" ] || { err "❌ 无法获取 sing-box 最新版本号（可设置 GH_PROXY 或 SINGBOX_VER 重试）"; return 1; }

    if [ -x "$CORE_BIN" ] && [ "$(core_version)" = "$_ver" ]; then
        info "✅ 当前已安装最新版 sing-box v${_ver}，无需重复下载。"
        return 0
    fi

    _libc=""
    if [ "$OS_TYPE" = "alpine" ] || ldd --version 2>&1 | grep -qi musl; then
        _libc="-musl"
    fi

    TMPD="/root/.sbox-dl.$$"
    rm -rf "$TMPD"
    mkdir -p "$TMPD"
    PKG="sing-box-${_ver}-linux-${SARCH}${_libc}"
    _rel_path="SagerNet/sing-box/releases/download/v${_ver}/${PKG}.tar.gz"
    URL="${GH_PROXY}https://github.com/${_rel_path}"
    info "⬇️  下载: $URL"
    if ! curl -fL --connect-timeout 8 --retry 1 -o "$TMPD/sbox.tar.gz" "$URL"; then
        if [ -z "${GH_PROXY:-}" ]; then
            URL="https://gh-v6.com/${_rel_path}"
            warn "⚠️ 直连 GitHub 下载失败，尝试 IPv6 加速源: $URL"
            if ! curl -fL --connect-timeout 10 --retry 2 -o "$TMPD/sbox.tar.gz" "$URL"; then
                err "❌ 下载失败（可设置 GH_PROXY 环境变量使用加速前缀后重试）"
                rm -rf "$TMPD"
                return 1
            fi
        else
            err "❌ 下载失败（可检查或更换 GH_PROXY 环境变量后重试）"
            rm -rf "$TMPD"
            return 1
        fi
    fi
    if ! tar -xzf "$TMPD/sbox.tar.gz" -C "$TMPD"; then
        err "❌ 解压失败"
        rm -rf "$TMPD"
        return 1
    fi
    _bin=$(find "$TMPD" -type f -name sing-box | head -n1)
    [ -n "$_bin" ] && chmod +x "$_bin" || { err "❌ 压缩包内未找到 sing-box"; rm -rf "$TMPD"; return 1; }
    if ! "$_bin" version >/dev/null 2>&1; then
        err "❌ 下载的核心无法执行（架构/libc 不匹配或文件损坏）："
        "$_bin" version 2>&1 || true
        rm -rf "$TMPD"
        return 1
    fi
    cp -f "$_bin" "$CORE_BIN.new" && mv -f "$CORE_BIN.new" "$CORE_BIN"
    rm -rf "$TMPD"
}

gen_uuid() {
    "$CORE_BIN" generate uuid 2>/dev/null
}

gen_rand_pass() {
    "$CORE_BIN" generate rand --hex 12 2>/dev/null
}

# 生成 Reality 密钥对并输出 "PRIV|PUB"，同时记录进 KEY_MAP 供后续导出链接
save_reality_keypair() {
    _priv="$1"
    _pub="$2"
    [ -n "$_priv" ] && [ -n "$_pub" ] || return 0
    mkdir -p "$CONF_DIR"
    [ -f "$KEY_MAP" ] || echo "{}" > "$KEY_MAP"
    if command -v python3 >/dev/null 2>&1 && python3 -c 'import json,sys' >/dev/null 2>&1; then
        python3 - "$KEY_MAP" "$_priv" "$_pub" <<'PY'
import json, sys
p, k, v = sys.argv[1:4]
try:
    with open(p, "r", encoding="utf-8") as f:
        d = json.load(f)
except Exception:
    d = {}
d[k] = v
with open(p, "w", encoding="utf-8") as f:
    json.dump(d, f, indent=2)
    f.write("\n")
PY
    elif command -v jq >/dev/null 2>&1; then
        _tmp="$KEY_MAP.tmp.$$"
        jq --arg k "$_priv" --arg v "$_pub" '.[$k] = $v' "$KEY_MAP" > "$_tmp" && mv -f "$_tmp" "$KEY_MAP"
    fi
}

gen_x25519_pair() {
    _raw=$("$CORE_BIN" generate reality-keypair 2>/dev/null || true)
    _pair=$(printf '%s\n' "$_raw" | awk -F'[:=]' '
        {
            k = tolower($1); gsub(/[ \t\r()]/, "", k)
            v = $2; gsub(/^[ \t]+|[ \t\r]+$/, "", v)
            if (k ~ /private/ && priv == "") priv = v
            else if (k ~ /public/ && pub == "") pub = v
        }
        END { printf "%s|%s\n", priv, pub }
    ')
    _priv="${_pair%%|*}"
    _pub="${_pair#*|}"
    [ -n "$_priv" ] && [ -n "$_pub" ] || return 1
    save_reality_keypair "$_priv" "$_pub"
    printf '%s|%s\n' "$_priv" "$_pub"
}

reality_pubkey_from_priv() {
    [ -f "$KEY_MAP" ] || return 1
    if command -v python3 >/dev/null 2>&1 && python3 -c 'import json,sys' >/dev/null 2>&1; then
        python3 - "$KEY_MAP" "$1" <<'PY'
import json, sys
with open(sys.argv[1], "r", encoding="utf-8") as f:
    d = json.load(f)
v = d.get(sys.argv[2], "")
if not v:
    sys.exit(1)
print(v)
PY
    elif command -v jq >/dev/null 2>&1; then
        _v=$(jq -r --arg k "$1" '.[$k] // empty' "$KEY_MAP" 2>/dev/null)
        [ -n "$_v" ] || return 1
        echo "$_v"
    else
        return 1
    fi
}

ensure_self_signed_cert() {
    _sni="${1:-deb.debian.org}"
    _crt="$2"
    _key="$3"
    ensure_openssl || return 1
    mkdir -p "$CERT_DIR"
    openssl ecparam -name prime256v1 -genkey -noout -out "$_key" >/dev/null 2>&1 || return 1
    openssl req -new -x509 -days 3650 -key "$_key" -out "$_crt" \
        -subj "/CN=${_sni}" -addext "subjectAltName=DNS:${_sni}" >/dev/null 2>&1 || \
        openssl req -new -x509 -days 3650 -key "$_key" -out "$_crt" -subj "/CN=${_sni}" >/dev/null 2>&1 || return 1
    chmod 644 "$_crt"
    chmod 600 "$_key"
}

detect_cert_cn() {
    _crt="$1"
    if [ -f "$_crt" ] && command -v openssl >/dev/null 2>&1; then
        _cn=$(openssl x509 -in "$_crt" -noout -subject 2>/dev/null | sed -n 's/.*CN[[:space:]]*=[[:space:]]*\([^,/]*\).*/\1/p' | head -n1 | tr -d ' \r\n')
        [ -n "$_cn" ] && { echo "$_cn"; return 0; }
    fi
    echo "deb.debian.org"
}

cert_sha256_fp() {
    _crt="$1"
    if [ -f "$_crt" ] && command -v openssl >/dev/null 2>&1; then
        openssl x509 -in "$_crt" -noout -fingerprint -sha256 2>/dev/null | sed 's/.*=//; s/://g' | tr 'A-F' 'a-f' | tr -d ' \r\n'
    fi
}

is_installed() {
    [ -x "$CORE_BIN" ] && [ -f "$CONF_FILE" ]
}

install_self() {
    _self=$(readlink -f "$0" 2>/dev/null || echo "$0")
    if [ "$_self" != "$MENU_BIN" ] && [ -f "$_self" ]; then
        cp -f "$_self" "$MENU_BIN" && chmod +x "$MENU_BIN"
    fi
    ln -sf "$MENU_BIN" "$SLINK_BIN" 2>/dev/null || true
}

_openrc_logrotate_ver() {
    printf '1\n'
}

_openrc_install_logrotate() {
    mkdir -p /etc/periodic/hourly
    _lr_ver=$(_openrc_logrotate_ver)
    cat > /etc/periodic/hourly/sbox-logrotate <<EOF
#!/bin/sh
# SBOX_LOGROTATE_VER=${_lr_ver}
for _f in /var/log/sing-box.log /var/log/sbox-warp.log; do
    [ -f "\$_f" ] || continue
    _sz=\$(wc -c < "\$_f" 2>/dev/null || echo 0)
    case "\$_sz" in ''|*[!0-9]*) _sz=0 ;; esac
    if [ "\$_sz" -gt 5242880 ]; then
        _tmp="\${_f}.rot.\$\$"
        if tail -n 500 "\$_f" > "\$_tmp" 2>/dev/null; then
            cat "\$_tmp" > "\$_f" 2>/dev/null || true
        fi
        rm -f "\$_tmp"
    fi
done
EOF
    chmod +x /etc/periodic/hourly/sbox-logrotate
    if command -v rc-service >/dev/null 2>&1; then
        rc-update show default 2>/dev/null | grep -qw crond || rc-update add crond default >/dev/null 2>&1 || true
        if ! rc-service crond status >/dev/null 2>&1; then
            rc-service crond start >/dev/null 2>&1 || warn "⚠️ OpenRC crond 未运行且自动拉起失败，请手动执行 rc-service crond start 以启用每小时日志轮转"
        fi
    fi
}

_svc_file_path() {
    case "$INIT" in
        systemd) printf '/etc/systemd/system/%s.service\n' "$1" ;;
        openrc)  printf '/etc/init.d/%s\n' "$1" ;;
    esac
}

_svc_read_var() {
    _sv_f="$1"
    _sv_k="$2"
    [ -f "$_sv_f" ] || return 0
    case "$INIT" in
        systemd)
            case "$_sv_k" in
                MemoryHigh|MemoryMax)
                    sed -n "s/^${_sv_k}=\(.*\)/\1/p" "$_sv_f" 2>/dev/null | head -n1 | tr -d ' \r\n'
                    ;;
                *)
                    sed -n "s/^Environment=\"${_sv_k}=\([^\"]*\)\"/\1/p" "$_sv_f" 2>/dev/null | head -n1 | tr -d ' \r\n'
                    ;;
            esac
            ;;
        openrc)
            sed -n "s/^export ${_sv_k}=\"\([^\"]*\)\"/\1/p" "$_sv_f" 2>/dev/null | head -n1 | tr -d ' \r\n'
            ;;
    esac
}

_svc_is_enabled() {
    case "$INIT" in
        systemd) systemctl is-enabled "${1}.service" >/dev/null 2>&1 ;;
        openrc)  rc-update show default 2>/dev/null | grep -qw "$1" ;;
        *)       return 0 ;;
    esac
}

_svc_apply_one_usque() {
    _ua_svc="$1"
    _ua_role="$2"
    _ua_tier="$3"
    if [ "$_ua_role" = "backup" ]; then
        _ua_desc="sbox WARP MASQUE backup http2 (usque)"
        _ua_conf="$MASQUE_CONF_BACKUP"
        _ua_port="$MASQUE_PORT_BACKUP"
    else
        _ua_desc="sbox WARP MASQUE primary (usque)"
        _ua_conf="$MASQUE_CONF_MAIN"
        _ua_port="$MASQUE_PORT_MAIN"
    fi
    case "$INIT" in
        systemd)
            _ua_exec=$(masque_exec_args_for_role "$_ua_role" "$MASQUE_ARCH" "$_ua_port")
            masque_write_one_systemd "$_ua_svc" "$_ua_desc" "$_ua_exec" "$_ua_tier"
            systemctl daemon-reload
            systemctl enable "${_ua_svc}.service" >/dev/null 2>&1 || true
            if ! warp_is_paused; then
                systemctl restart "${_ua_svc}.service" || warn "⚠️ ${_ua_svc} 重启失败，请检查状态"
            fi
            ;;
        openrc)
            _ua_gomem=$(printf '%s' "$_ua_tier" | cut -d'|' -f1)
            _ua_gogc=$(printf '%s' "$_ua_tier" | cut -d'|' -f2)
            _ua_sub=$(masque_openrc_subargs "$_ua_role" "$MASQUE_ARCH" "$_ua_port")
            masque_write_one_openrc "$_ua_svc" "$_ua_desc" "$_ua_conf" "$_ua_sub" "$_ua_gomem" "$_ua_gogc"
            rc-update add "$_ua_svc" default >/dev/null 2>&1 || true
            if ! warp_is_paused; then
                rc-service "$_ua_svc" restart || warn "⚠️ ${_ua_svc} 重启失败，请检查状态"
            fi
            ;;
    esac
}

check_and_migrate_services() {
    case "$INIT" in
        systemd|openrc) ;;
        *) return 0 ;;
    esac

    _cm_diffs=""
    _cm_err=0
    _cm_need_sb=0
    _cm_need_sb_restart=0
    _cm_need_uq=0
    _cm_need_ub=0
    _cm_need_wd=0
    _cm_need_lr=0
    _cm_need_ut=0
    _cm_need_dw=0

    # 0. VLESS 入站服务端 multiplex 默认开启（升级后自动切换，无需确认；是否使用 mux 由客户端决定）
    #    必须先于后续 config.json 对账执行，避免对账临时文件基于旧配置覆盖本次改动
    _cm_mux_restart=0
    _cm_mux_err=0
    if [ -f "$CONF_FILE" ] && json_exec mux_pending "$CONF_FILE" >/dev/null 2>&1; then
        info "🔄 检测到 VLESS 入站未开启服务端 multiplex，正在自动切换为默认开启..."
        _cm_mx_tmp="${CONF_DIR}/config.mux.mig.$$"
        if json_exec enable_mux "$CONF_FILE" "$_cm_mx_tmp" >/dev/null 2>&1 \
            && [ -s "$_cm_mx_tmp" ] \
            && "$CORE_BIN" check -c "$_cm_mx_tmp" >/dev/null 2>&1; then
            cp -a "$CONF_FILE" "${CONF_FILE}.bak.$(date +%Y%m%d%H%M%S)" 2>/dev/null || true
            ls -1t "${CONF_FILE}".bak.* 2>/dev/null | sed -n '6,$p' | xargs -r rm -f 2>/dev/null || true
            cat "$_cm_mx_tmp" > "$CONF_FILE" && rm -f "$_cm_mx_tmp"
            info "✅ VLESS 入站已开启 multiplex（客户端开启 mux 即生效，未开启则保持普通连接）"
            _cm_mux_restart=1
        else
            rm -f "$_cm_mx_tmp"
            warn "⚠️ 开启 VLESS multiplex 失败（配置校验未通过），已保留原 config.json"
            _cm_mux_err=1
        fi
    fi

    # 1. 检查 sing-box 服务模板（仅改服务模板与自启，不触碰 config.json）
    _cm_sb_file=$(_svc_file_path "sing-box")
    if [ -f "$_cm_sb_file" ]; then
        _cm_exp_sb=$(calc_gomemlimit)
        _cm_cur_sb=$(_svc_read_var "$_cm_sb_file" "GOMEMLIMIT")
        if [ "$_cm_cur_sb" != "$_cm_exp_sb" ]; then
            _cm_diffs="${_cm_diffs}  - sing-box GOMEMLIMIT: ${_cm_cur_sb:-未设置} -> ${_cm_exp_sb:-不限制}\n"
            _cm_need_sb=1
        fi
        if ! _svc_is_enabled "sing-box"; then
            _cm_diffs="${_cm_diffs}  - sing-box 开机自启: 未启用 -> 已启用\n"
            _cm_need_sb=1
        fi
        if [ "$INIT" = "openrc" ] && { [ ! -x /etc/local.d/sing-box.start ] || ! _svc_is_enabled "local"; }; then
            _cm_diffs="${_cm_diffs}  - sing-box local 守护自启: 缺失 -> 已补全\n"
            _cm_need_sb=1
        fi
    fi

    # 1b. OpenRC 每小时日志轮转任务检查
    if [ "$INIT" = "openrc" ]; then
        _cm_lr_exp=$(_openrc_logrotate_ver)
        _cm_lr_cur=""
        [ -f /etc/periodic/hourly/sbox-logrotate ] && _cm_lr_cur=$(sed -n 's/^# SBOX_LOGROTATE_VER=//p' /etc/periodic/hourly/sbox-logrotate 2>/dev/null | head -n1 | tr -d ' \r\n')
        if [ ! -x /etc/periodic/hourly/sbox-logrotate ] || [ "$_cm_lr_cur" != "$_cm_lr_exp" ]; then
            _cm_diffs="${_cm_diffs}  - OpenRC 每小时日志轮转: 缺失或旧版 -> 已部署\n"
            _cm_need_lr=1
        elif ! rc-update show default 2>/dev/null | grep -qw crond || ! rc-service crond status >/dev/null 2>&1; then
            _cm_diffs="${_cm_diffs}  - OpenRC crond 定时服务: 未启用或未运行 -> 已启用并拉起\n"
            _cm_need_lr=1
        fi
    fi

    # 2. 检查 WARP MASQUE 服务模板（仅当 WARP_MODE=masque 时）；内核态自动无感清理历史僵尸 IPv4/IPv6 地址
    _cm_tier_main=""
    _cm_tier_bak=""
    if command -v warp_load_mode_env >/dev/null 2>&1; then
        warp_load_mode_env
        if [ "$WARP_MODE" != "masque" ] && command -v warp_prune_all_stale_addrs >/dev/null 2>&1; then
            warp_prune_all_stale_addrs 0 || true
        fi
        if [ "$WARP_MODE" = "masque" ] && command -v masque_calc_mem_tier >/dev/null 2>&1; then
            if masque_is_dual_arch; then
                _cm_tier_main=$(masque_calc_mem_tier "dual-main")
                _cm_tier_bak=$(masque_calc_mem_tier "dual-backup")
            else
                _cm_tier_main=$(masque_calc_mem_tier "single")
            fi

            _cm_uq_file=$(_svc_file_path "sbox-usque")
            if [ -f "$_cm_uq_file" ]; then
                _cm_exp_gm=$(printf '%s' "$_cm_tier_main" | cut -d'|' -f1)
                _cm_exp_gc=$(printf '%s' "$_cm_tier_main" | cut -d'|' -f2)
                _cm_exp_mh=$(printf '%s' "$_cm_tier_main" | cut -d'|' -f3)
                _cm_exp_mm=$(printf '%s' "$_cm_tier_main" | cut -d'|' -f4)
                _cm_cur_gm=$(_svc_read_var "$_cm_uq_file" "GOMEMLIMIT")
                _cm_cur_gc=$(_svc_read_var "$_cm_uq_file" "GOGC")
                [ "$_cm_cur_gm" != "$_cm_exp_gm" ] && { _cm_diffs="${_cm_diffs}  - sbox-usque GOMEMLIMIT: ${_cm_cur_gm:-未设置} -> ${_cm_exp_gm}\n"; _cm_need_uq=1; }
                [ "$_cm_cur_gc" != "$_cm_exp_gc" ] && { _cm_diffs="${_cm_diffs}  - sbox-usque GOGC: ${_cm_cur_gc:-未设置} -> ${_cm_exp_gc}\n"; _cm_need_uq=1; }
                if [ "$INIT" = "systemd" ]; then
                    _cm_cur_mh=$(_svc_read_var "$_cm_uq_file" "MemoryHigh")
                    _cm_cur_mm=$(_svc_read_var "$_cm_uq_file" "MemoryMax")
                    [ "$_cm_cur_mh" != "$_cm_exp_mh" ] && { _cm_diffs="${_cm_diffs}  - sbox-usque MemoryHigh: ${_cm_cur_mh:-未设置} -> ${_cm_exp_mh}\n"; _cm_need_uq=1; }
                    [ "$_cm_cur_mm" != "$_cm_exp_mm" ] && { _cm_diffs="${_cm_diffs}  - sbox-usque MemoryMax: ${_cm_cur_mm:-未设置} -> ${_cm_exp_mm}\n"; _cm_need_uq=1; }
                fi
                if ! _svc_is_enabled "sbox-usque"; then
                    _cm_diffs="${_cm_diffs}  - sbox-usque 开机自启: 未启用 -> 已启用\n"
                    _cm_need_uq=1
                fi
            fi

            if masque_is_dual_arch; then
                _cm_ub_file=$(_svc_file_path "sbox-usque-backup")
                if [ -f "$_cm_ub_file" ]; then
                    _cm_exp_gm2=$(printf '%s' "$_cm_tier_bak" | cut -d'|' -f1)
                    _cm_exp_gc2=$(printf '%s' "$_cm_tier_bak" | cut -d'|' -f2)
                    _cm_exp_mh2=$(printf '%s' "$_cm_tier_bak" | cut -d'|' -f3)
                    _cm_exp_mm2=$(printf '%s' "$_cm_tier_bak" | cut -d'|' -f4)
                    _cm_cur_gm2=$(_svc_read_var "$_cm_ub_file" "GOMEMLIMIT")
                    _cm_cur_gc2=$(_svc_read_var "$_cm_ub_file" "GOGC")
                    [ "$_cm_cur_gm2" != "$_cm_exp_gm2" ] && { _cm_diffs="${_cm_diffs}  - sbox-usque-backup GOMEMLIMIT: ${_cm_cur_gm2:-未设置} -> ${_cm_exp_gm2}\n"; _cm_need_ub=1; }
                    [ "$_cm_cur_gc2" != "$_cm_exp_gc2" ] && { _cm_diffs="${_cm_diffs}  - sbox-usque-backup GOGC: ${_cm_cur_gc2:-未设置} -> ${_cm_exp_gc2}\n"; _cm_need_ub=1; }
                    if [ "$INIT" = "systemd" ]; then
                        _cm_cur_mh2=$(_svc_read_var "$_cm_ub_file" "MemoryHigh")
                        _cm_cur_mm2=$(_svc_read_var "$_cm_ub_file" "MemoryMax")
                        [ "$_cm_cur_mh2" != "$_cm_exp_mh2" ] && { _cm_diffs="${_cm_diffs}  - sbox-usque-backup MemoryHigh: ${_cm_cur_mh2:-未设置} -> ${_cm_exp_mh2}\n"; _cm_need_ub=1; }
                        [ "$_cm_cur_mm2" != "$_cm_exp_mm2" ] && { _cm_diffs="${_cm_diffs}  - sbox-usque-backup MemoryMax: ${_cm_cur_mm2:-未设置} -> ${_cm_exp_mm2}\n"; _cm_need_ub=1; }
                    fi
                    if ! _svc_is_enabled "sbox-usque-backup"; then
                        _cm_diffs="${_cm_diffs}  - sbox-usque-backup 开机自启: 未启用 -> 已启用\n"
                        _cm_need_ub=1
                    fi
                fi
            fi

            # 2b. 检查 MASQUE Watchdog 脚本与服务模板
            _cm_wd_file=$(_svc_file_path "$MASQUE_WATCHDOG_SVC")
            _cm_wd_cur_ver=""
            [ -f "$MASQUE_WATCHDOG_BIN" ] && _cm_wd_cur_ver=$(sed -n 's/^# SBOX_WATCHDOG_VER=//p' "$MASQUE_WATCHDOG_BIN" 2>/dev/null | head -n1 | tr -d ' \r\n')
            if [ ! -x "$MASQUE_WATCHDOG_BIN" ] || [ "$_cm_wd_cur_ver" != "$MASQUE_WATCHDOG_VER" ] || [ ! -f "$_cm_wd_file" ] || ! _svc_is_enabled "$MASQUE_WATCHDOG_SVC"; then
                _cm_diffs="${_cm_diffs}  - ${MASQUE_WATCHDOG_SVC} 防假死守护: 缺失或旧版 -> 已部署并启用\n"
                _cm_need_wd=1
            fi

            # 2c. 检查 MASQUE 双路模式 config.json 中 sbox-warp-auto 是否已迁移为 selector 严格主备
            if masque_is_dual_arch && [ -f "$CONF_FILE" ]; then
                _cm_ut_type=$(jq -r '.outbounds[]? | select(.tag == "sbox-warp-auto") | .type // empty' "$CONF_FILE" 2>/dev/null || true)
                _cm_ut_def=$(jq -r '.outbounds[]? | select(.tag == "sbox-warp-auto") | .default // empty' "$CONF_FILE" 2>/dev/null || true)
                if [ -n "$_cm_ut_type" ] && { [ "$_cm_ut_type" != "selector" ] || [ "$_cm_ut_def" != "sbox-warp-1" ]; }; then
                    _cm_diffs="${_cm_diffs}  - MASQUE dual 出站组 sbox-warp-auto: ${_cm_ut_type} -> selector (严格主备, default=sbox-warp-1)\n"
                    _cm_need_ut=1
                fi
            fi

            # 2d. 基于 SSOT 统一对账检查 MASQUE DNS (dns-warp) 与路由托管规则 (resolve / quic / udp) 一致性
            _cm_dw_tmp=""
            if [ -f "$CONF_FILE" ] && [ "$_cm_need_ut" -eq 0 ] && command -v json_reconcile_warp_rules >/dev/null 2>&1; then
                _cm_dw_tmp="${CONF_DIR}/config.dw.mig.$$"
                if json_reconcile_warp_rules "$CONF_FILE" "$_cm_dw_tmp" "$MASQUE_ARCH" >/dev/null 2>&1; then
                    if ! json_exec diff_warp_rules "$CONF_FILE" "$_cm_dw_tmp" >/dev/null 2>&1; then
                        _cm_diffs="${_cm_diffs}  - MASQUE DNS / 路由托管规则 (dns-warp/resolve/UDP-QUIC): 参数与当前规范不一致 -> 已对齐\n"
                        _cm_need_dw=1
                    else
                        rm -f "$_cm_dw_tmp"
                        _cm_dw_tmp=""
                    fi
                else
                    rm -f "$_cm_dw_tmp"
                    _cm_dw_tmp=""
                fi
            fi
        fi
    fi

    if [ -z "$_cm_diffs" ]; then
        [ -n "${_cm_dw_tmp:-}" ] && rm -f "$_cm_dw_tmp"
        if [ "$_cm_mux_restart" -eq 1 ]; then
            restart_and_check || return 1
            return "$_cm_mux_err"
        fi
        info "✅ 服务模板已是最新，无需重启"
        return "$_cm_mux_err"
    fi

    warn "⚠️ 检测到旧版服务模板参数差异："
    printf '%b' "$_cm_diffs"
    ask "是否立即同步服务模板并重启受影响的服务？[Y/n]: "
    case "$(printf '%s' "$REPLY" | tr -d ' \t\r')" in
        n|N)
            [ -n "${_cm_dw_tmp:-}" ] && rm -f "$_cm_dw_tmp"
            [ "$_cm_mux_restart" -eq 1 ] && { restart_and_check || true; }
            info "ℹ️ 已跳过服务模板同步"
            return 1
            ;;
    esac

    _cm_err="$_cm_mux_err"
    [ "$_cm_mux_restart" -eq 1 ] && _cm_need_sb_restart=1
    if [ "$_cm_need_sb" -eq 1 ]; then
        info "🔄 正在同步 sing-box 服务模板..."
        write_service || _cm_err=1
        _cm_need_sb_restart=1
    fi
    if [ "$_cm_need_lr" -eq 1 ]; then
        info "🔄 正在部署 OpenRC 每小时日志轮转..."
        _openrc_install_logrotate || _cm_err=1
    fi
    if [ "$_cm_need_ut" -eq 1 ]; then
        info "🔄 正在迁移 config.json 中 MASQUE dual 出站组为 selector 严格主备并同步托管规则..."
        _cm_ut_tmp="${CONF_DIR}/config.ut.mig.$$"
        if masque_build_singbox_config "$_cm_ut_tmp" >/dev/null 2>&1 \
            && "$CORE_BIN" check -c "$_cm_ut_tmp" >/dev/null 2>&1; then
            mv -f "$_cm_ut_tmp" "$CONF_FILE"
            chmod 600 "$CONF_FILE" 2>/dev/null || true
            _cm_need_sb_restart=1
        else
            rm -f "$_cm_ut_tmp"
            warn "⚠️ 迁移 MASQUE dual 出站组失败，已保留原 config.json"
            _cm_err=1
        fi
    fi
    if [ "$_cm_need_dw" -eq 1 ]; then
        info "🔄 正在同步 MASQUE DNS 与路由托管规则 (dns-warp/resolve/UDP-QUIC)..."
        if [ -n "${_cm_dw_tmp:-}" ] && [ -s "$_cm_dw_tmp" ] \
            && "$CORE_BIN" check -c "$_cm_dw_tmp" >/dev/null 2>&1; then
            mv -f "$_cm_dw_tmp" "$CONF_FILE"
            chmod 600 "$CONF_FILE" 2>/dev/null || true
            _cm_need_sb_restart=1
        else
            [ -n "${_cm_dw_tmp:-}" ] && rm -f "$_cm_dw_tmp"
            warn "⚠️ 同步 MASQUE DNS/路由托管规则失败，已保留原 config.json"
            _cm_err=1
        fi
    fi
    if [ "$_cm_need_sb_restart" -eq 1 ]; then
        restart_and_check || _cm_err=1
    fi
    if [ "$_cm_need_uq" -eq 1 ]; then
        info "🔄 正在同步 sbox-usque 服务模板..."
        _svc_apply_one_usque "sbox-usque" "main" "$_cm_tier_main" || _cm_err=1
    fi
    if [ "$_cm_need_ub" -eq 1 ]; then
        info "🔄 正在同步 sbox-usque-backup 服务模板..."
        _svc_apply_one_usque "sbox-usque-backup" "backup" "$_cm_tier_bak" || _cm_err=1
    fi
    if [ "$_cm_need_wd" -eq 1 ]; then
        info "🔄 正在同步 ${MASQUE_WATCHDOG_SVC} 防假死守护..."
        masque_write_watchdog_script || _cm_err=1
        masque_write_watchdog_service || _cm_err=1
        if [ "$INIT" = "systemd" ]; then
            systemctl daemon-reload >/dev/null 2>&1 || true
            systemctl enable "${MASQUE_WATCHDOG_SVC}.service" >/dev/null 2>&1 || true
            if ! warp_is_paused; then
                systemctl restart "${MASQUE_WATCHDOG_SVC}.service" >/dev/null 2>&1 || _cm_err=1
            fi
        elif [ "$INIT" = "openrc" ]; then
            rc-update add "$MASQUE_WATCHDOG_SVC" default >/dev/null 2>&1 || true
            if ! warp_is_paused; then
                rc-service "$MASQUE_WATCHDOG_SVC" restart >/dev/null 2>&1 || _cm_err=1
            fi
        fi
    fi
    [ "$_cm_err" -eq 0 ] && info "✅ 服务模板同步完成" || warn "⚠️ 部分服务模板同步未完全成功，请稍后重试"
    return "$_cm_err"
}

# === [module: 40_nodes.sh] ===
# ------------------------------------------------------------------------------
# sing-box 多入站管理：Hysteria2 / VLESS+WS / VLESS+Reality 增删改查与链接导出
# ------------------------------------------------------------------------------
load_strategy() {
    if [ -f "$CONF_FILE" ]; then
        _s=$(json_exec get_strategy "$CONF_FILE" 2>/dev/null || true)
        [ -n "$_s" ] && STRATEGY="$_s"
    fi
    [ -n "$STRATEGY" ] || STRATEGY="AsIs"
}

sync_compat_env() {
    [ -f "$CONF_FILE" ] || return 0
    load_strategy
    mkdir -p "$CONF_DIR"
    cat > "$NODE_ENV" <<EOF
STRATEGY='${STRATEGY}'
EOF
    chmod 600 "$NODE_ENV"
}

next_auto_tag() {
    _prefix="$1"
    _n=1
    while [ "$_n" -le 999 ]; do
        _cand="${_prefix}-${_n}"
        if ! json_exec tag_used "$CONF_FILE" "$_cand" 2>/dev/null; then
            echo "$_cand"
            return 0
        fi
        _n=$((_n + 1))
    done
    echo "${_prefix}-$$"
}

# 解析一行 14 列数据到 SEL_* 变量（关闭 glob 防止 ? 或 * 触发路径展开）
parse_node_row() {
    _old_ifs="$IFS"
    set -f
    IFS='|'
    set -- $1
    IFS="$_old_ifs"
    set +f
    SEL_IDX="$1"
    SEL_TAG="$2"
    SEL_PROTO="$3"
    SEL_PORT="$4"
    SEL_NET="$5"
    SEL_SEC="$6"
    SEL_WSPATH="$7"
    SEL_CRED="$8"
    SEL_FLOW="$9"
    shift 9
    SEL_SNI="$1"
    SEL_PRIV="$2"
    SEL_SID="$3"
    SEL_CLIENTS="$4"
    SEL_OBFS="$5"
}

node_summary_line() {
    _no="$1"
    parse_node_row "$2"
    _dtag="${SEL_TAG:-(默认无tag)}"
    if [ "$SEL_PROTO" = "hysteria2" ]; then
        _obfs_tag=$([ -n "$SEL_OBFS" ] && echo " | 混淆:salamander" || echo "")
        printf " [%d] %-16s | Hysteria2     | UDP:%-5s | 自签TLS%s\n" "$_no" "$_dtag" "$SEL_PORT" "$_obfs_tag"
    elif [ "$SEL_PROTO" = "vless" ] && [ "$SEL_NET" = "ws" ]; then
        _tlabel=$([ "$SEL_SEC" = "tls" ] && echo "TLS" || echo "明文")
        printf " [%d] %-16s | VLESS+WS      | TCP:%-5s | 路径:%s | %s\n" "$_no" "$_dtag" "$SEL_PORT" "$SEL_WSPATH" "$_tlabel"
    elif [ "$SEL_PROTO" = "vless" ] && [ "$SEL_SEC" = "reality" ]; then
        printf " [%d] %-16s | VLESS+Reality | TCP:%-5s | SNI:%s\n" "$_no" "$_dtag" "$SEL_PORT" "${SEL_SNI:-未设置}"
    else
        printf " [%d] %-16s | %-13s | 端口:%-5s | %s/%s\n" "$_no" "$_dtag" "$SEL_PROTO" "$SEL_PORT" "${SEL_NET:--}" "${SEL_SEC:--}"
    fi
}

list_nodes_brief() {
    [ -f "$CONF_FILE" ] || { echo " (暂无配置文件)"; return 1; }
    _rows=$(json_exec list "$CONF_FILE" 2>/dev/null || true)
    if [ -z "$_rows" ]; then
        echo " (当前未配置任何业务入站节点，可选择新增节点)"
        return 1
    fi
    _n=0
    printf '%s\n' "$_rows" | while IFS= read -r _row; do
        [ -n "$_row" ] || continue
        _n=$((_n + 1))
        node_summary_line "$_n" "$_row"
    done
    return 0
}

# 交互式选择节点，filter: all | ws；选中后填充 SEL_* 变量
pick_node() {
    _filter="${1:-all}"
    _rows=$(json_exec list "$CONF_FILE" 2>/dev/null || true)
    [ -n "$_rows" ] || { warn "⚠️ 当前没有任何业务节点。"; return 1; }

    _matched=""
    _n=0
    _ifs_old="$IFS"
    set -f
    IFS='
'
    for _row in $_rows; do
        [ -n "$_row" ] || continue
        parse_node_row "$_row"
        if [ "$_filter" = "ws" ]; then
            [ "$SEL_PROTO" = "vless" ] && [ "$SEL_NET" = "ws" ] && [ "$SEL_SEC" != "reality" ] || continue
        fi
        _n=$((_n + 1))
        node_summary_line "$_n" "$_row"
        _matched="${_matched}${_row}
"
    done
    IFS="$_ifs_old"
    set +f

    if [ "$_n" -eq 0 ]; then
        warn "⚠️ 没有符合条件的节点。"
        return 1
    fi

    if [ "$_n" -eq 1 ]; then
        _pick=1
    else
        ask "请选择节点序号 [1-${_n}] (0 取消): "
        _pick="$REPLY"
        [ "$_pick" = "0" ] || [ -z "$_pick" ] && return 1
    fi
    case "$_pick" in ''|*[!0-9]*) err "❌ 输入无效"; return 1 ;; esac
    [ "$_pick" -ge 1 ] && [ "$_pick" -le "$_n" ] || { err "❌ 序号超出范围"; return 1; }

    _chosen=$(printf '%s' "$_matched" | sed -n "${_pick}p")
    [ -n "$_chosen" ] || return 1
    parse_node_row "$_chosen"
    return 0
}

print_node_link() {
    parse_node_row "$1"
    _tag_label="${SEL_TAG:-Node-${SEL_PORT}}"
    if [ -n "$IPV4" ]; then
        _host="$IPV4"
    elif [ -n "$IPV6" ]; then
        _host="[$IPV6]"
    else
        _host="你的公网IP"
    fi

    if [ "$SEL_PROTO" = "hysteria2" ]; then
        _sni="${SEL_SNI:-$(detect_cert_cn "$SEL_WSPATH")}"
        _fp=$(cert_sha256_fp "$SEL_WSPATH" || true)
        _extra=""
        [ -n "$_fp" ] && _extra="${_extra}&pinSHA256=${_fp}"
        [ -n "$SEL_OBFS" ] && _extra="${_extra}&obfs=salamander&obfs-password=${SEL_OBFS}"
        echo "【${_tag_label} | Hysteria2 | UDP端口:${SEL_PORT} | SNI:${_sni}$( [ -n "$SEL_OBFS" ] && echo " | 混淆:salamander" )】"
        echo "  客户端链接: hy2://${SEL_CRED}@${_host}:${SEL_PORT}?sni=${_sni}&insecure=1${_extra}#${_tag_label}"
        [ -n "$_fp" ] && echo "  证书指纹  : $_fp"
        echo "  NAT提示   : 请确保面板已同时放行并映射 UDP ${SEL_PORT}。"
    elif [ "$SEL_PROTO" = "vless" ] && [ "$SEL_NET" = "ws" ]; then
        _encpath=$(printf '%s' "$SEL_WSPATH" | sed 's/\//%2F/g; s/?/%3F/g; s/=/%3D/g; s/&/%26/g')
        echo "【${_tag_label} | VLESS+WS | TCP端口:${SEL_PORT} | 路径:${SEL_WSPATH} | 安全:$( [ "$SEL_SEC" = "tls" ] && echo "TLS" || echo "明文" )】"
        if [ "$SEL_SEC" = "tls" ]; then
            echo "  直连(NAT改映射端口): vless://${SEL_CRED}@${_host}:${SEL_PORT}?encryption=none&security=tls&allowInsecure=1&type=ws&path=${_encpath}#${_tag_label}-Direct-TLS"
        else
            echo "  直连(NAT改映射端口): vless://${SEL_CRED}@${_host}:${SEL_PORT}?encryption=none&security=none&type=ws&path=${_encpath}#${_tag_label}-Direct"
        fi
        echo "  套CF CDN(换你域名) : vless://${SEL_CRED}@你的域名:443?encryption=none&security=tls&sni=你的域名&fp=chrome&type=ws&host=你的域名&path=${_encpath}#${_tag_label}-CF"
        if [ "$SEL_SEC" != "tls" ] && is_tls_port_risk "$SEL_PORT"; then
            warn "  ⚠️ 提示: 当前明文 WS 监听端口为 ${SEL_PORT}，直接套 CF 回源该端口会报 525（请改用 80/8080 等端口或开启 TLS）。"
        fi
    elif [ "$SEL_PROTO" = "vless" ] && [ "$SEL_SEC" = "reality" ]; then
        _pub=$(reality_pubkey_from_priv "$SEL_PRIV" 2>/dev/null || true)
        echo "【${_tag_label} | VLESS+Reality | TCP端口:${SEL_PORT} | SNI:${SEL_SNI}】"
        if [ -n "$_pub" ]; then
            echo "  直连链接: vless://${SEL_CRED}@${_host}:${SEL_PORT}?encryption=none&flow=${SEL_FLOW:-xtls-rprx-vision}&security=reality&sni=${SEL_SNI}&fp=chrome&pbk=${_pub}&sid=${SEL_SID}&type=tcp&headerType=none#${_tag_label}"
            echo "  中转提示: 将链接中的 ${_host}:${SEL_PORT} 替换为 中转机IP:中转端口，其余参数不变。"
        else
            warn "  ⚠️ 未在本地映射表中找到公钥（若是手动导入配置请在 ${KEY_MAP} 补充）。UUID=${SEL_CRED} SID=${SEL_SID}"
        fi
    else
        echo "【${_tag_label} | 协议:${SEL_PROTO} | 端口:${SEL_PORT} | 传输:${SEL_NET}/${SEL_SEC}】"
    fi
    echo ""
}

show_links_menu() {
    [ -n "$IPV4$IPV6" ] || detect_ip
    load_strategy
    _rows=$(json_exec list "$CONF_FILE" 2>/dev/null || true)
    if [ -z "$_rows" ]; then
        warn "⚠️ 当前没有可导出的节点。"
        return 1
    fi

    line
    echo "          sing-box 多入站节点链接 (全局解析: $(strategy_label "$STRATEGY"))"
    line
    _ifs_old="$IFS"
    set -f
    IFS='
'
    for _row in $_rows; do
        [ -n "$_row" ] || continue
        print_node_link "$_row"
    done
    IFS="$_ifs_old"
    set +f
    if [ -n "$WARP_IPV4$WARP_IPV6" ]; then
        echo "提示: 检测到 WARP，已自动绕过 WARP 获取真实公网 IP；直连与中转请直接使用以上链接。"
    fi
    line
}

prompt_unique_port() {
    _default="$1"
    _exclude_idx="${2:-}"
    while true; do
        if [ -n "$_default" ]; then
            ask "监听端口 [1-65535] (回车默认 $_default): "
            _p="${REPLY:-$_default}"
        else
            ask "监听端口 [1-65535]: "
            _p="$REPLY"
        fi
        valid_port "$_p" || { err "❌ 端口不合法: $_p"; continue; }
        if json_exec port_used "$CONF_FILE" "$_p" "$_exclude_idx"; then
            err "❌ 端口 $_p 已被本机另一个入站占用，请换一个端口！"
            continue
        fi
        PICKED_PORT="$_p"
        return 0
    done
}

prompt_unique_tag() {
    _prefix="$1"
    _def=$(next_auto_tag "$_prefix")
    while true; do
        ask "节点名称 tag (字母/数字/_/-，回车默认 $_def): "
        _t="${REPLY:-$_def}"
        valid_tag "$_t" || { err "❌ tag 不合法（仅支持 1-32 位字母/数字/_/-）"; continue; }
        if json_exec tag_used "$CONF_FILE" "$_t"; then
            err "❌ tag '$_t' 已存在，请换一个名称！"
            continue
        fi
        PICKED_TAG="$_t"
        return 0
    done
}

add_hy2_node_flow() {
    _interactive="${1:-1}"
    if [ "$_interactive" = "1" ]; then
        prompt_unique_tag "hy2" || return 1
        prompt_unique_port "" || return 1
        ask "认证密码 (回车随机生成): "
        _pw="${REPLY:-$(gen_rand_pass)}"
        ask "自签伪装域名 SNI (回车默认 deb.debian.org): "
        _sni="${REPLY:-deb.debian.org}"
        valid_domain "$_sni" || { err "❌ 域名格式不合法: $_sni"; return 1; }
        _obfs=""
        if confirm "是否开启 salamander 混淆？（绝大多数机主推荐关闭，直接回车跳过）"; then
            ask "请输入混淆密码 (回车随机生成): "
            _obfs="${REPLY:-$(gen_rand_pass)}"
        fi
    else
        PICKED_TAG=$(next_auto_tag "hy2")
        PICKED_PORT="$2"
        _pw="${3:-$(gen_rand_pass)}"
        _sni="${4:-deb.debian.org}"
        _obfs="${5:-}"
        valid_port "$PICKED_PORT" || { err "❌ 端口不合法: $PICKED_PORT"; return 1; }
        if json_exec port_used "$CONF_FILE" "$PICKED_PORT"; then
            err "❌ 端口 $PICKED_PORT 已被占用"
            return 1
        fi
    fi

    _crt="${CERT_DIR}/${PICKED_TAG}.crt"
    _key="${CERT_DIR}/${PICKED_TAG}.key"
    ensure_self_signed_cert "$_sni" "$_crt" "$_key" || { err "❌ 生成自签证书失败"; return 1; }

    _tmp="$CONF_DIR/config.patch.json"
    rm -f "$_tmp"
    json_exec add_hy2 "$CONF_FILE" "$PICKED_TAG" "$PICKED_PORT" "$_pw" "$_crt" "$_key" "$_obfs" "$_tmp" || { rm -f "$_tmp"; return 1; }

    if safe_apply_patch "$_tmp"; then
        sync_compat_env
        restart_and_check
        info "✅ 已新增 Hysteria2 节点: $PICKED_TAG (UDP端口: $PICKED_PORT, SNI: $_sni)"
        if [ "$_interactive" = "1" ]; then
            _new_row=$(json_exec list "$CONF_FILE" | awk -F'|' -v t="$PICKED_TAG" '$2==t{print; exit}')
            [ -n "$_new_row" ] && { line; print_node_link "$_new_row"; line; }
        fi
        return 0
    fi
    return 1
}

add_ws_node_flow() {
    _interactive="${1:-1}"
    if [ "$_interactive" = "1" ]; then
        prompt_unique_tag "vless-ws" || return 1
        prompt_unique_port "80" || return 1
        ask "WS 路径 (回车默认 /ws?ed=2048): "
        _wspath="${REPLY:-/ws?ed=2048}"
        valid_path "$_wspath" || { err "❌ WS 路径不合法"; return 1; }
    else
        PICKED_TAG=$(next_auto_tag "vless-ws")
        PICKED_PORT="$2"
        _wspath="$3"
        valid_port "$PICKED_PORT" || { err "❌ 端口不合法: $PICKED_PORT"; return 1; }
        valid_path "$_wspath" || { err "❌ WS 路径不合法: $_wspath"; return 1; }
        if json_exec port_used "$CONF_FILE" "$PICKED_PORT"; then
            err "❌ 端口 $PICKED_PORT 已被占用"
            return 1
        fi
    fi

    _uuid=$(gen_uuid)
    _tmp="$CONF_DIR/config.patch.json"
    rm -f "$_tmp"
    json_exec add_ws "$CONF_FILE" "$PICKED_TAG" "$PICKED_PORT" "$_wspath" "$_uuid" "$_tmp" || { rm -f "$_tmp"; return 1; }

    if safe_apply_patch "$_tmp"; then
        sync_compat_env
        info "✅ 已新增 VLESS+WS 节点: $PICKED_TAG (TCP端口: $PICKED_PORT, 路径: $_wspath)"
        if [ "$_interactive" = "1" ]; then
            if confirm "是否为刚创建的 $PICKED_TAG 注入 Cloudflare Origin TLS 证书？（套 CF Full/Full strict 推荐）"; then
                _row=$(json_exec list "$CONF_FILE" | awk -F'|' -v t="$PICKED_TAG" '$2==t{print; exit}')
                if [ -n "$_row" ]; then
                    parse_node_row "$_row"
                    run_tls_setup_for_idx "$SEL_IDX" "$PICKED_TAG" || true
                fi
            elif is_tls_port_risk "$PICKED_PORT"; then
                warn "⚠️ 注意: $PICKED_TAG 监听 ${PICKED_PORT} 且未开 TLS，若直接套 CF 回源该端口会报 525。"
            fi
            restart_and_check
            _new_row=$(json_exec list "$CONF_FILE" | awk -F'|' -v t="$PICKED_TAG" '$2==t{print; exit}')
            [ -n "$_new_row" ] && { line; print_node_link "$_new_row"; line; }
        fi
        return 0
    fi
    return 1
}

add_reality_node_flow() {
    _interactive="${1:-1}"
    if [ "$_interactive" = "1" ]; then
        prompt_unique_tag "vless-reality" || return 1
        prompt_unique_port "" || return 1
        select_reality_sni || { warn "已取消创建 Reality 节点"; return 1; }
    else
        PICKED_TAG=$(next_auto_tag "vless-reality")
        PICKED_PORT="$2"
        valid_port "$PICKED_PORT" || { err "❌ 端口不合法: $PICKED_PORT"; return 1; }
        if json_exec port_used "$CONF_FILE" "$PICKED_PORT"; then
            err "❌ 端口 $PICKED_PORT 已被占用"
            return 1
        fi
        if [ -n "${3:-}" ]; then
            SELECTED_SNI="$3"
        else
            pick_best_sni >/dev/null 2>&1 || true
            SELECTED_SNI="${BEST_SNI:-mmrrc.ucdavis.edu}"
        fi
    fi

    _uuid=$(gen_uuid)
    _pair=$(gen_x25519_pair) || { err "❌ Reality x25519 密钥生成失败"; return 1; }
    _priv="${_pair%%|*}"
    _pub="${_pair#*|}"
    [ -n "$_priv" ] && [ -n "$_pub" ] || { err "❌ Reality 密钥解析失败"; return 1; }
    _sid=$(printf '%s' "$_uuid" | tr -d '-' | cut -c1-8)

    _tmp="$CONF_DIR/config.patch.json"
    rm -f "$_tmp"
    json_exec add_reality "$CONF_FILE" "$PICKED_TAG" "$PICKED_PORT" "$SELECTED_SNI" "$_uuid" "$_priv" "$_sid" "$_tmp" || { rm -f "$_tmp"; return 1; }

    if safe_apply_patch "$_tmp"; then
        sync_compat_env
        restart_and_check
        info "✅ 已新增 VLESS+Reality 节点: $PICKED_TAG (TCP端口: $PICKED_PORT, SNI: $SELECTED_SNI)"
        if [ "$_interactive" = "1" ]; then
            _new_row=$(json_exec list "$CONF_FILE" | awk -F'|' -v t="$PICKED_TAG" '$2==t{print; exit}')
            [ -n "$_new_row" ] && { line; print_node_link "$_new_row"; line; }
        fi
        return 0
    fi
    return 1
}

menu_add_node() {
    menu_title "新增入站节点"
    menu_option 1 "Hysteria2  ·  UDP 传输，默认关闭混淆"
    menu_option 2 "VLESS + WS  ·  可接 Cloudflare CDN / Origin TLS"
    menu_option 3 "VLESS + Reality  ·  TCP Vision"
    menu_option 0 "返回"
    ask "请选择节点类型 [0-3]: "
    case "$REPLY" in
        1) add_hy2_node_flow 1 ;;
        2) add_ws_node_flow 1 ;;
        3) add_reality_node_flow 1 ;;
        *) return 0 ;;
    esac
    pause
}

menu_modify_node() {
    menu_title "选择要修改的节点"
    pick_node all || { pause; return 0; }

    _idx="$SEL_IDX"
    _tag="$SEL_TAG"
    _proto="$SEL_PROTO"
    _net="$SEL_NET"
    _sec="$SEL_SEC"
    _clients="$SEL_CLIENTS"
    _crt_old="$SEL_WSPATH"

    menu_title "${_tag:-默认节点} · ${_proto} · 端口 ${SEL_PORT}"
    menu_option 1 "修改监听端口"
    if [ "$_proto" = "hysteria2" ]; then
        menu_option 2 "更换连接密码（单用户安全模式）"
        menu_option 3 "重签自签证书 / 换伪装域名"
        menu_option 4 "开启或关闭 salamander 混淆"
    elif [ "$_sec" = "reality" ]; then
        menu_option 2 "修改 / 重测 Reality SNI"
        menu_option 3 "更换 UUID（单用户安全模式）"
        menu_option 4 "重新生成 Reality 密钥对与 ShortId"
    else
        menu_option 2 "修改 WS 路径"
        menu_option 3 "更换 UUID（单用户安全模式）"
    fi
    menu_option 0 "返回"
    ask "请选择操作: "
    _act="$REPLY"
    _tmp="$CONF_DIR/config.patch.json"
    rm -f "$_tmp"

    case "$_act" in
        1)
            prompt_unique_port "" "$_idx" || { pause; return 0; }
            json_exec patch "$CONF_FILE" "$_idx" "port" "$PICKED_PORT" "$_tmp"
            ;;
        2)
            if [ "$_proto" = "hysteria2" ]; then
                [ "${_clients:-0}" -le 1 ] || { err "❌ 安全保护: 包含 $_clients 个用户，请手动编辑 $CONF_FILE"; pause; return 0; }
                ask "输入新密码（回车随机生成）: "
                _npw="${REPLY:-$(gen_rand_pass)}"
                json_exec patch "$CONF_FILE" "$_idx" "password" "$_npw" "$_tmp"
            elif [ "$_sec" = "reality" ]; then
                select_reality_sni || { pause; return 0; }
                json_exec patch "$CONF_FILE" "$_idx" "sni" "$SELECTED_SNI" "$_tmp"
            else
                ask "新 WS 路径 (以 / 开头，如 /ws?ed=2048): "
                valid_path "$REPLY" || { err "❌ 路径不合法"; pause; return 0; }
                json_exec patch "$CONF_FILE" "$_idx" "wspath" "$REPLY" "$_tmp"
            fi
            ;;
        3)
            if [ "$_proto" = "hysteria2" ]; then
                ask "新自签伪装域名 SNI (回车默认 deb.debian.org): "
                _nsni="${REPLY:-deb.debian.org}"
                valid_domain "$_nsni" || { err "❌ 域名不合法"; pause; return 0; }
                _ncrt="${CERT_DIR}/${_tag:-hy2-${SEL_PORT}}.crt"
                _nkey="${CERT_DIR}/${_tag:-hy2-${SEL_PORT}}.key"
                ensure_self_signed_cert "$_nsni" "$_ncrt" "$_nkey" || { err "❌ 生成证书失败"; pause; return 0; }
                json_exec patch "$CONF_FILE" "$_idx" "hy2_cert" "${_ncrt}|${_nkey}" "$_tmp"
            else
                [ "${_clients:-0}" -le 1 ] || { err "❌ 安全保护: 包含 $_clients 个用户，请手动编辑 $CONF_FILE"; pause; return 0; }
                ask "输入新 UUID（回车随机生成）: "
                if [ -z "$REPLY" ]; then
                    _newu=$(gen_uuid)
                elif valid_uuid "$REPLY"; then
                    _newu="$REPLY"
                else
                    err "❌ UUID 格式不正确"; pause; return 0
                fi
                json_exec patch "$CONF_FILE" "$_idx" "uuid" "$_newu" "$_tmp"
            fi
            ;;
        4)
            if [ "$_proto" = "hysteria2" ]; then
                if confirm "是否启用 salamander 混淆？（选 N 将直接关闭混淆）"; then
                    ask "请输入混淆密码（回车随机生成）: "
                    _nobfs="${REPLY:-$(gen_rand_pass)}"
                else
                    _nobfs=""
                fi
                json_exec patch "$CONF_FILE" "$_idx" "hy2_obfs" "$_nobfs" "$_tmp"
            elif [ "$_sec" = "reality" ]; then
                _pair=$(gen_x25519_pair) || { err "❌ 密钥生成失败"; pause; return 0; }
                _priv="${_pair%%|*}"
                _sid=$(gen_uuid | tr -d '-' | cut -c1-8)
                json_exec patch "$CONF_FILE" "$_idx" "reality_keys" "${_priv}|${_sid}" "$_tmp"
            else
                return 0
            fi
            ;;
        *)
            return 0
            ;;
    esac

    if safe_apply_patch "$_tmp"; then
        sync_compat_env
        restart_and_check
        _updated=$(json_exec get "$CONF_FILE" "$_idx" 2>/dev/null || true)
        [ -n "$_updated" ] && { line; print_node_link "$_updated"; line; }
    fi
    pause
}

menu_delete_node() {
    menu_title "选择要删除的节点"
    pick_node all || { pause; return 0; }

    _dtag="${SEL_TAG:-默认节点}"
    warn "⚠️ 即将删除节点: $_dtag (端口: $SEL_PORT)"
    confirm "确认删除该入站？" || { pause; return 0; }

    _tmp="$CONF_DIR/config.patch.json"
    rm -f "$_tmp"
    json_exec delete "$CONF_FILE" "$SEL_IDX" "$_tmp" || { rm -f "$_tmp"; pause; return 0; }

    if safe_apply_patch "$_tmp"; then
        sync_compat_env
        restart_and_check
        info "✅ 已删除节点: $_dtag"
    fi
    pause
}

# === [module: 50_tls_warp_cf.sh] ===
# ------------------------------------------------------------------------------
# 解析策略、age 加密内置 Cloudflare Origin TLS 注入与 Cloudflare 测速
# ------------------------------------------------------------------------------
menu_strategy() {
    load_strategy
    _sbox_warp_v6=""
    if command -v warp_sbox_ipv6_exit >/dev/null 2>&1; then
        _sbox_warp_v6=$(warp_sbox_ipv6_exit 2>/dev/null || true)
    fi
    _eff_v6="${_sbox_warp_v6:-${WARP_IPV6:-$IPV6}}"
    _v6_note=""
    if [ -n "$_sbox_warp_v6" ]; then
        _v6_note="（由 sbox-warp 提供）"
    elif [ -n "$WARP_IPV6" ] && [ -z "$IPV6" ]; then
        _v6_note="（由 WARP 提供）"
    fi
    menu_title "DNS 解析策略"
    printf '  当前策略 %s\n' "$(strategy_label "$STRATEGY")"
    printf '  可用 IPv6 %s\n' "${_eff_v6:-未检测到}${_v6_note}"
    menu_option 1 "系统默认 · AsIs"
    menu_option 2 "IPv6 优先 · UseIPv6v4"
    menu_option 3 "IPv4 优先 · UseIPv4v6"
    menu_option 4 "仅 IPv6 · UseIPv6"
    menu_option 5 "仅 IPv4 · UseIPv4"
    menu_option 0 "返回"
    ask_menu "请选择 [0-5]: "
    case "$REPLY" in
        1) _new="AsIs" ;;
        2) _new="UseIPv6v4" ;;
        3) _new="UseIPv4v6" ;;
        4) _new="UseIPv6" ;;
        5) _new="UseIPv4" ;;
        *) return 0 ;;
    esac
    case "$_new" in
        UseIPv6v4|UseIPv6)
            if [ -z "$_eff_v6" ]; then
                detect_ip
                if command -v warp_sbox_ipv6_exit >/dev/null 2>&1; then
                    _sbox_warp_v6=$(warp_sbox_ipv6_exit 2>/dev/null || true)
                fi
                _eff_v6="${_sbox_warp_v6:-${WARP_IPV6:-$IPV6}}"
            fi
            if [ -z "$_eff_v6" ]; then
                warn "⚠️ 当前未检测到可用的 IPv6 出口，开启后访问有 IPv6 的网站可能失败。"
                confirm "仍然要切换吗？" || return 0
            fi
            ;;
    esac
    _old="$STRATEGY"
    _tmp="$CONF_DIR/config.patch.json"
    rm -f "$_tmp"
    json_exec patch_strategy "$CONF_FILE" "$_new" "$_tmp" || { rm -f "$_tmp"; pause; return 1; }
    if safe_apply_patch "$_tmp"; then
        sync_compat_env
        restart_and_check
        info "✅ 解析策略: $(strategy_label "$_old") -> $(strategy_label "$STRATEGY")"
    fi
    pause
}

has_embedded_origin_age() {
    command -v write_embedded_origin_age >/dev/null 2>&1
}

ensure_age_bin() {
    command -v age >/dev/null 2>&1 && return 0
    info "🔐 首次使用内置加密证书功能，正在准备解密工具 age..."
    case "$OS_TYPE" in
        alpine)
            apk add --no-cache age >/dev/null 2>&1 || true
            ;;
        debian|ubuntu)
            export DEBIAN_FRONTEND=noninteractive
            apt-get update -qq >/dev/null 2>&1 && apt-get install -y -qq --no-install-recommends age >/dev/null 2>&1 || true
            ;;
    esac
    command -v age >/dev/null 2>&1 && return 0

    case "$(uname -m)" in
        x86_64|amd64)  _aarch="amd64" ;;
        aarch64|arm64) _aarch="arm64" ;;
        *) err "❌ 不支持的系统架构: $(uname -m)，无法自动下载 age"; return 1 ;;
    esac
    _atmp="/tmp/.sbox-age-dl.$$"
    rm -rf "$_atmp"
    mkdir -p "$_atmp"

    _aver=""
    _eff=$(curl -fsSLI -o /dev/null -w '%{url_effective}' --max-time 10 "${GH_PROXY}https://github.com/FiloSottile/age/releases/latest" 2>/dev/null || true)
    _aver=$(printf '%s' "$_eff" | sed -n 's|.*/tag/\(v[^/?#]*\).*|\1|p')
    if [ -n "$_aver" ]; then
        _aurl="${GH_PROXY}https://github.com/FiloSottile/age/releases/download/${_aver}/age-${_aver}-linux-${_aarch}.tar.gz"
    else
        _aurl="https://dl.filippo.io/age/latest?for=linux/${_aarch}"
    fi
    info "⬇️  下载 age (${_aarch}): $_aurl"
    if ! curl -fL --retry 2 --max-time 30 -o "$_atmp/age.tar.gz" "$_aurl"; then
        rm -rf "$_atmp"
        err "❌ age 下载失败（可设置 GH_PROXY 加速前缀后重试）"
        return 1
    fi
    if ! tar -xzf "$_atmp/age.tar.gz" -C "$_atmp"; then
        rm -rf "$_atmp"
        err "❌ age 解压失败"
        return 1
    fi
    _abin=$(find "$_atmp" -type f -name age | head -n1)
    if [ -n "$_abin" ] && chmod +x "$_abin" && "$_abin" --version >/dev/null 2>&1; then
        cp -f "$_abin" /usr/local/bin/age && chmod +x /usr/local/bin/age
        rm -rf "$_atmp"
        info "✅ age 已就绪: $(/usr/local/bin/age --version 2>/dev/null || echo ok)"
        return 0
    fi
    rm -rf "$_atmp"
    err "❌ 获取的 age 二进制无法运行"
    return 1
}

_age_decrypt_with_passphrase() {
    _out_file="$1"
    _in_file="$2"
    _pw="$3"

    if command -v python3 >/dev/null 2>&1 && python3 -c 'import pty, select' >/dev/null 2>&1; then
        _SBOX_AGE_PW="$_pw" python3 - "$_out_file" "$_in_file" <<'__SBOX_AGE_PY_EOF__'
import os, pty, select, signal, sys, time

out_f, in_f = sys.argv[1], sys.argv[2]
pw = os.environ.get("_SBOX_AGE_PW", "")
pid, master = pty.fork()
if pid == 0:
    os.execvp("age", ["age", "-d", "-o", out_f, in_f])

buf = b""
sent = 0
timed_out = False
deadline = time.monotonic() + 20.0
while time.monotonic() < deadline:
    r, _, _ = select.select([master], [], [], 0.5)
    if not r:
        continue
    try:
        chunk = os.read(master, 4096)
    except OSError:
        break
    if not chunk:
        break
    buf += chunk
    if sent == 0 and b"passphrase" in buf.lower() and buf.rstrip().endswith(b":"):
        time.sleep(0.03)
        os.write(master, (pw + "\n").encode("utf-8"))
        buf = b""
        sent = 1
else:
    timed_out = True

try:
    os.close(master)
except OSError:
    pass
if timed_out:
    try:
        os.kill(pid, signal.SIGKILL)
    except OSError:
        pass
_, st = os.waitpid(pid, 0)
if timed_out:
    sys.stderr.write("age: decrypt timed out\n")
    sys.exit(124)
rc = os.waitstatus_to_exitcode(st) if hasattr(os, "waitstatus_to_exitcode") else (0 if st == 0 else (((st >> 8) & 0xff) or 1))
if rc != 0:
    msg = buf.decode("utf-8", "replace").strip()
    if msg:
        sys.stderr.write(msg + "\n")
    elif rc < 0 or rc == 137:
        sys.stderr.write(f"age: terminated by signal (rc={rc}, possibly OOM)\n")
sys.exit(rc)
__SBOX_AGE_PY_EOF__
        _rc=$?
        unset _SBOX_AGE_PW 2>/dev/null || true
        return $_rc
    fi

    if ! command -v expect >/dev/null 2>&1; then
        info "📦 正在准备交互辅助工具 expect..."
        install_pkg expect >/dev/null 2>&1 || true
    fi
    if command -v expect >/dev/null 2>&1; then
        _SBOX_AGE_PW="$_pw" expect -f - "$_out_file" "$_in_file" <<'__SBOX_AGE_EXP_EOF__'
log_user 0
set timeout 20
set pw $env(_SBOX_AGE_PW)
set out [lindex $argv 0]
set in  [lindex $argv 1]
spawn -noecho age -d -o $out $in
set sent 0
expect {
    -re {[Pp]assphrase.*:} {
        if {$sent == 0} {
            send -- "$pw\r"
            set sent 1
            exp_continue
        }
    }
    eof
    timeout {
        catch { close -i $spawn_id }
        exit 124
    }
}
set res [wait]
if {[llength $res] >= 4 && [lindex $res 2] == 0} {
    exit [lindex $res 3]
}
exit 1
__SBOX_AGE_EXP_EOF__
        _rc=$?
        unset _SBOX_AGE_PW 2>/dev/null || true
        return $_rc
    fi

    warn "⚠️ 未检测到 python3 或 expect，回退为原生隐藏输入模式。"
    age -d -o "$_out_file" "$_in_file"
}

decrypt_embedded_origin_cert() {
    if ! has_embedded_origin_age; then
        err "❌ 当前脚本副本尚未经 GitHub Actions 注入加密证书密文。"
        warn "   请先在仓库 Settings -> Secrets 配置 ORIGIN_CERT / ORIGIN_KEY / AGE_PASSPHRASE 并运行构建工作流，或改选方式 2 手动指定证书文件。"
        return 1
    fi
    ensure_age_bin || return 1
    ensure_openssl || return 1

    _age_file="/tmp/.sbox-origin.$$.age"
    _plain_file="/tmp/.sbox-origin.$$.plain"
    _crt_tmp="/tmp/.sbox-origin.$$.crt"
    _key_tmp="/tmp/.sbox-origin.$$.key"
    rm -f "$_age_file" "$_plain_file" "$_crt_tmp" "$_key_tmp"

    umask 077
    write_embedded_origin_age "$_age_file"
    chmod 600 "$_age_file" 2>/dev/null || true

    _try=1
    while [ "$_try" -le 3 ]; do
        info "🔑 请输入内置 Cloudflare Origin 证书解锁密码（第 ${_try}/3 次，输入内容直接可见）："
        ask "Enter passphrase: "
        _age_pw=$(printf '%s' "$REPLY" | tr -d '\r')
        REPLY=""
        if [ -z "$_age_pw" ]; then
            warn "⚠️ 密码不能为空。"
        elif _age_decrypt_with_passphrase "$_plain_file" "$_age_file" "$_age_pw"; then
            _age_pw=""
            _dom=$(awk -F= '/^DOMAIN=/{print $2; exit}' "$_plain_file" | tr -d ' \r\n')
            awk '/^---CERT---$/{f=1;next}/^---KEY---$/{f=0}f' "$_plain_file" > "$_crt_tmp"
            awk '/^---KEY---$/{f=1;next}f' "$_plain_file" > "$_key_tmp"
            rm -f "$_plain_file"

            if openssl x509 -in "$_crt_tmp" -noout >/dev/null 2>&1 && grep -q 'PRIVATE KEY' "$_key_tmp"; then
                _safe_dom=$(printf '%s' "${_dom:-origin}" | tr -cd 'A-Za-z0-9._-')
                [ -n "$_safe_dom" ] || _safe_dom="origin"
                mkdir -p "$CERT_DIR"
                DEC_DOMAIN="$_safe_dom"
                DEC_CRT="${CERT_DIR}/${_safe_dom}.crt"
                DEC_KEY="${CERT_DIR}/${_safe_dom}.key"
                cp -f "$_crt_tmp" "$DEC_CRT"
                cp -f "$_key_tmp" "$DEC_KEY"
                chmod 644 "$DEC_CRT"
                chmod 600 "$DEC_KEY"
                rm -f "$_age_file" "$_crt_tmp" "$_key_tmp"
                info "✅ 证书解密与完整性校验通过（适用域名: ${DEC_DOMAIN}）"
                return 0
            fi
            rm -f "$_crt_tmp" "$_key_tmp"
            err "❌ 解密后的证书或私钥内容无效。"
            rm -f "$_age_file"
            return 1
        else
            _age_pw=""
            rm -f "$_plain_file"
            warn "⚠️ 解密失败（请检查所输入的密码、大小写及前后是否多出空格）。"
        fi
        [ "$_try" -lt 3 ] && { confirm "是否重新输入密码重试？" || break; }
        _try=$((_try + 1))
    done

    _age_pw=""
    rm -f "$_age_file" "$_plain_file" "$_crt_tmp" "$_key_tmp"
    return 1
}

run_tls_setup_for_idx() {
    _idx="$1"
    _tag="$2"
    menu_title "Cloudflare Origin TLS"
    if has_embedded_origin_age; then
        menu_option 1 "使用内置加密证书（输入密码解锁，适用于 CF Full）"
    else
        menu_option 1 "使用内置证书（当前脚本未内置密文，需经 Actions 构建）"
    fi
    menu_option 2 "指定证书与私钥路径（自有域名 / CF Full strict）"
    menu_option 0 "取消"
    ask "请选择证书方式 [0-2]: "
    _crt_dest=""
    _key_dest=""
    case "$REPLY" in
        1)
            decrypt_embedded_origin_cert || return 1
            _crt_dest="$DEC_CRT"
            _key_dest="$DEC_KEY"
            ;;
        2)
            ask "请输入证书路径 (.crt/.pem): "
            _crt="$REPLY"
            ask "请输入私钥路径 (.key): "
            _key="$REPLY"
            if [ ! -f "$_crt" ] || [ ! -f "$_key" ]; then
                err "❌ 证书或私钥文件不存在: $_crt / $_key"
                return 1
            fi
            mkdir -p "$CERT_DIR"
            _crt_dest="${CERT_DIR}/custom-${_tag:-ws}.crt"
            _key_dest="${CERT_DIR}/custom-${_tag:-ws}.key"
            cp -f "$_crt" "$_crt_dest"
            cp -f "$_key" "$_key_dest"
            chmod 644 "$_crt_dest"
            chmod 600 "$_key_dest"
            ;;
        *)
            return 0
            ;;
    esac

    _tmp="$CONF_DIR/config.patch.json"
    rm -f "$_tmp"
    json_exec patch "$CONF_FILE" "$_idx" "ws_tls" "${_crt_dest}|${_key_dest}" "$_tmp" || { rm -f "$_tmp"; return 1; }
    if safe_apply_patch "$_tmp"; then
        sync_compat_env
        info "✨ 已为 ${_tag:-WS节点} 注入 TLS 证书（CF SSL/TLS 请开启 Full 或 Full strict）"
        return 0
    fi
    return 1
}

menu_tls_setup() {
    line
    echo " 选择要注入 Cloudflare Origin TLS 证书的 VLESS+WS 节点："
    echo " （已自动过滤 Hysteria2 与 Reality 入站，绝不误伤）"
    line
    pick_node ws || { pause; return 0; }
    if run_tls_setup_for_idx "$SEL_IDX" "$SEL_TAG"; then
        restart_and_check
    fi
    pause
}

_cf_speed_run_curl() {
    _sp_label="$1"
    shift
    _sp_ua="Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/125.0.0.0 Safari/537.36"
    _sp_ref="https://speed.cloudflare.com/"

    info "▶ [$_sp_label] 正在测试 100MB 下载..."
    _sp_dl=$(curl "$@" -s --connect-timeout 8 --max-time 60 -o /dev/null -A "$_sp_ua" -e "$_sp_ref" \
        -w '%{http_code} %{time_total} %{speed_download}' \
        'https://speed.cloudflare.com/__down?bytes=104857600' || true)
    echo "$_sp_dl" | awk '{
        if ($1 == "200")
            printf "  下载(100MB) -> 状态:%s | 耗时:%.2fs | 平均:%.2f MB/s (%.2f Mbps)\n", $1, $2, $3/1048576, $3*8/1048576
        else
            printf "  下载失败    -> 状态:%s | 耗时:%.2fs (如遇 403/拦截可改测兜底源)\n", ($1==""?"超时":$1), $2+0
    }'

    info "▶ [$_sp_label] 正在测试 50MB 流式上传..."
    _sp_ul=$(dd if=/dev/zero bs=65536 count=800 2>/dev/null | \
        curl "$@" -s --connect-timeout 8 --max-time 60 -X POST -T - -o /dev/null -A "$_sp_ua" -e "$_sp_ref" \
        -w '%{http_code} %{time_total} %{speed_upload}' \
        'https://speed.cloudflare.com/__up' || true)
    echo "$_sp_ul" | awk '{
        if ($1 == "200")
            printf "  上传(50MB)  -> 状态:%s | 耗时:%.2fs | 平均:%.2f MB/s (%.2f Mbps)\n", $1, $2, $3/1048576, $3*8/1048576
        else
            printf "  上传失败    -> 状态:%s | 耗时:%.2fs\n", ($1==""?"超时":$1), $2+0
    }'
}

_cf_speed_direct() {
    _sp_stack_arg="${1:-}"
    [ -n "${IPV4}${IPV6}" ] || detect_ip
    if [ -n "$_sp_stack_arg" ]; then
        case "$_sp_stack_arg" in
            4|-4|v4) _cf_speed_run_curl "直连 IPv4" --noproxy '*' -4 ;;
            6|-6|v6) _cf_speed_run_curl "直连 IPv6" --noproxy '*' -6 ;;
            *)       _cf_speed_run_curl "直连 IPv4" --noproxy '*' -4 ;;
        esac
        return 0
    fi
    if [ -n "$IPV4" ] && [ -n "$IPV6" ]; then
        echo " 检测到双栈直连出口 (IPv4: $IPV4 | IPv6: $IPV6)"
        menu_title "选择直连测速协议"
        menu_option 1 "仅测 IPv4（默认）"
        menu_option 2 "仅测 IPv6"
        menu_option 3 "IPv4 与 IPv6 都测"
        menu_option 0 "返回"
        ask "请选择 [0-3] (回车默认 1): "
        case "${REPLY:-1}" in
            1) _cf_speed_run_curl "直连 IPv4" --noproxy '*' -4 ;;
            2) _cf_speed_run_curl "直连 IPv6" --noproxy '*' -6 ;;
            3) _cf_speed_run_curl "直连 IPv4" --noproxy '*' -4; echo ""; _cf_speed_run_curl "直连 IPv6" --noproxy '*' -6 ;;
            *) return 0 ;;
        esac
    elif [ -n "$IPV6" ]; then
        _cf_speed_run_curl "直连 IPv6" --noproxy '*' -6
    else
        _cf_speed_run_curl "直连 IPv4" --noproxy '*' -4
    fi
}

_cf_speed_warp() {
    _sp_lane="${1:-}"
    _sp_non_interactive="${2:-0}"
    command -v warp_load_mode_env >/dev/null 2>&1 && warp_load_mode_env

    _sp_warp_active=0
    if command -v warp_is_paused >/dev/null 2>&1 && warp_is_paused; then
        _sp_warp_active=0
    elif [ "${WARP_MODE:-wg}" = "masque" ]; then
        [ -f "$CONF_FILE" ] && jq -e '.route.final == "sbox-warp-auto"' "$CONF_FILE" >/dev/null 2>&1 && _sp_warp_active=1
    else
        if command -v wg >/dev/null 2>&1 && wg show sboxwg1 >/dev/null 2>&1; then
            _sp_warp_active=1
        fi
    fi

    if [ "$_sp_warp_active" != "1" ]; then
        warn "⚠️ 当前未启用 WARP 或 WARP 已暂停"
        if [ "$_sp_non_interactive" = "1" ]; then
            return 1
        fi
        if confirm "是否改为绕过 WARP（直连测速）？"; then
            _cf_speed_direct
            return $?
        fi
        return 0
    fi

    if [ "${WARP_MODE:-wg}" = "masque" ]; then
        # nativetun / nativetun-dual：usque 走 TUN 网卡，不监听本地 SOCKS5 端口，必须绑网卡核验与测速
        if command -v masque_is_tun_arch >/dev/null 2>&1 && masque_is_tun_arch; then
            _sp_iface="${MASQUE_TUN_IFACE_MAIN:-sboxmq1}"
            _sp_tag="MASQUE 主路 nativetun"
            if [ "$MASQUE_ARCH" = "nativetun-dual" ]; then
                if [ "$_sp_lane" = "backup" ]; then
                    _sp_iface="${MASQUE_TUN_IFACE_BACKUP:-sboxmq2}"
                    _sp_bak_proto="H3"
                    [ "${MASQUE_TUN_BAK_PROTO:-h3}" = "http2" ] && _sp_bak_proto="HTTP/2"
                    _sp_tag="MASQUE 备路 nativetun ${_sp_bak_proto}"
                elif [ "$_sp_lane" = "main" ] || [ "$_sp_non_interactive" = "1" ]; then
                    _sp_iface="${MASQUE_TUN_IFACE_MAIN:-sboxmq1}"
                    _sp_tag="MASQUE 主路 nativetun"
                else
                    menu_title "选择 MASQUE nativetun 测速通道"
                    menu_option 1 "主路 nativetun (${MASQUE_TUN_IFACE_MAIN:-sboxmq1}，默认)"
                    menu_option 2 "备路 nativetun (${MASQUE_TUN_IFACE_BACKUP:-sboxmq2})"
                    menu_option 0 "返回"
                    ask "请选择 [0-2] (回车默认 1): "
                    case "${REPLY:-1}" in
                        1) _sp_iface="${MASQUE_TUN_IFACE_MAIN:-sboxmq1}"; _sp_tag="MASQUE 主路 nativetun" ;;
                        2) _sp_iface="${MASQUE_TUN_IFACE_BACKUP:-sboxmq2}"
                           _sp_bak_proto="H3"
                           [ "${MASQUE_TUN_BAK_PROTO:-h3}" = "http2" ] && _sp_bak_proto="HTTP/2"
                           _sp_tag="MASQUE 备路 nativetun ${_sp_bak_proto}" ;;
                        *) return 0 ;;
                    esac
                fi
            fi

            info "🔍 正在核验 ${_sp_tag} (${_sp_iface}) 出口状态..."
            _sp_trace=$(curl -fsS --noproxy '*' --interface "$_sp_iface" --connect-timeout 5 --max-time 8 \
                'https://www.cloudflare.com/cdn-cgi/trace' 2>/dev/null || true)
            _sp_ip=$(printf '%s\n' "$_sp_trace" | sed -n 's/^ip=//p' | head -n 1)
            _sp_w=$(printf '%s\n' "$_sp_trace" | sed -n 's/^warp=//p' | head -n 1)
            if [ -z "$_sp_trace" ] || { [ "$_sp_w" != "on" ] && [ "$_sp_w" != "plus" ]; }; then
                err "❌ ${_sp_tag} (${_sp_iface}) 出口异常 (ip=${_sp_ip:-无}, warp=${_sp_w:-off})，已中止经 WARP 测速"
                return 1
            fi
            info "✅ 已确认经 WARP (${_sp_iface}) 出口: ip=${_sp_ip} (warp=${_sp_w})"
            case "$_sp_ip" in
                *:*) _sp_af="-6" ;;
                *)   _sp_af="-4" ;;
            esac
            _cf_speed_run_curl "${_sp_tag} (${_sp_iface})" --noproxy '*' --interface "$_sp_iface" "$_sp_af"
            return 0
        fi

        _sp_port="$MASQUE_PORT_MAIN"
        _sp_tag="MASQUE 主路"
        if [ "$MASQUE_ARCH" = "dual" ]; then
            if [ "$_sp_lane" = "backup" ]; then
                _sp_port="$MASQUE_PORT_BACKUP"
                _sp_tag="MASQUE 备路 HTTP/2"
            elif [ "$_sp_lane" = "main" ] || [ "$_sp_non_interactive" = "1" ]; then
                _sp_port="$MASQUE_PORT_MAIN"
                _sp_tag="MASQUE 主路 l4-socks"
            else
                menu_title "选择 MASQUE 测速通道"
                menu_option 1 "主路 l4-socks (127.0.0.1:${MASQUE_PORT_MAIN}，默认)"
                menu_option 2 "备路 socks --http2 (127.0.0.1:${MASQUE_PORT_BACKUP})"
                menu_option 0 "返回"
                ask "请选择 [0-2] (回车默认 1): "
                case "${REPLY:-1}" in
                    1) _sp_port="$MASQUE_PORT_MAIN"; _sp_tag="MASQUE 主路 l4-socks" ;;
                    2) _sp_port="$MASQUE_PORT_BACKUP"; _sp_tag="MASQUE 备路 HTTP/2" ;;
                    *) return 0 ;;
                esac
            fi
        fi

        info "🔍 正在核验 ${_sp_tag} (127.0.0.1:${_sp_port}) 出口状态..."
        _sp_trace=$(curl -fsS --socks5-hostname "127.0.0.1:${_sp_port}" --connect-timeout 5 --max-time 8 \
            'https://1.1.1.1/cdn-cgi/trace' 2>/dev/null || true)
        _sp_ip=$(printf '%s\n' "$_sp_trace" | sed -n 's/^ip=//p' | head -n 1)
        _sp_w=$(printf '%s\n' "$_sp_trace" | sed -n 's/^warp=//p' | head -n 1)
        if [ -z "$_sp_trace" ] || { [ "$_sp_w" != "on" ] && [ "$_sp_w" != "plus" ]; }; then
            err "❌ ${_sp_tag} 出口异常 (ip=${_sp_ip:-无}, warp=${_sp_w:-off})，已中止经 WARP 测速"
            return 1
        fi
        info "✅ 已确认经 WARP 出口: ip=${_sp_ip} (warp=${_sp_w})"
        # 走本地 127.0.0.1 SOCKS5 严禁给 curl 传 -6
        _cf_speed_run_curl "$_sp_tag" --socks5-hostname "127.0.0.1:${_sp_port}"
        return 0
    fi

    # 内核态 WireGuard 模式
    _sp_wg_slot=""
    if command -v warp_query_active_lane >/dev/null 2>&1; then
        _sp_wg_slot=$(warp_query_active_lane 2>/dev/null || true)
    fi
    _sp_wg_iface="sboxwg${_sp_wg_slot:-1}"
    if ! wg show "$_sp_wg_iface" >/dev/null 2>&1; then
        for _sp_try in sboxwg1 sboxwg2 sboxwg3; do
            if wg show "$_sp_try" >/dev/null 2>&1; then
                _sp_wg_iface="$_sp_try"
                break
            fi
        done
    fi
    info "🔍 正在核验内核态 WARP (${_sp_wg_iface}) 出口状态..."
    _sp_trace=$(curl -fsS --noproxy '*' --interface "$_sp_wg_iface" --connect-timeout 5 --max-time 8 \
        'https://www.cloudflare.com/cdn-cgi/trace' 2>/dev/null || true)
    _sp_ip=$(printf '%s\n' "$_sp_trace" | sed -n 's/^ip=//p' | head -n 1)
    _sp_w=$(printf '%s\n' "$_sp_trace" | sed -n 's/^warp=//p' | head -n 1)
    if [ -z "$_sp_trace" ] || { [ "$_sp_w" != "on" ] && [ "$_sp_w" != "plus" ]; }; then
        err "❌ ${_sp_wg_iface} 出口异常 (ip=${_sp_ip:-无}, warp=${_sp_w:-off})，已中止经 WARP 测速"
        return 1
    fi
    info "✅ 已确认经 WARP (${_sp_wg_iface}) 出口: ip=${_sp_ip} (warp=${_sp_w})"
    _cf_speed_run_curl "WARP ${_sp_wg_iface}" --noproxy '*' --interface "$_sp_wg_iface" -4
}

cf_speedtest() {
    command -v curl >/dev/null 2>&1 || { err "❌ 未安装 curl"; return 1; }
    _sp_arg1="${1:-}"
    _sp_arg2="${2:-}"

    if [ "$_sp_arg1" = "direct" ]; then
        line
        echo "   Cloudflare 测速 · 绕过 WARP（直连，约消耗 150MB 流量）"
        line
        _cf_speed_direct "$_sp_arg2"
        return $?
    elif [ "$_sp_arg1" = "warp" ]; then
        line
        echo "   Cloudflare 测速 · 经 WARP 出口（约消耗 150MB 流量）"
        line
        _cf_speed_warp "$_sp_arg2" 1
        return $?
    fi

    line
    echo "   Cloudflare 测速 (100MB 下载 + 50MB 流式上传，约消耗 150MB 流量)"
    line
    menu_title "选择测速出口路径"
    menu_option 1 "绕过 WARP（直连测速，测宿主机真实带宽，默认）"
    menu_option 2 "经 WARP 测速（自动适配 MASQUE / WireGuard 出口）"
    menu_option 0 "返回"
    ask "请选择 [0-2] (回车默认 1): "
    case "${REPLY:-1}" in
        1) _cf_speed_direct ;;
        2) _cf_speed_warp ;;
        0|q|Q) return 0 ;;
        *) warn "无效输入: $REPLY" ;;
    esac
}

# === [module: 55_warp_kernel.sh] ===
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

# === [module: 56_warp_masque.sh] ===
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

# === [module: 57_warp_yt_guard.sh] ===
# ------------------------------------------------------------------------------
# WARP 出口 YouTube IPv6 403 自动检测与自愈换 IP（双模统一零常驻守护）
# ------------------------------------------------------------------------------

YT_GUARD_STATE="${WARP_DIR}/yt-guard.state"
YT_GUARD_HISTORY="${WARP_DIR}/yt-guard-history.log"
YT_GUARD_HISTORY_DAYS="${YT_GUARD_HISTORY_DAYS:-14}"
YT_GUARD_CRON_TAG="# SBOX_YT_GUARD"
YT_GUARD_CRON_FILE="/etc/cron.d/sbox-yt-guard"
YT_GUARD_TIMER_NAME="sbox-yt-guard"
YT_AAAA_CACHE="/tmp/.sbox_yt_aaaa.cache"
YT_AAAA_TTL="${YT_AAAA_TTL:-3600}"
YT_GUARD_DEFAULT_INTERVAL="${YT_GUARD_DEFAULT_INTERVAL:-10}"
YT_DEBOUNCE_DELAY="${YT_DEBOUNCE_DELAY:-3}"
YT_CIRCUIT_THRESHOLD="${YT_CIRCUIT_THRESHOLD:-2}"
YT_PROBE_URL="https://www.youtube.com/youtubei/v1/next?prettyPrint=false"
YT_PROBE_PLAYER_URL="https://www.youtube.com/youtubei/v1/player?prettyPrint=false"
YT_PROBE_RSS_URL="https://www.youtube.com/feeds/videos.xml?channel_id=UC_x5XG1OV2P6uZZ5FSM9Ttw"
YT_PROBE_BODY='{"context":{"client":{"clientName":"WEB","clientVersion":"2.20260101.00.00"}},"videoId":"9IkxOK92Xvs"}'
YT_PROBE_CONNECT_TIMEOUT="${YT_PROBE_CONNECT_TIMEOUT:-5}"
YT_PROBE_MAX_TIME="${YT_PROBE_MAX_TIME:-12}"
YT_PROBE_RSS_MAX_TIME="${YT_PROBE_RSS_MAX_TIME:-6}"

yt_guard_is_valid_v6() {
    case "${1:-}" in
        *:*)
            printf '%s' "$1" | grep -Eq '^[0-9a-fA-F:]+$'
            ;;
        *) return 1 ;;
    esac
}

yt_guard_extract_aaaa_from_json() {
    printf '%s' "$1" | tr '{}' '\n\n' | awk '
        /"type"[[:space:]]*:[[:space:]]*28([^0-9]|$)/ {
            if (match($0, /"data"[[:space:]]*:[[:space:]]*"[0-9a-fA-F:]+"/)) {
                s = substr($0, RSTART, RLENGTH)
                sub(/^"data"[[:space:]]*:[[:space:]]*"/, "", s)
                sub(/"$/, "", s)
                if (index(s, ":") > 0) { print s; exit }
            }
        }
    '
}

yt_guard_get_aaaa() {
    _yt_force="${1:-0}"
    _yt_now=$(date +%s)
    _yt_cached_ts=0
    _yt_cached_ip=""

    if [ -s "$YT_AAAA_CACHE" ]; then
        _yt_line=$(head -n 1 "$YT_AAAA_CACHE" 2>/dev/null || true)
        _yt_cached_ts=${_yt_line%%|*}
        _yt_cached_ip=${_yt_line#*|}
        case "$_yt_cached_ts" in ''|*[!0-9]*) _yt_cached_ts=0 ;; esac
        if [ "$_yt_force" != "1" ] && [ "$_yt_cached_ts" -gt 0 ] &&
            [ $((_yt_now - _yt_cached_ts)) -lt "$YT_AAAA_TTL" ] &&
            yt_guard_is_valid_v6 "$_yt_cached_ip"; then
            printf '%s\n' "$_yt_cached_ip"
            return 0
        fi
    fi

    _yt_json=$(curl -4 -fsS --connect-timeout 4 --max-time 6 \
        -H "accept: application/dns-json" \
        "https://1.1.1.1/dns-query?name=www.youtube.com&type=AAAA" 2>/dev/null || true)
    _yt_ip=$(yt_guard_extract_aaaa_from_json "$_yt_json")

    if ! yt_guard_is_valid_v6 "$_yt_ip"; then
        _yt_json=$(curl -4 -fsS --connect-timeout 4 --max-time 6 \
            "https://dns.google/resolve?name=www.youtube.com&type=AAAA" 2>/dev/null || true)
        _yt_ip=$(yt_guard_extract_aaaa_from_json "$_yt_json")
    fi

    if yt_guard_is_valid_v6 "$_yt_ip"; then
        printf '%s|%s\n' "$_yt_now" "$_yt_ip" > "${YT_AAAA_CACHE}.tmp.$$" 2>/dev/null &&
            mv -f "${YT_AAAA_CACHE}.tmp.$$" "$YT_AAAA_CACHE" 2>/dev/null || true
        printf '%s\n' "$_yt_ip"
        return 0
    fi

    # DoH 短暂不可用时，降级复用旧缓存避免盲目中断检测
    if yt_guard_is_valid_v6 "$_yt_cached_ip"; then
        printf '%s\n' "$_yt_cached_ip"
        return 0
    fi
    return 1
}

yt_guard_invalidate_aaaa_cache() {
    rm -f "$YT_AAAA_CACHE" 2>/dev/null || true
}

yt_guard_state_get() {
    _yt_k="$1"
    _yt_def="${2:-}"
    [ -f "$YT_GUARD_STATE" ] || { printf '%s\n' "$_yt_def"; return 0; }
    _yt_v=$(awk -F= -v k="$_yt_k" '$1 == k { print substr($0, length($1) + 2); exit }' "$YT_GUARD_STATE" 2>/dev/null || true)
    if [ -n "$_yt_v" ]; then
        printf '%s\n' "$_yt_v"
    else
        printf '%s\n' "$_yt_def"
    fi
}

yt_guard_state_set() {
    _yt_k="$1"
    _yt_v="$2"
    mkdir -p "$WARP_DIR" 2>/dev/null || return 1
    chmod 700 "$WARP_DIR" 2>/dev/null || true
    _yt_tmp="${YT_GUARD_STATE}.tmp.$$"
    if [ -f "$YT_GUARD_STATE" ]; then
        awk -F= -v k="$_yt_k" '$1 != k { print $0 }' "$YT_GUARD_STATE" > "$_yt_tmp" 2>/dev/null || : > "$_yt_tmp"
    else
        : > "$_yt_tmp"
    fi
    printf '%s=%s\n' "$_yt_k" "$_yt_v" >> "$_yt_tmp"
    chmod 600 "$_yt_tmp" 2>/dev/null || true
    mv -f "$_yt_tmp" "$YT_GUARD_STATE"
}

yt_guard_reset_channels() {
    if [ -f "$YT_GUARD_STATE" ]; then
        _yt_tmp="${YT_GUARD_STATE}.tmp.$$"
        grep -v '^CH_' "$YT_GUARD_STATE" > "$_yt_tmp" 2>/dev/null || : > "$_yt_tmp"
        chmod 600 "$_yt_tmp" 2>/dev/null || true
        mv -f "$_yt_tmp" "$YT_GUARD_STATE"
    fi
}

yt_guard_on_mode_switch() {
    _yt_new_mode="${1:-$WARP_MODE}"
    yt_guard_reset_channels
    yt_guard_invalidate_aaaa_cache
    if [ -f "$YT_GUARD_STATE" ]; then
        yt_guard_state_set "YT_GUARD_MODE" "$_yt_new_mode"
        yt_guard_state_set "YT_GUARD_LAST_SUMMARY" "模式已切换至 ${_yt_new_mode}，等待巡检"
        yt_guard_state_set "YT_GUARD_MAIN_SUMMARY" "模式已切换至 ${_yt_new_mode}，等待巡检"
    fi
}

yt_guard_history_prune() {
    [ -s "$YT_GUARD_HISTORY" ] || return 0
    _yt_h_days="$YT_GUARD_HISTORY_DAYS"
    case "$_yt_h_days" in ''|*[!0-9]*|0) _yt_h_days=14 ;; esac
    _yt_h_cutoff=$(( $(date +%s) - _yt_h_days * 86400 ))
    _yt_h_tmp="${YT_GUARD_HISTORY}.tmp.$$"
    awk -F'|' -v cutoff="$_yt_h_cutoff" \
        '$1 ~ /^[0-9]+$/ && ($1 + 0) >= (cutoff + 0) { print $0 }' \
        "$YT_GUARD_HISTORY" > "$_yt_h_tmp" 2>/dev/null || : > "$_yt_h_tmp"
    chmod 600 "$_yt_h_tmp" 2>/dev/null || true
    mv -f "$_yt_h_tmp" "$YT_GUARD_HISTORY"
}

yt_guard_history_append() {
    _yt_htype="${1:-CHECK}"
    _yt_hmsg="${2:-}"
    [ -n "$_yt_hmsg" ] || return 0
    mkdir -p "$WARP_DIR" 2>/dev/null || return 1
    chmod 700 "$WARP_DIR" 2>/dev/null || true
    _yt_hts=$(date +%s)
    _yt_hdt=$(date '+%Y-%m-%d %H:%M:%S')
    printf '%s|%s|%s|%s\n' "$_yt_hts" "$_yt_hdt" "$_yt_htype" "$_yt_hmsg" >> "$YT_GUARD_HISTORY" 2>/dev/null || true
    chmod 600 "$YT_GUARD_HISTORY" 2>/dev/null || true
}

yt_guard_is_main_channel() {
    if [ "$WARP_MODE" = "masque" ]; then
        [ "${1:-}" = "mq_main" ]
    else
        [ "${1:-}" = "wg1" ]
    fi
}

yt_guard_cooldown_step() {
    _yt_streak="$1"
    _yt_threshold="$YT_CIRCUIT_THRESHOLD"
    _yt_over=$((_yt_streak - _yt_threshold))
    if [ "$_yt_over" -le 0 ]; then
        printf '900\n'
    elif [ "$_yt_over" -eq 1 ]; then
        printf '1800\n'
    else
        printf '3600\n'
    fi
}

yt_guard_fmt_sec() {
    _yt_fs_raw="${1:-0}"
    awk -v t="$_yt_fs_raw" 'BEGIN { if (t+0 <= 0) print "0.0"; else printf "%.1f", t+0 }' 2>/dev/null || printf '%s' "$_yt_fs_raw"
}

yt_guard_curl_metric() {
    _yt_cm_method="$1"
    _yt_cm_url="$2"
    _yt_cm_aaaa="$3"
    _yt_cm_mode="$4"
    _yt_cm_target="$5"
    _yt_cm_max="${6:-$YT_PROBE_MAX_TIME}"

    if [ "$_yt_cm_mode" = "socks" ]; then
        if [ "$_yt_cm_method" = "POST" ]; then
            _yt_cm_out=$(curl -s -o /dev/null -w '%{http_code}|%{time_total}' \
                -x "socks5://127.0.0.1:${_yt_cm_target}" \
                --connect-timeout "$YT_PROBE_CONNECT_TIMEOUT" --max-time "$_yt_cm_max" \
                --resolve "www.youtube.com:443:[${_yt_cm_aaaa}]" \
                -X POST "$_yt_cm_url" \
                -H "Content-Type: application/json" \
                -d "$YT_PROBE_BODY" 2>/dev/null || printf '000|0')
        else
            _yt_cm_out=$(curl -s -o /dev/null -w '%{http_code}|%{time_total}' \
                -x "socks5://127.0.0.1:${_yt_cm_target}" \
                --connect-timeout "$YT_PROBE_CONNECT_TIMEOUT" --max-time "$_yt_cm_max" \
                --resolve "www.youtube.com:443:[${_yt_cm_aaaa}]" \
                "$_yt_cm_url" 2>/dev/null || printf '000|0')
        fi
    else
        if [ "$_yt_cm_method" = "POST" ]; then
            _yt_cm_out=$(curl -6 -s -o /dev/null -w '%{http_code}|%{time_total}' \
                --interface "$_yt_cm_target" \
                --connect-timeout "$YT_PROBE_CONNECT_TIMEOUT" --max-time "$_yt_cm_max" \
                --resolve "www.youtube.com:443:[${_yt_cm_aaaa}]" \
                -X POST "$_yt_cm_url" \
                -H "Content-Type: application/json" \
                -d "$YT_PROBE_BODY" 2>/dev/null || printf '000|0')
        else
            _yt_cm_out=$(curl -6 -s -o /dev/null -w '%{http_code}|%{time_total}' \
                --interface "$_yt_cm_target" \
                --connect-timeout "$YT_PROBE_CONNECT_TIMEOUT" --max-time "$_yt_cm_max" \
                --resolve "www.youtube.com:443:[${_yt_cm_aaaa}]" \
                "$_yt_cm_url" 2>/dev/null || printf '000|0')
        fi
    fi

    _yt_cm_code=${_yt_cm_out%%|*}
    _yt_cm_time=${_yt_cm_out#*|}
    case "$_yt_cm_code" in ''|*[!0-9]*) _yt_cm_code="000" ;; esac
    _yt_cm_time=$(yt_guard_fmt_sec "$_yt_cm_time")
    printf '%s|%s\n' "$_yt_cm_code" "$_yt_cm_time"
}

yt_guard_probe_pair_metric() {
    _yt_pp_mode="$1"
    _yt_pp_target="$2"
    _yt_pp_aaaa="$3"
    _yt_pp_with_rss="${4:-0}"

    _yt_pp_n=$(yt_guard_curl_metric "POST" "$YT_PROBE_URL" "$_yt_pp_aaaa" "$_yt_pp_mode" "$_yt_pp_target" "$YT_PROBE_MAX_TIME")
    _yt_pp_nc=${_yt_pp_n%%|*}
    _yt_pp_nt=${_yt_pp_n#*|}

    if [ "$_yt_pp_nc" = "403" ] || yt_guard_is_transient_code "$_yt_pp_nc"; then
        printf '%s|%s|%s|-|0.0|-\n' "$_yt_pp_nc" "$_yt_pp_nc" "$_yt_pp_nt"
        return 0
    fi

    _yt_pp_p=$(yt_guard_curl_metric "POST" "$YT_PROBE_PLAYER_URL" "$_yt_pp_aaaa" "$_yt_pp_mode" "$_yt_pp_target" "$YT_PROBE_MAX_TIME")
    _yt_pp_pc=${_yt_pp_p%%|*}
    _yt_pp_pt=${_yt_pp_p#*|}

    _yt_pp_final="$_yt_pp_pc"

    _yt_pp_rc="-"
    if [ "$_yt_pp_with_rss" = "1" ] && [ "$_yt_pp_final" != "403" ] && ! yt_guard_is_transient_code "$_yt_pp_final"; then
        _yt_pp_r=$(yt_guard_curl_metric "GET" "$YT_PROBE_RSS_URL" "$_yt_pp_aaaa" "$_yt_pp_mode" "$_yt_pp_target" "$YT_PROBE_RSS_MAX_TIME")
        _yt_pp_rc=${_yt_pp_r%%|*}
    fi

    printf '%s|%s|%s|%s|%s|%s\n' "$_yt_pp_final" "$_yt_pp_nc" "$_yt_pp_nt" "$_yt_pp_pc" "$_yt_pp_pt" "$_yt_pp_rc"
}

yt_guard_probe_wg_slot() {
    _yt_slot="$1"
    _yt_aaaa="$2"
    _yt_iface=$(warp_interface_name "$_yt_slot")
    _yt_res=$(yt_guard_probe_pair_metric "iface" "$_yt_iface" "$_yt_aaaa" "0")
    printf '%s\n' "${_yt_res%%|*}"
}

yt_guard_probe_masque_port() {
    _yt_port="$1"
    _yt_aaaa="$2"
    case "$_yt_port" in
        ''|*[!0-9]*)
            _yt_res=$(yt_guard_probe_pair_metric "iface" "$_yt_port" "$_yt_aaaa" "0")
            ;;
        *)
            _yt_res=$(yt_guard_probe_pair_metric "socks" "$_yt_port" "$_yt_aaaa" "0")
            ;;
    esac
    printf '%s\n' "${_yt_res%%|*}"
}

yt_guard_probe_channel_detail() {
    _yt_ch="$1"
    _yt_aaaa="$2"
    _yt_with_rss="${3:-0}"
    case "$_yt_ch" in
        wg1|wg2|wg3)
            _yt_if=$(warp_interface_name "${_yt_ch#wg}")
            yt_guard_probe_pair_metric "iface" "$_yt_if" "$_yt_aaaa" "$_yt_with_rss"
            ;;
        mq_main)
            _yt_t=$(masque_lane_target main)
            case "$_yt_t" in
                ''|*[!0-9]*) yt_guard_probe_pair_metric "iface" "$_yt_t" "$_yt_aaaa" "$_yt_with_rss" ;;
                *) yt_guard_probe_pair_metric "socks" "$_yt_t" "$_yt_aaaa" "$_yt_with_rss" ;;
            esac
            ;;
        mq_backup)
            _yt_t=$(masque_lane_target backup)
            case "$_yt_t" in
                ''|*[!0-9]*) yt_guard_probe_pair_metric "iface" "$_yt_t" "$_yt_aaaa" "$_yt_with_rss" ;;
                *) yt_guard_probe_pair_metric "socks" "$_yt_t" "$_yt_aaaa" "$_yt_with_rss" ;;
            esac
            ;;
        *) printf '000|000|0.0|-|0.0|-\n' ;;
    esac
}

yt_guard_probe_channel() {
    _yt_ch="$1"
    _yt_aaaa="$2"
    _yt_res=$(yt_guard_probe_channel_detail "$_yt_ch" "$_yt_aaaa" "0")
    printf '%s\n' "${_yt_res%%|*}"
}

yt_guard_format_detail_tag() {
    _yt_fd_in="$1"
    _yt_fd_nc=$(printf '%s' "$_yt_fd_in" | cut -d'|' -f2)
    _yt_fd_nt=$(printf '%s' "$_yt_fd_in" | cut -d'|' -f3)
    _yt_fd_pc=$(printf '%s' "$_yt_fd_in" | cut -d'|' -f4)
    _yt_fd_pt=$(printf '%s' "$_yt_fd_in" | cut -d'|' -f5)
    _yt_fd_rc=$(printf '%s' "$_yt_fd_in" | cut -d'|' -f6)
    if [ "$_yt_fd_pc" = "-" ] || [ -z "$_yt_fd_pc" ]; then
        printf 'n=%s/%ss' "$_yt_fd_nc" "$_yt_fd_nt"
    elif [ "$_yt_fd_rc" != "-" ] && [ -n "$_yt_fd_rc" ]; then
        printf 'n=%s/%ss,p=%s/%ss,rss=%s' "$_yt_fd_nc" "$_yt_fd_nt" "$_yt_fd_pc" "$_yt_fd_pt" "$_yt_fd_rc"
    else
        printf 'n=%s/%ss,p=%s/%ss' "$_yt_fd_nc" "$_yt_fd_nt" "$_yt_fd_pc" "$_yt_fd_pt"
    fi
}

yt_guard_channel_label() {
    case "$1" in
        wg1) printf 'Kernel-通道1(sboxwg1)\n' ;;
        wg2) printf 'Kernel-通道2(sboxwg2)\n' ;;
        wg3) printf 'Kernel-通道3(sboxwg3)\n' ;;
        mq_main) printf 'MASQUE-主路(%s)\n' "$(masque_lane_disp main)" ;;
        mq_backup) printf 'MASQUE-备路(%s)\n' "$(masque_lane_disp backup)" ;;
        *) printf '%s\n' "$1" ;;
    esac
}

yt_guard_active_channels() {
    if [ "$WARP_MODE" = "masque" ]; then
        _yt_chs=""
        if masque_is_dual_arch && [ "$(masque_service_state sbox-usque-backup)" = "运行中" ]; then
            # 双路时将备路排在前面，确保两路均需刷新时先备后主无感滚动重启
            _yt_chs="mq_backup"
        fi
        if [ "$(masque_service_state sbox-usque)" = "运行中" ]; then
            _yt_chs="${_yt_chs:+$_yt_chs }mq_main"
        fi
        printf '%s\n' "$_yt_chs"
    else
        _yt_chs=""
        _yt_i=1
        while [ "$_yt_i" -le 3 ]; do
            _yt_if=$(warp_interface_name "$_yt_i")
            if ip link show dev "$_yt_if" 2>/dev/null | grep -q 'UP'; then
                _yt_chs="${_yt_chs:+$_yt_chs }wg${_yt_i}"
            fi
            _yt_i=$((_yt_i + 1))
        done
        printf '%s\n' "$_yt_chs"
    fi
}

yt_guard_is_transient_code() {
    case "${1:-000}" in
        000|5??) return 0 ;;
        *) return 1 ;;
    esac
}

yt_guard_refresh_and_verify_channel() {
    _yt_ch="$1"
    _yt_aaaa="$2"
    _yt_max_tries="$3"
    _yt_label=$(yt_guard_channel_label "$_yt_ch")

    case "$_yt_ch" in
        wg1|wg2|wg3)
            _yt_slot="${_yt_ch#wg}"
            if warp_refresh_slot_ip "$_yt_slot" "$_yt_max_tries" "yt" "$_yt_aaaa"; then
                return 0
            fi
            return 1
            ;;
        mq_main|mq_backup)
            _yt_role="main"
            _yt_port=$(masque_lane_target main)
            _yt_keep_bak="0"
            if [ "$_yt_ch" = "mq_backup" ]; then
                _yt_role="backup"
                _yt_port=$(masque_lane_target backup)
            elif masque_is_dual_arch && [ "$(masque_service_state sbox-usque-backup)" = "运行中" ]; then
                _yt_keep_bak="1"
                command -v warp_clash_api_select >/dev/null 2>&1 && \
                    warp_clash_api_select "sbox-warp-auto" "sbox-warp-2" >/dev/null 2>&1 || true
            fi
            _yt_try=1
            _yt_healed=0
            while [ "$_yt_try" -le "$_yt_max_tries" ]; do
                warp_log "YouTube 403 自愈: ${_yt_label} 开始第 ${_yt_try}/${_yt_max_tries} 次重启换 IP"
                if masque_refresh_one_nolock "$_yt_role" "$_yt_keep_bak"; then
                    _yt_rd=$(yt_guard_probe_channel_detail "$_yt_ch" "$_yt_aaaa" "0")
                    _yt_recheck=${_yt_rd%%|*}
                    _yt_rtag=$(yt_guard_format_detail_tag "$_yt_rd")
                    if [ "$_yt_recheck" != "403" ] && ! yt_guard_is_transient_code "$_yt_recheck"; then
                        warp_log "YouTube 403 自愈成功: ${_yt_label} 双接口复测通过 (${_yt_rtag})"
                        _yt_healed=1
                        break
                    fi
                    warp_log "YouTube 403 自愈复测: ${_yt_label} 第 ${_yt_try} 次重启后未通过 (${_yt_rtag})"
                fi
                _yt_try=$((_yt_try + 1))
                [ "$_yt_try" -le "$_yt_max_tries" ] && sleep 2
            done
            if [ "$_yt_role" = "main" ] && [ "$_yt_keep_bak" = "1" ] && [ "$_yt_healed" = "1" ]; then
                _yt_pin_val=""
                command -v warp_get_pin_lane >/dev/null 2>&1 && _yt_pin_val=$(warp_get_pin_lane 2>/dev/null || true)
                if [ "$_yt_pin_val" != "sbox-warp-2" ] && command -v warp_clash_api_select >/dev/null 2>&1; then
                    warp_clash_api_select "sbox-warp-auto" "sbox-warp-1" >/dev/null 2>&1 || true
                fi
            fi
            [ "$_yt_healed" = "1" ] && return 0
            return 1
            ;;
        *) return 1 ;;
    esac
}

yt_guard_run() (
    _yt_manual=0
    [ "${1:-}" = "--manual" ] && _yt_manual=1

    command -v warp_load_mode_env >/dev/null 2>&1 && warp_load_mode_env
    if ! command -v curl >/dev/null 2>&1; then
        warp_log "YouTube 403 巡检失败: 缺少 curl 命令 (PATH=${PATH})"
        [ "$_yt_manual" = "1" ] && err "❌ 缺少 curl 命令，无法执行检测"
        exit 1
    fi
    if [ "$WARP_MODE" = "masque" ]; then
        if [ "$INIT" = "openrc" ] && ! command -v rc-service >/dev/null 2>&1; then
            warp_log "YouTube 403 巡检失败: 缺少 rc-service 命令 (PATH=${PATH})"
            [ "$_yt_manual" = "1" ] && err "❌ 缺少 rc-service 命令"
            exit 1
        elif [ "$INIT" = "systemd" ] && ! command -v systemctl >/dev/null 2>&1; then
            warp_log "YouTube 403 巡检失败: 缺少 systemctl 命令 (PATH=${PATH})"
            [ "$_yt_manual" = "1" ] && err "❌ 缺少 systemctl 命令"
            exit 1
        fi
    else
        if ! command -v ip >/dev/null 2>&1 || ! command -v wg >/dev/null 2>&1; then
            warp_log "YouTube 403 巡检失败: 缺少 ip 或 wg 命令 (PATH=${PATH})"
            [ "$_yt_manual" = "1" ] && err "❌ 缺少 ip 或 wg 命令"
            exit 1
        fi
    fi

    if [ "$WARP_MODE" != "masque" ] && [ ! -f "$WARP_FILE" ]; then
        [ "$_yt_manual" = "1" ] && warn "⚠️ 尚未配置 WARP，跳过 YouTube 403 检测"
        exit 0
    fi
    if warp_is_paused; then
        [ "$_yt_manual" = "1" ] && info "ℹ️ WARP 当前处于暂停状态，跳过检测"
        exit 0
    fi
    if command -v warp_get_yt_stack >/dev/null 2>&1; then
        _yt_stack_mode=$(warp_get_yt_stack)
        if [ "$_yt_stack_mode" = "v4" ]; then
            yt_guard_state_set "YT_GUARD_LAST_SUMMARY" "YouTube 已固定走 V4，跳过 V6 巡检"
            yt_guard_state_set "YT_GUARD_MAIN_SUMMARY" "跳过(YT栈=V4)"
            [ "$_yt_manual" = "1" ] && info "ℹ️ 当前 YouTube 出口栈已固定为 IPv4 (yt-stack=v4)，已跳过 IPv6 403 巡检"
            exit 0
        fi
    fi

    _yt_prev_mode=$(yt_guard_state_get "YT_GUARD_MODE" "")
    if [ -n "$_yt_prev_mode" ] && [ "$_yt_prev_mode" != "$WARP_MODE" ]; then
        yt_guard_on_mode_switch "$WARP_MODE"
        warp_log "YouTube 403 守护检测到 WARP 模式切换 (${_yt_prev_mode} -> ${WARP_MODE})，已自动重置熔断状态"
    elif [ -z "$_yt_prev_mode" ]; then
        yt_guard_state_set "YT_GUARD_MODE" "$WARP_MODE"
    fi

    if ! warp_lock; then
        [ "$_yt_manual" = "1" ] && warn "⚠️ 已有 WARP 管理或巡检任务正在执行，本次跳过"
        exit 0
    fi
    trap 'warp_unlock' EXIT
    trap 'warp_unlock; exit 1' HUP INT TERM

    _yt_aaaa=$(yt_guard_get_aaaa 0 || true)
    if ! yt_guard_is_valid_v6 "$_yt_aaaa"; then
        warp_log "YouTube 403 巡检跳过: DoH 获取 www.youtube.com AAAA 失败"
        [ "$_yt_manual" = "1" ] && err "❌ DoH 获取 www.youtube.com AAAA 失败，请检查网络连通性"
        exit 1
    fi

    _yt_now=$(date +%s)
    yt_guard_state_set "YT_GUARD_LAST_CHECK" "$_yt_now"

    _yt_chs=$(yt_guard_active_channels)
    if [ -z "$_yt_chs" ]; then
        warp_log "YouTube 403 巡检跳过: 未检测到运行中的 WARP 通道 (mode=${WARP_MODE}, init=${INIT})"
        yt_guard_state_set "YT_GUARD_LAST_SUMMARY" "未检测到运行中的 WARP 通道"
        [ "$_yt_manual" = "1" ] && warn "⚠️ 当前没有运行中的 WARP 通道"
        exit 0
    fi
    if [ "$WARP_MODE" = "masque" ]; then
        _yt_max_retries="${YT_MAX_RETRIES:-2}"
    else
        _yt_max_retries="${YT_MAX_RETRIES:-1}"
    fi

    _yt_all_zero=1
    _yt_summary=""
    _yt_main_summary=""
    _yt_need_refresh=""

    for _yt_ch in $_yt_chs; do
        _yt_label=$(yt_guard_channel_label "$_yt_ch")
        _yt_cool_until=$(yt_guard_state_get "CH_${_yt_ch}_COOLDOWN" "0")
        case "$_yt_cool_until" in ''|*[!0-9]*) _yt_cool_until=0 ;; esac

        if [ "$_yt_manual" != "1" ] && [ "$_yt_cool_until" -gt "$_yt_now" ]; then
            _yt_left=$((_yt_cool_until - _yt_now))
            _yt_item="${_yt_label}:冷却(${_yt_left}s)"
            _yt_summary="${_yt_summary}${_yt_item} "
            yt_guard_is_main_channel "$_yt_ch" && _yt_main_summary="$_yt_item"
            _yt_all_zero=0
            continue
        fi

        _yt_d1=$(yt_guard_probe_channel_detail "$_yt_ch" "$_yt_aaaa" "1")
        _yt_code=${_yt_d1%%|*}
        _yt_tag1=$(yt_guard_format_detail_tag "$_yt_d1")
        [ "$_yt_code" != "000" ] && _yt_all_zero=0

        if yt_guard_is_transient_code "$_yt_code"; then
            warp_log "YouTube 403 巡检: ${_yt_label} 返回瞬态状态 (${_yt_tag1})，保留计数跳过刷新"
            _yt_item="${_yt_label}:跳过(${_yt_tag1})"
            _yt_summary="${_yt_summary}${_yt_item} "
            yt_guard_is_main_channel "$_yt_ch" && _yt_main_summary="$_yt_item"
            continue
        fi

        if [ "$_yt_code" != "403" ]; then
            yt_guard_state_set "CH_${_yt_ch}_STREAK" "0"
            yt_guard_state_set "CH_${_yt_ch}_COOLDOWN" "0"
            yt_guard_state_set "CH_${_yt_ch}_STATUS" "OK(${_yt_tag1})"
            _yt_item="${_yt_label}:正常(${_yt_tag1})"
            _yt_summary="${_yt_summary}${_yt_item} "
            yt_guard_is_main_channel "$_yt_ch" && _yt_main_summary="$_yt_item"
            continue
        fi

        # 3 选 2 防抖判定（专门捕获抖动型 403）：
        # 首次命中 403 后等待 3s 做第 2 次双接口复测；
        # 若第 2 次仍 403 立即换 IP；若非 403 则再等 3s 做第 3 次，再中 403 判为抖动型风控触发换 IP。
        sleep "$YT_DEBOUNCE_DELAY"
        _yt_d2=$(yt_guard_probe_channel_detail "$_yt_ch" "$_yt_aaaa" "0")
        _yt_code2=${_yt_d2%%|*}
        _yt_tag2=$(yt_guard_format_detail_tag "$_yt_d2")
        [ "$_yt_code2" != "000" ] && _yt_all_zero=0
        if [ "$_yt_code2" = "403" ]; then
            warp_log "YouTube 403 确认: ${_yt_label} 连续 2 次命中 403 (${_yt_tag1} -> ${_yt_tag2})，准备换 IP"
            _yt_need_refresh="${_yt_need_refresh:+$_yt_need_refresh }$_yt_ch"
            continue
        fi

        sleep "$YT_DEBOUNCE_DELAY"
        _yt_d3=$(yt_guard_probe_channel_detail "$_yt_ch" "$_yt_aaaa" "0")
        _yt_code3=${_yt_d3%%|*}
        _yt_tag3=$(yt_guard_format_detail_tag "$_yt_d3")
        [ "$_yt_code3" != "000" ] && _yt_all_zero=0
        if [ "$_yt_code3" = "403" ]; then
            warp_log "YouTube 403 抖动确诊: ${_yt_label} 3 选 2 命中 403 (${_yt_tag1} -> ${_yt_tag2} -> ${_yt_tag3})，准备换 IP"
            yt_guard_history_append "FLAP" "${_yt_label} 抖动型 403 确诊 (${_yt_tag1} -> ${_yt_tag2} -> ${_yt_tag3})"
            _yt_need_refresh="${_yt_need_refresh:+$_yt_need_refresh }$_yt_ch"
            continue
        fi

        if ! yt_guard_is_transient_code "$_yt_code2" && ! yt_guard_is_transient_code "$_yt_code3"; then
            yt_guard_state_set "CH_${_yt_ch}_STREAK" "0"
            yt_guard_state_set "CH_${_yt_ch}_COOLDOWN" "0"
            yt_guard_state_set "CH_${_yt_ch}_STATUS" "OK(${_yt_tag3})"
            warp_log "YouTube 403 防抖: ${_yt_label} 后续 2 次复测均恢复 (${_yt_tag2} -> ${_yt_tag3})，跳过刷新"
            yt_guard_history_append "DEBOUNCE" "${_yt_label} 首次 403，后续 2 次恢复 (${_yt_tag1} -> ${_yt_tag2} -> ${_yt_tag3})"
            _yt_item="${_yt_label}:防抖恢复(${_yt_tag3})"
        else
            warp_log "YouTube 403 防抖: ${_yt_label} 复测含瞬态超时/5xx (${_yt_tag1} -> ${_yt_tag2} -> ${_yt_tag3})，保留计数跳过刷新"
            yt_guard_history_append "DEBOUNCE" "${_yt_label} 首次 403，复测含瞬态 (${_yt_tag1} -> ${_yt_tag2} -> ${_yt_tag3})"
            _yt_item="${_yt_label}:观察(${_yt_tag2}/${_yt_tag3})"
        fi
        _yt_summary="${_yt_summary}${_yt_item} "
        yt_guard_is_main_channel "$_yt_ch" && _yt_main_summary="$_yt_item"
        continue
    done

    # 若全部通道均返回 000（如 Google CDN 节点变动），失效 AAAA 缓存以便下轮刷新
    if [ "$_yt_all_zero" = "1" ]; then
        yt_guard_invalidate_aaaa_cache
    fi

    # 执行刷新（MASQUE 双路同时 403 时已按 先备后主 排好序）
    for _yt_ch in $_yt_need_refresh; do
        _yt_label=$(yt_guard_channel_label "$_yt_ch")
        if yt_guard_refresh_and_verify_channel "$_yt_ch" "$_yt_aaaa" "$_yt_max_retries"; then
            yt_guard_state_set "CH_${_yt_ch}_STREAK" "0"
            yt_guard_state_set "CH_${_yt_ch}_COOLDOWN" "0"
            yt_guard_state_set "CH_${_yt_ch}_STATUS" "HEALED"
            _yt_total=$(yt_guard_state_get "YT_GUARD_TOTAL_HEALED" "0")
            case "$_yt_total" in ''|*[!0-9]*) _yt_total=0 ;; esac
            yt_guard_state_set "YT_GUARD_TOTAL_HEALED" "$((_yt_total + 1))"
            yt_guard_state_set "YT_GUARD_LAST_HEAL" "$(date '+%Y-%m-%d %H:%M:%S')"
            yt_guard_history_append "HEAL" "${_yt_label} 403 自愈换 IP 成功"
            _yt_item="${_yt_label}:已自愈"
            _yt_summary="${_yt_summary}${_yt_item} "
            yt_guard_is_main_channel "$_yt_ch" && _yt_main_summary="$_yt_item"
        else
            _yt_streak=$(yt_guard_state_get "CH_${_yt_ch}_STREAK" "0")
            case "$_yt_streak" in ''|*[!0-9]*) _yt_streak=0 ;; esac
            _yt_streak=$((_yt_streak + 1))
            yt_guard_state_set "CH_${_yt_ch}_STREAK" "$_yt_streak"
            if [ "$_yt_streak" -ge "$YT_CIRCUIT_THRESHOLD" ]; then
                _yt_cool_sec=$(yt_guard_cooldown_step "$_yt_streak")
                _yt_until=$(( $(date +%s) + _yt_cool_sec ))
                yt_guard_state_set "CH_${_yt_ch}_COOLDOWN" "$_yt_until"
                yt_guard_state_set "CH_${_yt_ch}_STATUS" "COOLDOWN(${_yt_cool_sec}s)"
                warp_log "YouTube 403 熔断: ${_yt_label} 连续 ${_yt_streak} 轮刷新失败，进入冷却 ${_yt_cool_sec}s"
                yt_guard_history_append "COOLDOWN" "${_yt_label} 连续 ${_yt_streak} 轮失败，熔断冷却 ${_yt_cool_sec}s"
                _yt_item="${_yt_label}:熔断(${_yt_cool_sec}s)"
                _yt_summary="${_yt_summary}${_yt_item} "
                yt_guard_is_main_channel "$_yt_ch" && _yt_main_summary="$_yt_item"
            else
                yt_guard_state_set "CH_${_yt_ch}_STATUS" "FAIL(${_yt_streak})"
                warp_log "YouTube 403 自愈未脱离: ${_yt_label} 本轮刷新后仍为 403 (连败=${_yt_streak}/${YT_CIRCUIT_THRESHOLD})"
                yt_guard_history_append "FAIL" "${_yt_label} 刷新后仍为 403 (连败=${_yt_streak}/${YT_CIRCUIT_THRESHOLD})"
                _yt_item="${_yt_label}:仍403(${_yt_streak})"
                _yt_summary="${_yt_summary}${_yt_item} "
                yt_guard_is_main_channel "$_yt_ch" && _yt_main_summary="$_yt_item"
            fi
        fi
    done

    if [ -n "$_yt_summary" ]; then
        yt_guard_state_set "YT_GUARD_LAST_SUMMARY" "$_yt_summary"
        yt_guard_state_set "YT_GUARD_MAIN_SUMMARY" "${_yt_main_summary:-$_yt_summary}"
        yt_guard_history_append "CHECK" "$_yt_summary"
        yt_guard_history_prune
    fi
    if [ "$WARP_MODE" = "masque" ]; then
        rm -f /tmp/.sbox_masque_exit_cache 2>/dev/null || true
    else
        warp_invalidate_exit_ip_cache
    fi
    [ "$_yt_manual" = "1" ] && info "✅ YouTube IPv6 巡检完成: ${_yt_summary:-无异常}"
    exit 0
)

yt_guard_schedule_type() {
    if [ "$INIT" = "openrc" ] || [ "$OS_TYPE" = "alpine" ]; then
        printf 'openrc-cron\n'
    elif [ "$INIT" = "systemd" ] && command -v systemctl >/dev/null 2>&1; then
        printf 'systemd-timer\n'
    elif [ -d /etc/cron.d ]; then
        printf 'cron-d\n'
    else
        printf 'none\n'
    fi
}

yt_guard_is_enabled() {
    case "$(yt_guard_schedule_type)" in
        openrc-cron)
            [ -f /etc/crontabs/root ] && grep -qF "$YT_GUARD_CRON_TAG" /etc/crontabs/root 2>/dev/null
            ;;
        systemd-timer)
            systemctl is-enabled "${YT_GUARD_TIMER_NAME}.timer" >/dev/null 2>&1
            ;;
        cron-d)
            [ -f "$YT_GUARD_CRON_FILE" ]
            ;;
        *) return 1 ;;
    esac
}

yt_guard_normalize_interval() {
    _yt_raw="$1"
    for _yt_cand in 5 6 10 12 15 20 30 60 120 180 240 360 480 720 1440; do
        if [ "$_yt_raw" -le "$_yt_cand" ]; then
            printf '%s\n' "$_yt_cand"
            return 0
        fi
    done
    printf '1440\n'
}

yt_guard_format_cron_expr() {
    _yt_m="$1"
    if [ "$_yt_m" -lt 60 ]; then
        printf '*/%s * * * *\n' "$_yt_m"
    elif [ "$_yt_m" -eq 60 ]; then
        printf '0 * * * *\n'
    elif [ "$_yt_m" -eq 1440 ]; then
        printf '0 0 * * *\n'
    else
        printf '0 */%s * * *\n' "$((_yt_m / 60))"
    fi
}

yt_guard_enable() {
    _yt_raw_min="${1:-$YT_GUARD_DEFAULT_INTERVAL}"
    case "$_yt_raw_min" in
        ''|*[!0-9]*|0)
            err "❌ 巡检间隔必须为正整数（分钟）"
            return 1
            ;;
    esac
    _yt_min=$(yt_guard_normalize_interval "$_yt_raw_min")
    if [ "$_yt_min" != "$_yt_raw_min" ]; then
        warn "⚠️ 为保证整点周期均匀（5-59m 须整除 60；小时须整除 24），巡检间隔已由 ${_yt_raw_min} 分钟规范化为 ${_yt_min} 分钟"
    fi
    _yt_cron_expr=$(yt_guard_format_cron_expr "$_yt_min")

    _yt_cmd="/usr/local/bin/sbox warp yt-guard run"
    case "$(yt_guard_schedule_type)" in
        openrc-cron)
            mkdir -p /etc/crontabs || return 1
            _yt_ctmp="/etc/crontabs/root.yt.$$"
            if [ -f /etc/crontabs/root ]; then
                grep -vF "$YT_GUARD_CRON_TAG" /etc/crontabs/root > "$_yt_ctmp" 2>/dev/null || : > "$_yt_ctmp"
            else
                : > "$_yt_ctmp"
            fi
            printf '%s %s >/dev/null 2>&1 %s\n' "$_yt_cron_expr" "$_yt_cmd" "$YT_GUARD_CRON_TAG" >> "$_yt_ctmp"
            chmod 600 "$_yt_ctmp" 2>/dev/null || true
            mv -f "$_yt_ctmp" /etc/crontabs/root
            if command -v rc-update >/dev/null 2>&1; then
                rc-update show default 2>/dev/null | grep -qw crond || rc-update add crond default >/dev/null 2>&1 || true
            fi
            if command -v rc-service >/dev/null 2>&1; then
                if rc-service crond status >/dev/null 2>&1; then
                    rc-service crond restart >/dev/null 2>&1 || true
                else
                    rc-service crond start >/dev/null 2>&1 || true
                fi
                if ! rc-service crond status >/dev/null 2>&1; then
                    warn "⚠️ OpenRC crond 未处于运行状态，请手动执行 rc-service crond start"
                fi
            fi
            ;;
        systemd-timer)
            cat > "/etc/systemd/system/${YT_GUARD_TIMER_NAME}.service" <<EOF
[Unit]
Description=sbox WARP YouTube IPv6 403 guard check
After=network-online.target

[Service]
Type=oneshot
ExecStart=${_yt_cmd}
EOF
            cat > "/etc/systemd/system/${YT_GUARD_TIMER_NAME}.timer" <<EOF
[Unit]
Description=sbox WARP YouTube IPv6 403 guard timer (${_yt_min}m)

[Timer]
OnBootSec=2min
OnUnitActiveSec=${_yt_min}min
AccuracySec=30s
Persistent=false

[Install]
WantedBy=timers.target
EOF
            systemctl daemon-reload
            systemctl enable --now "${YT_GUARD_TIMER_NAME}.timer" >/dev/null 2>&1 || {
                err "❌ 启用 ${YT_GUARD_TIMER_NAME}.timer 失败"
                return 1
            }
            ;;
        cron-d)
            cat > "$YT_GUARD_CRON_FILE" <<EOF
SHELL=/bin/sh
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
${_yt_cron_expr} root ${_yt_cmd} >/dev/null 2>&1
EOF
            chmod 644 "$YT_GUARD_CRON_FILE"
            ;;
        *)
            err "❌ 未检测到支持的 cron 或 systemd timer 环境"
            return 1
            ;;
    esac

    yt_guard_state_set "YT_GUARD_INTERVAL" "$_yt_min"
    warp_log "YouTube 403 自动守护已开启 (周期: 每 ${_yt_min} 分钟)"
    info "✅ 已开启 YouTube IPv6 403 自动守护（每 ${_yt_min} 分钟巡检一次，零常驻内存）"
    info "⏳ 正在执行首次 YouTube IPv6 出口健康检查（约 5-15 秒），请稍候..."
    yt_guard_run --manual || true
}

yt_guard_uninstall() {
    if [ -f /etc/crontabs/root ] && grep -qF "$YT_GUARD_CRON_TAG" /etc/crontabs/root 2>/dev/null; then
        _yt_ctmp="/etc/crontabs/root.yt.$$"
        grep -vF "$YT_GUARD_CRON_TAG" /etc/crontabs/root > "$_yt_ctmp" 2>/dev/null || : > "$_yt_ctmp"
        chmod 600 "$_yt_ctmp" 2>/dev/null || true
        mv -f "$_yt_ctmp" /etc/crontabs/root
        if command -v rc-service >/dev/null 2>&1 && rc-service crond status >/dev/null 2>&1; then
            rc-service crond restart >/dev/null 2>&1 || true
        fi
    fi
    if command -v systemctl >/dev/null 2>&1; then
        systemctl disable --now "${YT_GUARD_TIMER_NAME}.timer" >/dev/null 2>&1 || true
        rm -f "/etc/systemd/system/${YT_GUARD_TIMER_NAME}.timer" "/etc/systemd/system/${YT_GUARD_TIMER_NAME}.service"
        systemctl daemon-reload >/dev/null 2>&1 || true
    fi
    rm -f "$YT_GUARD_CRON_FILE" "$YT_GUARD_STATE" "$YT_AAAA_CACHE" 2>/dev/null || true
}

yt_guard_disable() {
    yt_guard_uninstall
    warp_log "YouTube 403 自动守护已关闭并清理定时任务与状态缓存"
    info "✅ 已关闭 YouTube IPv6 403 自动守护（定时任务与缓存已清理）"
}

yt_guard_reset() {
    yt_guard_reset_channels
    yt_guard_invalidate_aaaa_cache
    warp_log "YouTube 403 守护冷却状态已手动重置"
    yt_guard_history_append "RESET" "手动重置熔断冷却与 AAAA 缓存"
    info "✅ 已清除所有通道的熔断冷却与 AAAA 缓存"
}

yt_guard_badge() {
    if ! yt_guard_is_enabled; then
        printf '已关闭\n'
        return 0
    fi
    _yt_now=$(date +%s)
    _yt_in_cool=0
    if [ "$WARP_MODE" = "masque" ]; then
        _yt_badge_chs="mq_main mq_backup"
    else
        _yt_badge_chs="wg1 wg2 wg3"
    fi
    for _yt_ch in $_yt_badge_chs; do
        _yt_cu=$(yt_guard_state_get "CH_${_yt_ch}_COOLDOWN" "0")
        case "$_yt_cu" in ''|*[!0-9]*) _yt_cu=0 ;; esac
        if [ "$_yt_cu" -gt "$_yt_now" ]; then
            _yt_in_cool=1
            break
        fi
    done
    if [ "$_yt_in_cool" = "1" ]; then
        printf '已开启 · 部分通道冷却中\n'
    else
        printf '已开启 (%sm)\n' "$(yt_guard_state_get YT_GUARD_INTERVAL "$YT_GUARD_DEFAULT_INTERVAL")"
    fi
}

yt_guard_show_home_summary() {
    if [ "$WARP_MODE" != "masque" ] && [ ! -f "$WARP_FILE" ]; then
        return 0
    fi
    _yt_int=$(yt_guard_state_get "YT_GUARD_INTERVAL" "$YT_GUARD_DEFAULT_INTERVAL")
    _yt_now=$(date +%s)
    if yt_guard_is_enabled; then
        _yt_sched_ok=1
        case "$(yt_guard_schedule_type)" in
            openrc-cron)
                command -v rc-service >/dev/null 2>&1 && ! rc-service crond status >/dev/null 2>&1 && _yt_sched_ok=0
                ;;
            systemd-timer)
                command -v systemctl >/dev/null 2>&1 && ! systemctl is-active --quiet "${YT_GUARD_TIMER_NAME}.timer" 2>/dev/null && _yt_sched_ok=0
                ;;
        esac
        _yt_in_cool=0
        if [ "$WARP_MODE" = "masque" ]; then
            _yt_bchs="mq_main mq_backup"
        else
            _yt_bchs="wg1 wg2 wg3"
        fi
        for _yt_ch in $_yt_bchs; do
            _yt_cu=$(yt_guard_state_get "CH_${_yt_ch}_COOLDOWN" "0")
            case "$_yt_cu" in ''|*[!0-9]*) _yt_cu=0 ;; esac
            if [ "$_yt_cu" -gt "$_yt_now" ]; then
                _yt_in_cool=1
                break
            fi
        done
        if [ "$_yt_sched_ok" -eq 1 ]; then
            _yt_eff="${C_G}生效中${C_N}"
        else
            _yt_eff="${C_R}调度未运行${C_N}"
        fi
        [ "$_yt_in_cool" -eq 1 ] && _yt_eff="${_yt_eff} · ${C_Y}冷却中${C_N}"
        _yt_state_txt="${C_G}● 已开启${C_N} ${C_D}(每 ${_yt_int}m · ${_yt_eff}${C_D})${C_N}"
    else
        _yt_state_txt="${C_D}○ 已关闭${C_N}"
    fi

    _yt_last=$(yt_guard_state_get "YT_GUARD_LAST_CHECK" "0")
    _yt_last_str="从未"
    case "$_yt_last" in
        ''|*[!0-9]*|0) ;;
        *) _yt_last_str=$(date -d "@$_yt_last" '+%H:%M:%S' 2>/dev/null || date -D '%s' -d "$_yt_last" '+%H:%M:%S' 2>/dev/null || printf '%s' "$_yt_last") ;;
    esac
    _yt_sum=$(yt_guard_state_get "YT_GUARD_MAIN_SUMMARY" "")
    if [ -z "$_yt_sum" ]; then
        _yt_sum=$(yt_guard_state_get "YT_GUARD_LAST_SUMMARY" "")
        if [ -n "$_yt_sum" ]; then
            if [ "$WARP_MODE" = "masque" ]; then
                _yt_main_part=$(printf '%s' "$_yt_sum" | tr ' ' '\n' | grep 'MASQUE-主路' | head -n 1 || true)
            else
                _yt_main_part=$(printf '%s' "$_yt_sum" | tr ' ' '\n' | grep 'Kernel-通道1' | head -n 1 || true)
            fi
            [ -n "$_yt_main_part" ] && _yt_sum="$_yt_main_part"
        fi
    fi
    if [ -n "$_yt_sum" ]; then
        printf '  %b403 巡检%b   %b  %b|%b  %b上次 %s · %s%b\n' \
            "$C_D" "$C_N" "$_yt_state_txt" "$C_L" "$C_N" "$C_D" "$_yt_last_str" "$_yt_sum" "$C_N"
    else
        printf '  %b403 巡检%b   %b  %b|%b  %b上次 %s%b\n' \
            "$C_D" "$C_N" "$_yt_state_txt" "$C_L" "$C_N" "$C_D" "$_yt_last_str" "$C_N"
    fi

    _yt_last_log=""
    if [ -f "$WARP_LOG" ]; then
        if [ "$WARP_MODE" = "masque" ]; then
            _yt_last_log=$(grep -E 'YouTube 403 自愈|重启换 IP 完成|重启刷新完成|重注册完成' "$WARP_LOG" 2>/dev/null | grep -E 'MASQUE[- ]主路' | tail -n 1 || true)
        else
            _yt_last_log=$(grep -E 'YouTube 403 自愈|刷新 IP 成功|刷新成功' "$WARP_LOG" 2>/dev/null | grep -E 'Kernel-通道1|通道 1 ' | tail -n 1 || true)
        fi
    fi
    if [ -z "$_yt_last_log" ] && [ -f "$YT_GUARD_HISTORY" ]; then
        if [ "$WARP_MODE" = "masque" ]; then
            _yt_last_log=$(awk -F'|' '$3 == "HEAL" && $4 ~ /MASQUE[- ]主路/ { line = "[" $2 "] " $4 } END { if (line != "") print line }' "$YT_GUARD_HISTORY" 2>/dev/null || true)
        else
            _yt_last_log=$(awk -F'|' '$3 == "HEAL" && $4 ~ /Kernel-通道1/ { line = "[" $2 "] " $4 } END { if (line != "") print line }' "$YT_GUARD_HISTORY" 2>/dev/null || true)
        fi
    fi
    printf '  %b最近换IP%b   %b%s%b\n' \
        "$C_D" "$C_N" "$C_D" "${_yt_last_log:-暂无主路换 IP 记录}" "$C_N"
}

yt_guard_status() {
    command -v warp_load_mode_env >/dev/null 2>&1 && warp_load_mode_env
    menu_title "YouTube IPv6 403 自动守护状态"
    if yt_guard_is_enabled; then
        _yt_st="已开启"
    else
        _yt_st="已关闭"
    fi
    _yt_int=$(yt_guard_state_get "YT_GUARD_INTERVAL" "$YT_GUARD_DEFAULT_INTERVAL")
    _yt_last=$(yt_guard_state_get "YT_GUARD_LAST_CHECK" "0")
    _yt_last_str="从未执行"
    case "$_yt_last" in
        ''|*[!0-9]*|0) ;;
        *) _yt_last_str=$(date -d "@$_yt_last" '+%Y-%m-%d %H:%M:%S' 2>/dev/null || date -D '%s' -d "$_yt_last" '+%Y-%m-%d %H:%M:%S' 2>/dev/null || printf '%s' "$_yt_last") ;;
    esac
    _yt_aaaa_disp="未缓存"
    if [ -s "$YT_AAAA_CACHE" ]; then
        _yt_aaaa_disp=$(cut -d'|' -f2 "$YT_AAAA_CACHE" 2>/dev/null || printf '未缓存')
    fi
    echo "  守护状态  : $_yt_st (调度: $(yt_guard_schedule_type), 周期: 每 ${_yt_int} 分钟)"
    echo "  WARP 模式 : $WARP_MODE"
    echo "  AAAA 缓存 : $_yt_aaaa_disp"
    echo "  上次巡检  : $_yt_last_str"
    echo "  巡检摘要  : $(yt_guard_state_get YT_GUARD_LAST_SUMMARY '暂无')"
    echo "  累计自愈  : $(yt_guard_state_get YT_GUARD_TOTAL_HEALED '0') 次 (最近: $(yt_guard_state_get YT_GUARD_LAST_HEAL '无'))"
    echo "  ----------------------------------------------------------------"
    _yt_now=$(date +%s)
    _yt_chs=$(yt_guard_active_channels)
    if [ -n "$_yt_chs" ]; then
        for _yt_ch in $_yt_chs; do
            _yt_lbl=$(yt_guard_channel_label "$_yt_ch")
            _yt_cs=$(yt_guard_state_get "CH_${_yt_ch}_STATUS" "未检测")
            _yt_sk=$(yt_guard_state_get "CH_${_yt_ch}_STREAK" "0")
            _yt_cu=$(yt_guard_state_get "CH_${_yt_ch}_COOLDOWN" "0")
            case "$_yt_cu" in ''|*[!0-9]*) _yt_cu=0 ;; esac
            if [ "$_yt_cu" -gt "$_yt_now" ]; then
                _yt_cool_str="冷却剩余 $((_yt_cu - _yt_now))s"
            else
                _yt_cool_str="正常"
            fi
            printf '  %-24s | 状态: %-14s | 连败: %s | %s\n' "$_yt_lbl" "$_yt_cs" "$_yt_sk" "$_yt_cool_str"
        done
    else
        echo "  当前无运行中的 WARP 通道"
    fi
}

yt_guard_history_show() {
    yt_guard_history_prune
    menu_title "YouTube IPv6 403 巡检与自愈历史（近 ${YT_GUARD_HISTORY_DAYS} 天）"
    if [ ! -s "$YT_GUARD_HISTORY" ]; then
        warn "暂无近 ${YT_GUARD_HISTORY_DAYS} 天的 403 巡检历史记录"
        echo "  提示: 开启自动守护或执行一次手动巡检后，将自动记录每次巡检与自愈事件。"
        return 0
    fi

    awk -F'|' '
        $3 == "CHECK" { checks++ }
        $3 == "DEBOUNCE" { debounces++ }
        $3 == "FLAP" { flaps++ }
        $3 == "HEAL" { heals++ }
        $3 == "FAIL" { fails++ }
        $3 == "COOLDOWN" { cooldowns++ }
        END {
            printf "  统计概览  : 巡检 %d 次 | 防抖恢复 %d 次 | 抖动确诊 %d 次 | 自愈成功 %d 次 | 自愈失败 %d 次 | 熔断 %d 次\n",
                checks+0, debounces+0, flaps+0, heals+0, fails+0, cooldowns+0
        }
    ' "$YT_GUARD_HISTORY"
    echo "  日志文件  : $YT_GUARD_HISTORY"
    echo "  ----------------------------------------------------------------"
    echo "  【异常 / 防抖 / 自愈 / 熔断事件（近 ${YT_GUARD_HISTORY_DAYS} 天）】"
    _yt_events=$(awk -F'|' '$3 != "CHECK" { printf "  [%s] [%-8s] %s\n", $2, $3, $4 }' "$YT_GUARD_HISTORY" 2>/dev/null | tail -n 50 || true)
    if [ -n "$_yt_events" ]; then
        printf '%s\n' "$_yt_events"
    else
        echo "  近 ${YT_GUARD_HISTORY_DAYS} 天无 403 异常、防抖或换 IP 记录"
    fi
    echo "  ----------------------------------------------------------------"
    echo "  【最近 30 次巡检记录】"
    awk -F'|' '$3 == "CHECK" { printf "  [%s] %s\n", $2, $4 }' "$YT_GUARD_HISTORY" 2>/dev/null | tail -n 30 || true
}

yt_guard_menu() {
    while true; do
        menu_title "YouTube IPv6 403 自动守护 [$(yt_guard_badge)]"
        menu_option 1 "开启 / 更新巡检周期（默认每 10 分钟，零常驻）"
        menu_option 2 "立即执行一次手动巡检（忽略冷却期）"
        menu_option 3 "查看状态、14 天历史与近期日志"
        menu_option 4 "重置熔断冷却状态"
        menu_option 5 "关闭自动守护并清理定时任务"
        menu_option 0 "返回"
        ask_menu "请选择 [0-5]: "
        _yt_sel="$REPLY"
        case "$_yt_sel" in
            1)
                ask "请输入巡检周期（分钟，支持 5/6/10/12/15/20/30/60/120..1440）[默认 10]: "
                _yt_m=$(printf '%s' "${REPLY:-10}" | tr -d ' \t\r')
                yt_guard_enable "$_yt_m"
                pause
                ;;
            2)
                info "⏳ 正在手动巡检 WARP 出口 YouTube IPv6 状态（约 5-15 秒），请稍候..."
                yt_guard_run --manual
                warp_invalidate_exit_ip_cache
                pause
                ;;
            3)
                yt_guard_status
                echo ""
                yt_guard_history_show
                echo ""
                menu_section "近期 WARP 日志（末 30 行）"
                tail -n 30 "$WARP_LOG" 2>/dev/null || warn "暂无 WARP 日志"
                pause
                ;;
            4) yt_guard_reset; pause ;;
            5) yt_guard_disable; pause ;;
            0|q|Q) return 0 ;;
            *) warn "无效输入: $_yt_sel"; pause ;;
        esac
    done
}

yt_guard_command() {
    _yt_sub="${1:-status}"
    case "$_yt_sub" in
        on|enable) shift || true; yt_guard_enable "${1:-$YT_GUARD_DEFAULT_INTERVAL}" ;;
        off|disable) yt_guard_disable ;;
        status) yt_guard_status ;;
        history|log) yt_guard_history_show ;;
        check|run)
            if [ "$_yt_sub" = "check" ]; then
                yt_guard_run --manual
            else
                yt_guard_run
            fi
            ;;
        reset) yt_guard_reset ;;
        menu) yt_guard_menu ;;
        *)
            err "用法: sbox warp yt-guard [on [分钟]|off|status|history|check|reset|menu]"
            return 2
            ;;
    esac
}

# === [embedded: origin.age] ===
write_embedded_origin_age() {
    cat <<'__EMBEDDED_ORIGIN_AGE_EOF__' > "$1"
-----BEGIN AGE ENCRYPTED FILE-----
YWdlLWVuY3J5cHRpb24ub3JnL3YxCi0+IHNjcnlwdCAyZWRLc1ZWbzZWMms3Vnl1
WjlZWWZnIDE0CnVWNnZYbW4rblNLbEQzanlQdXdxVy8wajYwa1cxWUNaQUVuUytn
Nko1NkUKLS0tIEhEYXQ0TXJPb2lXOFNuVW9mck1Kd1hOUDU5TmFka1pwV09Pem1z
ZHZqWGcKtEagVik01P5l5QnWTSQDvFk3NcRzr/+AEML3rU/I31JA40lHsR01InB0
64AEcPz0u3OBuiYSV9rpGCrZK9ETsIef7xduCvud3UlrKwoexPO9U+dmvBznt1xP
vyN3Ac7LySn1M2oDEKeiTxsIJIkxvMu5TNqMBeTlbttFXAYvbpKXkddGJFvvuIqL
M8j4fb2V235aIRCorkbjx0SCQr8bhywjIpHBWfWrgpDD77rqmrrlT0/HLs+DimP2
4CSMpx+tXxt5eBep+Xu/PUJxWDXVxoI+5nDGHt7CfoLfCK4GFl80ESndHgTM8E8a
oR7cRUfDNM2QUHcfe/7I8z7LxJhYuUgOB1qTZ0kHK46vczlQ2Dg3BQ4djGklCX5h
hxfd7V+7e2uAQe61so9MyVQAapLyKZ2XRNtV7zV+MA2dqXKSKsAGR9trabSXsq2O
B1/cfwb1Ki1wEnlWuOQcPqtt7OEmSTC1Is0Bhym6+MGIcb7C6NVnT/Uj2NEeDAkm
b7lze5BdY68bNSM/QwdWW/TmT+2nLqqYrJzp6MeRYg45JPwm0lZTGkO8Oo7ki3BB
4/nfOsE3wIudhXC1byMqKo9aMmY45MN+p4mpqVndGeAJ40ncEM7HzR5Bf5QwbdTU
q4AymswpYNYfNwyVmzlTHn7HtYHVYRDPC/1N9P85D3yscdK7Ei1OYcNrkdVpfCIS
ZIR0NNzJ7NDj9SMV7BOJGND0frtTtB5fsUjPXT3TWSsbKh8RoONm06H6sPejXsQe
7XRfY6eH/D/yAWk+CqWhsADg+OeyORja03/ULwdyb88PDeVWySgfYG7H0XQESKkw
vT4P4XIb+ws1Q1scCtRM/uz1Tu1qnlRbxurVcHQlo/MRlZJZVoBuSkEf0Svpkesh
sz8VOT8yjMubUuZ6fUdMbYBrS0S34MjPhNyvmvqHi3lSmlYMCHlOQ7XYMMckMpTc
4MD3DfgDJAdaU4xKVolBl86J/qpQyky+I8XKnWcZNeG9rykyCD6IjdCi6MY5eSbK
lP8QR1OTaYHorNwitZ7dlbzBdgEqTwaUXyit1nYQ1V3zqpy8uJY1H2yTCXAwFvfl
SE8bxynMEYPplc4vJIkbX8uPMYz7shMT9N5O6RcKXO2UHD1fmEwRtZoCgu1HwCEX
eox6kjROQxqW09n9e34X3SpVt9JgIFVasss4bP+OqDKmTXeIYv7BlVteTYsBEIaz
SMR8a43+2QsjH30HVRQl7ULyi5vTHFIMTvDguORXLIK2A/1i76OUlV0Tm1guHH5r
ZKtCfEc7hYTHLUPFpWs1le/BQur7Aa2NWkPdEIx1KyqDXzsNwn2ypHAmzkqv1qSI
74Dqb3V4+wm8e47qqfPL0/dm5Bn+NFIibVCPnwe8KzPGhpyfIG9yAALUjks2ftn4
YyTKL66rKkqfpW77kDs/VtDVlIAu54igZBIy6f3KE6qhxcJVbU37b7Lp9vwqETJ+
jTUruYgtUBFVk9n/0J1EaLP2z0kbHmSalMUAJVkPrPkjtGPL4BTMUJK20naimzjl
qfNtK4Zs5iQvibGEcWGPc3FUj0uw+RNNia+rmRC4iiz+diO/InFUrKFDAAsv8UIX
zD0WTy+CXDkKYmxS94NTKgzcpRTXAZ9OtYaRBaSjGPIQ0sHk16QDO6MBaKl4zLtR
iRrKG2g9LzAe84pnO+bB9/C0uNT/DKCBiYQKC1isoCgUpTboiRZF1q1E9OQYSqPG
KAJqpRfLyV+qK15GS6noqB5a1jT55M4q7ugulDtSY+PsTVb6lib1HfU1NtC9sdwk
/UANF6S+fQx/z0KQJOcn/ONYcGdndyoc5pjJzVvKHeubBI5S5DIhrVpNlfa1/gHE
mxbRmdTabTVaw+JqL6pc4RxmVyS7jCvaqy9Karl/6GGbMTO2/w8gYJtuILb9sx/C
Ei9gJfcvSzncF3Apdm+A/g6nkx6C
-----END AGE ENCRYPTED FILE-----
__EMBEDDED_ORIGIN_AGE_EOF__
}

# === [module: 90_main.sh] ===
# ------------------------------------------------------------------------------
# sing-box 更新/自启/卸载、主菜单与入口路由
# ------------------------------------------------------------------------------
update_core() {
    OLDV=$(core_version)
    info "当前核心版本: $OLDV，正在检查最新版..."
    install_sbox_deps || return 1
    download_core || return 1
    NEWV=$(core_version)
    restart_and_check
    info "✅ 核心版本: $OLDV -> $NEWV"
}

repair_autostart() {
    write_service
    install_self
    if command -v warp_load_mode_env >/dev/null 2>&1; then
        warp_load_mode_env
        if [ "$WARP_MODE" = "masque" ] && command -v masque_install_services >/dev/null 2>&1; then
            masque_install_services || true
            if ! warp_is_paused && command -v masque_service_action >/dev/null 2>&1; then
                masque_service_action start || true
            fi
        fi
    fi
    case "$INIT" in
        systemd)
            info "systemd 自启状态: sing-box=$(systemctl is-enabled sing-box 2>/dev/null)"
            [ -f /etc/systemd/system/sbox-usque.service ] && \
                info "systemd 自启状态: sbox-usque=$(systemctl is-enabled sbox-usque.service 2>/dev/null)"
            [ -f /etc/systemd/system/sbox-usque-backup.service ] && \
                info "systemd 自启状态: sbox-usque-backup=$(systemctl is-enabled sbox-usque-backup.service 2>/dev/null)"
            [ -f /etc/systemd/system/sbox-usque-watchdog.service ] && \
                info "systemd 自启状态: sbox-usque-watchdog=$(systemctl is-enabled sbox-usque-watchdog.service 2>/dev/null)"
            ;;
        openrc)
            rc-update show default 2>/dev/null | grep -E 'sing-box|local|sbox-usque|crond'
            ;;
    esac
    restart_and_check
    if check_and_migrate_services; then
        printf '%s\n' "$SCRIPT_VERSION" > "${CONF_DIR}/.migrated_ver" 2>/dev/null || true
    fi
}

uninstall_all() {
    warn "⚠️ 即将卸载 sing-box：停止服务并删除核心、管理脚本、服务文件与 /etc/sing-box"
    warn "   配置会先备份到 /root/singbox-config-backup.json"
    confirm "确认卸载？" || return 1
    cp -f "$CONF_FILE" /root/singbox-config-backup.json 2>/dev/null || true
    svc stop >/dev/null 2>&1 || true
    command -v yt_guard_uninstall >/dev/null 2>&1 && yt_guard_uninstall
    warp_remove_managed_resources
    case "$INIT" in
        systemd)
            systemctl disable --now sbox-warp-keepalive.service >/dev/null 2>&1 || true
            systemctl disable --now sbox-usque.service sbox-usque-backup.service sbox-usque-watchdog.service >/dev/null 2>&1 || true
            rm -f /etc/systemd/system/sbox-warp-keepalive.service /etc/systemd/system/sbox-usque.service /etc/systemd/system/sbox-usque-backup.service /etc/systemd/system/sbox-usque-watchdog.service
            rm -f /etc/systemd/system/sing-box.service.d/10-sbox-warp.conf
            rmdir /etc/systemd/system/sing-box.service.d 2>/dev/null || true
            systemctl disable sing-box >/dev/null 2>&1 || true
            rm -f /etc/systemd/system/sing-box.service
            systemctl daemon-reload
            ;;
        openrc)
            rc-update del sing-box default >/dev/null 2>&1 || true
            rc-update del sbox-warp-keepalive default >/dev/null 2>&1 || true
            rc-update del sbox-usque default >/dev/null 2>&1 || true
            rc-update del sbox-usque-backup default >/dev/null 2>&1 || true
            rc-update del sbox-usque-watchdog default >/dev/null 2>&1 || true
            rm -f /etc/init.d/sing-box /etc/local.d/sing-box.start /etc/init.d/sbox-warp-keepalive /etc/init.d/sbox-usque /etc/init.d/sbox-usque-backup /etc/init.d/sbox-usque-watchdog /etc/periodic/hourly/sbox-logrotate
            ;;
        *)
            pkill -x sing-box 2>/dev/null || killall sing-box 2>/dev/null || true
            ;;
    esac
    rm -rf "$CONF_DIR"
    rm -f "$CORE_BIN" "$SLINK_BIN" "$LOG_FILE" "$MENU_BIN" /usr/local/bin/sbox-usque-watchdog
    info "✅ 已卸载完成（配置备份: /root/singbox-config-backup.json）"
    return 0
}

update_self() {
    _url="${GH_PROXY:-}https://raw.githubusercontent.com/wangxiangg1/sboxwarpinone/main/sbox.sh?t=$(date +%s)"
    _tmp="/tmp/sbox.sh.new.$$"
    info "⬇️  正在拉取最新管理脚本: $_url"
    if ! curl -fsSL --connect-timeout 10 --max-time 30 "$_url" -o "$_tmp"; then
        err "❌ 拉取最新脚本失败"
        rm -f "$_tmp"
        return 1
    fi
    if ! head -n1 "$_tmp" | grep -q '^#!/bin/sh' || ! grep -q 'SCRIPT_VERSION=' "$_tmp" || ! sh -n "$_tmp" >/dev/null 2>&1; then
        err "❌ 下载的脚本校验失败，已放弃覆盖"
        rm -f "$_tmp"
        return 1
    fi
    _new_ver=$(sed -n 's/^SCRIPT_VERSION="\([^"]*\)".*/\1/p' "$_tmp" | head -n1)
    cp -f "$_tmp" /root/sbox.sh && cp -f "$_tmp" /usr/local/bin/sbox && chmod +x /root/sbox.sh /usr/local/bin/sbox
    rm -f "$_tmp"
    info "✅ 管理脚本已更新至 v${_new_ver:-latest}，即将重新加载并检查服务模板..."
    exec /usr/local/bin/sbox __post_update
}

show_header() {
    [ -n "$JSON_ENGINE" ] || detect_json_tool >/dev/null 2>&1 || true
    load_strategy
    PID=$(core_pid || true)
    if [ -n "$PID" ]; then
        MEM=$(awk '/VmRSS/{printf "%.1f MB", $2/1024}' "/proc/$PID/status" 2>/dev/null)
        STATUS="${C_G}● 运行中${C_N} ${C_D}(PID: ${PID}, 内存: ${MEM})${C_N}"
    else
        STATUS="${C_R}○ 未运行${C_N}"
    fi
    menu_title "SBOX 管理中心 · v${SCRIPT_VERSION}"
    printf '  %b%s%b %b/%b %s %b/%b 核心 %b%s%b %b/%b JSON %s\n' \
        "$C_W" "$(uname -m)" "$C_N" "$C_D" "$C_N" "$OS_TYPE/$INIT" "$C_D" "$C_N" "$C_W" "$(core_version)" "$C_N" "$C_D" "$C_N" "${JSON_ENGINE:-none}"
    _sb_file=$(_svc_file_path "sing-box" 2>/dev/null || true)
    _sb_gomem=""
    [ -n "$_sb_file" ] && _sb_gomem=$(_svc_read_var "$_sb_file" "GOMEMLIMIT" 2>/dev/null || true)
    render_mem_bar "$_sb_gomem"
    _mux_badge="${C_D}无 VLESS${C_N}"
    if [ -f "$CONF_FILE" ] && json_exec list "$CONF_FILE" 2>/dev/null | grep -Fq '|vless|'; then
        if json_exec mux_pending "$CONF_FILE" >/dev/null 2>&1; then
            _mux_badge="${C_Y}○ 未全开${C_N}"
        else
            _mux_badge="${C_G}● 已开启${C_N}"
        fi
    fi
    printf '  %b服务%b %b\n' "$C_D" "$C_N" "$STATUS"
    printf '  %b策略%b %b%s%b  %b|%b  %bMUX%b %b\n' \
        "$C_D" "$C_N" "$C_W" "$(strategy_label "$STRATEGY")" "$C_N" "$C_L" "$C_N" "$C_D" "$C_N" "$_mux_badge"
    menu_section "主机公网出口"
    printf '  %bIPv4%b %b%s%b  %b|%b  %bIPv6%b %b%s%b\n' \
        "$C_D" "$C_N" "$C_W" "${IPV4:-无}" "$C_N" "$C_L" "$C_N" "$C_D" "$C_N" "$C_W" "${IPV6:-无}" "$C_N"
    menu_section "WARP 出口"
    warp_show_channel_summary
    command -v warp_show_yt_stack_summary >/dev/null 2>&1 && warp_show_yt_stack_summary
    command -v yt_guard_show_home_summary >/dev/null 2>&1 && yt_guard_show_home_summary
    menu_section "当前节点"
    list_nodes_brief || true
    line
}

menu_node_mgmt() {
    while true; do
        menu_title "节点与链接"
        menu_option 1 "导出全部节点链接"
        menu_option 2 "新增节点  ·  Hysteria2 / VLESS+WS / VLESS+Reality"
        menu_option 3 "修改节点参数"
        menu_option 4 "删除节点"
        menu_option 5 "配置 WS 的 Cloudflare Origin TLS"
        menu_option 0 "返回主菜单"
        ask_menu "请选择 [0-5]: "
        case "$REPLY" in
            1) show_links_menu; pause ;;
            2) menu_add_node ;;
            3) menu_modify_node ;;
            4) menu_delete_node ;;
            5) menu_tls_setup ;;
            0|q|Q) return 0 ;;
            *) warn "无效输入" ;;
        esac
    done
}

menu_service_net() {
    while true; do
        menu_title "服务与网络"
        menu_option 1 "启动 / 重启 sing-box"
        menu_option 2 "停止 sing-box"
        menu_option 3 "查看 sing-box 日志（末 50 行）"
        menu_option 4 "切换 DNS 解析策略"
        menu_option 5 "Cloudflare 测速"
        menu_option 6 "重新探测主机 IP（并刷新缓存）"
        menu_option 7 "清空日志文件（仅 OpenRC / 无 init）"
        menu_option 0 "返回主菜单"
        ask_menu "请选择 [0-7]: "
        case "$REPLY" in
            1) restart_and_check; pause ;;
            2) svc stop >/dev/null 2>&1; sleep 1; core_pid >/dev/null && err "❌ 停止失败" || info "✅ 已停止"; pause ;;
            3) show_log 50; pause ;;
            4) menu_strategy ;;
            5) cf_speedtest; pause ;;
            6) detect_ip force; warp_invalidate_exit_ip_cache; info "✅ 已刷新主机与 WARP 出口探测缓存"; pause ;;
            7) : > "$LOG_FILE" 2>/dev/null; info "✅ 已清空 $LOG_FILE"; pause ;;
            0|q|Q) return 0 ;;
            *) warn "无效输入" ;;
        esac
    done
}

menu_ui_theme() {
    while true; do
        menu_title "界面配色 · 当前: ${UI_COLOR_MODE:-auto}"
        menu_option 1 "自动检测" "按终端 TERM 自动选择 256/16 色（默认）"
        menu_option 2 "256 黑绿" "强制启用 256 色酸绿极客配色"
        menu_option 3 "16 标准色" "兼容老旧终端的标准 ANSI 高亮配色"
        menu_option 4 "无色模式" "关闭全部 ANSI 颜色"
        menu_option 0 "返回"
        ask_menu "请选择 [0-4]: "
        case "$REPLY" in
            1) UI_COLOR_MODE="auto" ;;
            2) UI_COLOR_MODE="256" ;;
            3) UI_COLOR_MODE="16" ;;
            4) UI_COLOR_MODE="off" ;;
            0|q|Q) return 0 ;;
            *) warn "无效输入"; continue ;;
        esac
        mkdir -p "$CONF_DIR" 2>/dev/null || true
        printf 'UI_COLOR_MODE="%s"\n' "$UI_COLOR_MODE" > "$UI_ENV_FILE"
        init_colors
        info "✅ 界面配色已切换为: ${UI_COLOR_MODE}"
        return 0
    done
}

menu_system_maint() {
    while true; do
        menu_title "更新与维护"
        menu_option 1 "更新 sbox 管理脚本" "拉取最新版并自动检查服务模板"
        menu_option 2 "更新 sing-box 核心" "检查并升级官方核心二进制"
        menu_option 3 "开机自启与模板体检" "修复服务模板与自启项"
        menu_option 4 "界面配色" "自动 / 256黑绿 / 16色 / 无色（当前: ${UI_COLOR_MODE:-auto}）"
        menu_option 5 "${C_R}卸载核心${C_N}" "停止并移除 sing-box 与管理脚本"
        menu_option 0 "返回主菜单"
        ask_menu "请选择 [0-5]: "
        case "$REPLY" in
            1) update_self; pause ;;
            2) update_core; pause ;;
            3) repair_autostart; pause ;;
            4) menu_ui_theme ;;
            5) uninstall_all && exit 0; pause ;;
            0|q|Q) return 0 ;;
            *) warn "无效输入" ;;
        esac
    done
}

_auto_migrate_on_upgrade() {
    [ -t 0 ] || return 0
    [ -f "$CONF_FILE" ] || return 0
    _mig_file="${CONF_DIR}/.migrated_ver"
    _mig_cur=""
    [ -f "$_mig_file" ] && _mig_cur=$(tr -d ' \t\r\n' < "$_mig_file" 2>/dev/null || true)
    if [ "$_mig_cur" != "$SCRIPT_VERSION" ]; then
        if check_and_migrate_services; then
            printf '%s\n' "$SCRIPT_VERSION" > "$_mig_file" 2>/dev/null || true
        fi
    fi
}

main_menu() {
    _auto_migrate_on_upgrade
    detect_ip
    while true; do
        show_header
        menu_title "主菜单"
        menu_option 1 "节点与链接" "导出链接 / 新增 / 修改 / 删除 / Origin TLS"
        menu_option 2 "WARP 出口" "换 IP / 切出口 / 详情 / 暂停 / YT 守护与 V4/V6"
        menu_option 3 "服务与网络" "启停日志 / DNS 策略 / 测速 / 重探 IP"
        menu_option 4 "更新与维护" "更新脚本 / 更新核心 / 体检 / 配色 / 卸载"
        menu_option 0 "退出"
        line
        ask_menu "请输入数字 [0-4]: "
        case "$REPLY" in
            1) menu_node_mgmt ;;
            2) run_warp_setup; warp_invalidate_exit_ip_cache ;;
            3) menu_service_net ;;
            4) menu_system_maint ;;
            0|q|Q) exit 0 ;;
            *) warn "无效输入" ;;
        esac
    done
}

do_install() {
    line
    echo "     sing-box 多入站轻量节点 —— 全新安装模式"
    line
    echo "=== [1/6] 识别系统环境并安装轻量依赖 ($OS_TYPE / $INIT) ==="
    install_sbox_deps || exit 1
    ensure_json_tool || exit 1

    echo "=== [2/6] 下载或复用官方 sing-box 核心 ==="
    download_core || exit 1

    echo "=== [3/6] 初始化配置文件 ==="
    detect_ip
    mkdir -p "$CONF_DIR" "$CERT_DIR"
    if [ -f "$CONF_FILE" ]; then
        warn "⚠️ 检测到系统已存在配置文件 $CONF_FILE，已自动完整保留！"
        load_strategy
    else
        STRATEGY="AsIs"
        case "$1" in
            hy2)     [ -n "${6:-}" ] && STRATEGY="$6" ;;
            ws)      [ -n "${4:-}" ] && STRATEGY="$4" ;;
            reality) [ -n "${4:-}" ] && STRATEGY="$4" ;;
        esac
        _eff_v6="${WARP_IPV6:-$IPV6}"
        if [ -t 0 ] && [ -z "$1" ] && [ -n "$_eff_v6" ]; then
            ask "检测到 IPv6 ($_eff_v6)，是否开启 IPv6 优先解析？[Y/n]: "
            case "$REPLY" in n|N) STRATEGY="AsIs" ;; *) STRATEGY="UseIPv6v4" ;; esac
        fi
        valid_strategy "$STRATEGY" || { err "❌ 解析策略不合法: $STRATEGY"; exit 1; }
        _base_tmp="$CONF_DIR/config.new.json"
        json_init_base_config "$STRATEGY" "$_base_tmp"
        "$CORE_BIN" check -c "$_base_tmp" >/dev/null 2>&1 || {
            err "❌ 基础配置校验失败"
            "$CORE_BIN" check -c "$_base_tmp" 2>&1 || true
            rm -f "$_base_tmp"
            exit 1
        }
        mv -f "$_base_tmp" "$CONF_FILE"

        echo "=== [4/6] 创建首个业务节点 ==="
        if [ "$1" = "hy2" ] && [ -n "$2" ]; then
            add_hy2_node_flow 0 "$2" "${3:-}" "${4:-deb.debian.org}" "${5:-}" || exit 1
        elif [ "$1" = "ws" ] && [ -n "$2" ]; then
            add_ws_node_flow 0 "$2" "${3:-/ws?ed=2048}" || exit 1
        elif [ "$1" = "reality" ] && [ -n "$2" ]; then
            add_reality_node_flow 0 "$2" "${3:-}" || exit 1
        elif [ -t 0 ]; then
            menu_title "选择首个入站节点"
            menu_option 1 "Hysteria2  ·  UDP 传输，自签证书"
            menu_option 2 "VLESS + WS  ·  可配 Cloudflare CDN / Origin TLS"
            menu_option 3 "VLESS + Reality  ·  TCP Vision"
            menu_option 4 "稍后再添加"
            ask "请选择首个节点类型 [1-4] (回车默认 1): "
            case "${REPLY:-1}" in
                1) add_hy2_node_flow 1 || exit 1 ;;
                2) add_ws_node_flow 1 || exit 1 ;;
                3) add_reality_node_flow 1 || exit 1 ;;
                *) info "ℹ️ 已跳过节点创建，稍后可在菜单 [1] 节点与链接 中新增节点。" ;;
            esac
        else
            add_hy2_node_flow 0 "443" "" "deb.debian.org" "" || exit 1
        fi
    fi

    echo "=== [5/6] 配置守护进程与开机自启 ($INIT) ==="
    write_service
    install_self
    printf '%s\n' "$SCRIPT_VERSION" > "${CONF_DIR}/.migrated_ver" 2>/dev/null || true
    restart_and_check

    echo "=== [6/6] sing-box 安装完成 ==="
    free -m 2>/dev/null || true
    if [ -t 0 ] && [ -z "$1" ]; then
        echo ""
        if confirm "是否现在配置三路内核态 WARP（并由 sing-box 自动容灾）？"; then
            run_warp_setup "auto" || true
        fi
    fi

    show_links_menu || true
    info "🎉 以后随时输入 sbox 打开多入站管理菜单，sbox link（或 slink）导出全部链接。"
}

ENTRY_DIR=$(dirname "$(readlink -f "$0" 2>/dev/null || echo "$0")" 2>/dev/null)
need_root
detect_os

if is_installed; then
    case "$1" in
        link)  show_links_menu; exit 0 ;;
        list)  list_nodes_brief; exit 0 ;;
        speed) shift; cf_speedtest "$@"; exit $? ;;
        warp)  shift; warp_command "$@"; exit $? ;;
        __post_update)
            if check_and_migrate_services; then
                printf '%s\n' "$SCRIPT_VERSION" > "${CONF_DIR}/.migrated_ver" 2>/dev/null || true
            fi
            pause
            main_menu
            ;;
        *)     main_menu ;;
    esac
else
    if [ "$SELF_NAME" = "sbox" ]; then
        err "❌ 尚未安装 sing-box，请先运行安装脚本: /root/sbox.sh"
        exit 1
    fi
    do_install "$@"
fi
