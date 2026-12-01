#!/bin/bash
# =============================================================================
# obs_push.sh — 独立多平台 OBS RTMP 推流器 (与录像进程完全解耦)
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
LOG="$DIR/obs_push.log"
mkdir -p "$DIR"

log() { echo "$(date '+%F %T') [obs][$PLATFORM] $*" >>"$LOG"; }

if [ -n "$PIDFILE" ]; then
    mkdir -p "$(dirname "$PIDFILE")"
    echo "$$" >"$PIDFILE"
fi

cleanup() {
    log "收到退出信号, 停止推流"
    [ -n "$PIDFILE" ] && rm -f "$PIDFILE" 2>/dev/null
    pkill -TERM -P "$$" 2>/dev/null || true
    exit 0
}
trap cleanup SIGTERM SIGINT

log "===== 启动 | platform=$PLATFORM | rtmp=$RTMP ====="
while true; do
    st=$(probe_live_status "$URL" "$PLATFORM")
    if [ "$st" != "live" ]; then
        log "未在播 (status=$st), 20s 后再看"
        sleep 20
        continue
    fi
    build_ytdlp_args "$PLATFORM"
    log "▶ 推流"
    "$YTDLP" "${YTDLP_ARGS[@]}" -f "$FORMAT" -o - \
        --retries infinite --fragment-retries infinite --retry-sleep 2 --socket-timeout 20 \
        "$URL" 2>>"$DIR/obs_yt.log" | \
    ffmpeg -hide_banner -loglevel warning -nostdin -i pipe:0 -c copy \
        -f flv -flvflags no_duration_filesize "$RTMP" 2>>"$DIR/obs_ff.log"
    log "■ 推流结束 rc=$? — 3s 后重连"
    sleep 3
done
