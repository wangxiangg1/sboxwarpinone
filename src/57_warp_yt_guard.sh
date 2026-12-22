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
