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
