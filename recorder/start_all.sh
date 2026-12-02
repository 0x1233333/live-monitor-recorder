#!/bin/bash
# =============================================================================
# start_all.sh — 一键启动全套 (主录 + 影子备份录 + OBS 推流 + 监控)
#
# 用法:
#   URL=<直播链接> TITLE=<场次标题> bash start_all.sh
#
# 支持平台:
#   - YouTube 公开直播: URL="https://www.youtube.com/watch?v=<ID>"
#   - YouTube 会员直播: CK=~/.secrets/yt_cookies.txt URL="https://www.youtube.com/watch?v=<ID>"
#   - X/Twitter 直播:   URL="https://x.com/i/broadcasts/<ID>" (可选 X_CK=~/.secrets/x_cookies.txt)
# =============================================================================
set -uo pipefail
export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"

DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib_platform.sh
source "$DIR/lib_platform.sh"

URL="${URL:?用法: URL=<直播链接> TITLE=<场次标题> bash start_all.sh}"
TITLE="${TITLE:?用法: URL=<直播链接> TITLE=<场次标题> bash start_all.sh}"
BASE="${BASE:-./recordings}"
STREAM_KEY="${STREAM_KEY:-live}"
RTMP="${RTMP:-rtmp://127.0.0.1:1935/live/$STREAM_KEY}"
HLS_URL="${HLS_URL:-http://127.0.0.1:8888/live/$STREAM_KEY/index.m3u8}"
SKIP_PREFLIGHT="${SKIP_PREFLIGHT:-0}"

PLATFORM="${PLATFORM:-$(detect_platform "$URL")}"
ROOT="$BASE/$TITLE"
mkdir -p "$ROOT"

export URL TITLE BASE PLATFORM STREAM_KEY RTMP HLS_URL
export PROXY CK X_CK YTDLP YT_EXTRA
export SEG_SECONDS="${SEG_SECONDS:-300}"
export PRIMARY_STALL_SEC="${PRIMARY_STALL_SEC:-30}"
export SHADOW_STALL_SEC="${SHADOW_STALL_SEC:-20}"
export OBS_STALL_SEC="${OBS_STALL_SEC:-15}"

# Preflight 闸门: 开录前验证是否能拿到真实视频流
if [ "$SKIP_PREFLIGHT" != "1" ]; then
    echo "[preflight] 检测 $PLATFORM 流可用性..."
    if ! preflight_check "$URL" "$PLATFORM"; then
        echo "[ERROR] Preflight 失败：未检测到有效视频流（YouTube 会员/公开流请检查 PO Token/cookies/代理；X 直播请检查链接或 X_CK）" >&2
        exit 6
    fi
    echo "[preflight] OK"
fi

alive() {
    [ -f "$1" ] || return 1
    local p; p=$(cat "$1" 2>/dev/null)
    [ -n "$p" ] && kill -0 "$p" 2>/dev/null
}

start() {
    local name="$1" pf="$2"; shift 2
    if alive "$pf"; then echo "[skip] $name 已在跑 (pid=$(cat "$pf"))"; return; fi
    nohup "$@" </dev/null >>"$ROOT/start_all.log" 2>&1 &
    disown
    echo "[ok] $name PID=$!"
}

STALL_SEC="$PRIMARY_STALL_SEC" start "主录"    "$ROOT/.primary.pid"  bash "$DIR/rec_stream.sh"
sleep 2
ROLE=shadow STALL_SEC="$SHADOW_STALL_SEC" start "影子录" "$ROOT/.shadow.pid" bash "$DIR/rec_stream.sh"
PIDFILE="$ROOT/.obs.pid" start "OBS推流" "$ROOT/.obs.pid" bash "$DIR/obs_push.sh"

if pgrep -f "rec_monitor.py" >/dev/null 2>&1; then
    echo "[skip] 监控 已在跑 (如需切换到当前目录 $ROOT，请先停掉旧 rec_monitor.py)"
else
    REC_DIR="$ROOT" REC_TITLE="$TITLE" HLS_URL="$HLS_URL" \
        nohup python3 "$DIR/../monitor/rec_monitor.py" </dev/null >>"$ROOT/start_all.log" 2>&1 &
    disown
    echo "[ok] 监控 PID=$! (REC_DIR=$ROOT)"
fi

echo
echo "平台   : $PLATFORM"
echo "监控   : http://127.0.0.1:8787"
echo "OBS    : $RTMP"
echo "备用HLS: $HLS_URL"
echo "产物目录: $ROOT"
echo "缺口台账: $ROOT/gaps.jsonl"
