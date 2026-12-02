#!/bin/bash
# =============================================================================
# obs_push.sh — 独立多平台 OBS RTMP 推流器 (低延迟优先、追最新进度)
#
# 设计原则 (与录像相反):
#   - 转播必须跟上最新进度，宁可闪断 2s 重追边缘，绝不攒延迟或冻屏。
#   - 监控 ffmpeg -progress 实时输出字节/时间，超过 OBS_STALL_SEC(默认 15s) 无进展即
#     递归杀整棵管道进程树并 1s 快重连。
#   - 重连不先探测，只有连续 3 次秒退才调 probe_live_status 判是否下播。
#
# 用法:
#   URL=<直播链接> STREAM_KEY=live bash obs_push.sh
# OBS 接入:
#   Media Source → rtmp://127.0.0.1:1935/live/<STREAM_KEY>
# =============================================================================
set -uo pipefail
export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib_platform.sh
source "$SCRIPT_DIR/lib_platform.sh"

URL="${URL:?用法: URL=<直播链接> bash obs_push.sh}"
PLATFORM="${PLATFORM:-$(detect_platform "$URL")}"
STREAM_KEY="${STREAM_KEY:-live}"
RTMP="${RTMP:-rtmp://127.0.0.1:1935/live/$STREAM_KEY}"
DIR="${DIR:-./relay}"
PIDFILE="${PIDFILE:-}"
FORMAT="${FORMAT:-best}"
OBS_STALL_SEC="${OBS_STALL_SEC:-15}"
OBS_BOOT_SEC="${OBS_BOOT_SEC:-35}"
LOG="$DIR/obs_push.log"
PROG="$DIR/obs_progress_${STREAM_KEY}.txt"
mkdir -p "$DIR"

log() { echo "$(date '+%F %T') [obs][$PLATFORM] $*" >>"$LOG"; }

if [ -n "$PIDFILE" ]; then
    mkdir -p "$(dirname "$PIDFILE")"
    echo "$$" >"$PIDFILE"
fi

CHILD=""

kill_tree() {
    local sig="$1" pid="$2"
    [ -z "$pid" ] && return 0
    local children
    children=$(pgrep -P "$pid" 2>/dev/null || true)
    if [ -n "$children" ]; then
        local c
        for c in $children; do
            kill_tree "$sig" "$c"
        done
    fi
    kill "-$sig" "$pid" 2>/dev/null || true
}

cleanup() {
    log "收到退出信号, 停止推流"
    [ -n "$CHILD" ] && kill_tree TERM "$CHILD"
    sleep 1
    [ -n "$CHILD" ] && kill_tree KILL "$CHILD"
    rm -f "$PROG" 2>/dev/null
    [ -n "$PIDFILE" ] && rm -f "$PIDFILE" 2>/dev/null
    exit 0
}
trap cleanup SIGTERM SIGINT

progress_marker() {
    # 取 ffmpeg -progress 最新一行 out_time_us 或 total_size 作为进展判据
    grep -E '^(out_time_us|total_size)=' "$PROG" 2>/dev/null | tail -n 2 | tr '\n' '|' || true
}

log "===== 启动 (低延迟模式) | platform=$PLATFORM | rtmp=$RTMP | stall=${OBS_STALL_SEC}s ====="
fails=0
while true; do
    build_ytdlp_args "$PLATFORM"
    : >"$PROG"
    log "▶ 推流 (追最新边缘)"
    (
        "$YTDLP" "${YTDLP_ARGS[@]}" -f "$FORMAT" -o - \
            --retries 3 --fragment-retries 3 --retry-sleep 1 --socket-timeout 10 \
            "$URL" 2>>"$DIR/obs_yt.log" | \
        ffmpeg -hide_banner -loglevel warning -nostdin \
            -fflags nobuffer+discardcorrupt -flags low_delay -max_delay 500000 \
            -rw_timeout 15000000 \
            -i pipe:0 -c copy \
            -f flv -flvflags no_duration_filesize \
            -progress "$PROG" "$RTMP" 2>>"$DIR/obs_ff.log"
        :
    ) &
    CHILD=$!
    seg_start=$(date +%s)
    last_m=""; silent=0; started=0
    while kill -0 "$CHILD" 2>/dev/null; do
        sleep 5
        cur_m=$(progress_marker)
        if [ -n "$cur_m" ] && [ "$cur_m" != "$last_m" ]; then
            last_m="$cur_m"; silent=0; started=1
        else
            silent=$((silent+5))
        fi
        limit="$OBS_STALL_SEC"
        [ "$started" -eq 0 ] && limit="$OBS_BOOT_SEC"
        if [ "$silent" -ge "$limit" ]; then
            log "⚡ 推流卡顿 ${silent}s (started=$started) → 立即断开重追最新进度"
            kill_tree KILL "$CHILD"
            break
        fi
    done
    wait "$CHILD" 2>/dev/null
    CHILD=""
    alive=$(( $(date +%s) - seg_start ))
    log "■ 推流中断 (存活 ${alive}s)"

    if [ "$alive" -lt 12 ]; then fails=$((fails+1)); else fails=0; fi
    if [ "$fails" -ge 3 ]; then
        st=$(probe_live_status "$URL" "$PLATFORM")
        log "连续 ${fails} 次秒退 → 探测=$st"
        if [ "$st" != "live" ]; then
            log "未在播 ($st), 20s 后再看"
            fails=0
            sleep 20
            continue
        fi
        sleep 5
    else
        sleep 1
    fi
done
