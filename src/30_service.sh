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
