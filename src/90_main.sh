# ------------------------------------------------------------------------------
# sing-box 服务控制、更新/自启/卸载、主菜单与入口路由
# ------------------------------------------------------------------------------
menu_service() {
    menu_title "sing-box 服务"
    menu_option 1 "重启服务"
    menu_option 2 "停止服务"
    menu_option 3 "启动服务"
    menu_option 4 "查看最近 50 行日志"
    menu_option 5 "清空日志文件（仅 OpenRC / 无 init）"
    menu_option 0 "返回"
    ask "请选择 [0-5]: "
    case "$REPLY" in
        1) restart_and_check ;;
        2) svc stop >/dev/null 2>&1; sleep 1; core_pid >/dev/null && err "❌ 停止失败" || info "✅ 已停止" ;;
        3) restart_and_check ;;
        4) show_log 50 ;;
        5) : > "$LOG_FILE" 2>/dev/null; info "✅ 已清空 $LOG_FILE" ;;
        *) return 0 ;;
    esac
    pause
}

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
    command -v yt_guard_show_home_summary >/dev/null 2>&1 && yt_guard_show_home_summary
    menu_section "当前节点"
    list_nodes_brief || true
    line
}

menu_node_mgmt() {
    while true; do
        menu_title "节点管理"
        menu_option 1 "新增节点  ·  Hysteria2 / VLESS+WS / VLESS+Reality"
        menu_option 2 "修改节点参数"
        menu_option 3 "删除节点"
        menu_option 4 "配置 WS 的 Cloudflare Origin TLS"
        menu_option 0 "返回主菜单"
        ask "请选择 [0-4]: "
        case "$(printf '%s' "$REPLY" | tr -d ' \t\r')" in
            1) menu_add_node; return 0 ;;
            2) menu_modify_node; return 0 ;;
            3) menu_delete_node; return 0 ;;
            4) menu_tls_setup; return 0 ;;
            0|q|Q) return 0 ;;
            *) warn "无效输入" ;;
        esac
    done
}

menu_service_core() {
    while true; do
        menu_title "服务与核心"
        menu_option 1 "sing-box 服务控制与日志"
        menu_option 2 "切换 DNS 解析策略"
        menu_option 3 "更新 sing-box 核心"
        menu_option 4 "检查与修复开机自启及模板体检"
        menu_option 0 "返回主菜单"
        ask "请选择 [0-4]: "
        case "$(printf '%s' "$REPLY" | tr -d ' \t\r')" in
            1) menu_service; return 0 ;;
            2) menu_strategy; return 0 ;;
            3) update_core; pause; return 0 ;;
            4) repair_autostart; pause; return 0 ;;
            0|q|Q) return 0 ;;
            *) warn "无效输入" ;;
        esac
    done
}

menu_network_tools() {
    while true; do
        menu_title "网络工具"
        menu_option 1 "Cloudflare 测速"
        menu_option 2 "重新探测主机 IP"
        menu_option 0 "返回主菜单"
        ask "请选择 [0-2]: "
        case "$(printf '%s' "$REPLY" | tr -d ' \t\r')" in
            1) cf_speedtest; pause; return 0 ;;
            2) detect_ip force; warp_invalidate_exit_ip_cache; return 0 ;;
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
        ask "请选择 [0-4]: "
        case "$(printf '%s' "$REPLY" | tr -d ' \t\r')" in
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
        menu_title "系统维护"
        menu_option 1 "更新脚本" "拉取最新版 sbox 管理脚本"
        menu_option 2 "界面配色" "切换自动 / 256黑绿 / 16色（当前: ${UI_COLOR_MODE:-auto}）"
        menu_option 3 "${C_R}卸载核心${C_N}" "停止并移除 sing-box 与管理脚本"
        menu_option 0 "返回主菜单"
        ask "请选择 [0-3]: "
        case "$(printf '%s' "$REPLY" | tr -d ' \t\r')" in
            1) update_self; pause; return 0 ;;
            2) menu_ui_theme; return 0 ;;
            3) uninstall_all && exit 0; pause; return 0 ;;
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
        menu_option 1 "导出链接" "查看与导出全部节点链接"
        menu_option 2 "节点管理" "新增 / 修改 / 删除 / Origin TLS"
        menu_option 3 "WARP出口" "WireGuard / MASQUE 双模管理"
        menu_option 4 "服务核心" "启停日志 / DNS / 更新 / 自启"
        menu_option 5 "网络工具" "Cloudflare 测速 / 重探主机 IP"
        menu_option 6 "系统维护" "更新 sbox 脚本 / 卸载 sing-box"
        menu_option 0 "退出"
        line
        ask "请输入数字 [0-6]: "
        case "$REPLY" in
            1) show_links_menu; pause ;;
            2) menu_node_mgmt ;;
            3) run_warp_setup; warp_invalidate_exit_ip_cache ;;
            4) menu_service_core ;;
            5) menu_network_tools ;;
            6) menu_system_maint ;;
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
                *) info "ℹ️ 已跳过节点创建，稍后可在菜单 [2] 节点管理 中新增节点。" ;;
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
