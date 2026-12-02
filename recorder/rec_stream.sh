#!/bin/bash
# =============================================================================
# rec_stream.sh — 通用多平台直播录制器 (YouTube 公开/会员、X/Twitter 等)
#
# 核心特性:
#   1. 录像与推流解耦: 只录像不推流，推流故障不影响录像。
#   2. 分片防覆盖: run_<时间戳>[_shadow]/s<段序>_<分片号>.ts，段序单调递增。
#   3. 字节看门狗: 每 5s 检测最新分片字节增长，STALL_SEC 不涨即递归清理整棵管道进程树并 2s 重连。
#   4. 真实缺口台账: gaps.jsonl 记录每段重连时刻与真实缺口秒数。
#   5. 优雅收尾: 收到 SIGTERM/SIGINT 或确认下播后自动 concat 合成 mp4。
#
# 用法:
#   URL=<直播链接> TITLE=<标题> bash rec_stream.sh
#   ROLE=shadow URL=<直播链接> TITLE=<标题> bash rec_stream.sh
# =============================================================================
set -uo pipefail
export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib_platform.sh
source "$SCRIPT_DIR/lib_platform.sh"

URL="${URL:-}"
TITLE="${TITLE:-}"
BASE="${BASE:-./recordings}"
ROLE="${ROLE:-primary}"
SEG_SECONDS="${SEG_SECONDS:-300}"
# 完整性优先：主录默认容忍 30s 抗主播端短卡，影子录默认 20s 错峰快速切线
DEFAULT_STALL=30
[ "$ROLE" = "shadow" ] && DEFAULT_STALL=20
STALL_SEC="${STALL_SEC:-$DEFAULT_STALL}"
ROTATE_SEC="${ROTATE_SEC:-0}"
FORMAT="${FORMAT:-best}"
LIVE_FROM_START="${LIVE_FROM_START:-0}"

if [ -z "$URL" ] || [ -z "$TITLE" ]; then
    echo "用法: URL=<直播链接> TITLE=<标题> bash rec_stream.sh" >&2
    exit 2
fi

PLATFORM="${PLATFORM:-$(detect_platform "$URL")}"
SUFFIX=""; [ "$ROLE" = "shadow" ] && SUFFIX="_shadow"
ROOT="$BASE/$TITLE"
RUN="$ROOT/run_$(date +%Y%m%d_%H%M%S)${SUFFIX}"
LOG="$ROOT/${ROLE}.log"
GAPS="$ROOT/gaps.jsonl"
PIDFILE="$ROOT/.${ROLE}.pid"
mkdir -p "$RUN" "$ROOT"
echo "$$" >"$PIDFILE"

log() { echo "$(date '+%F %T') [$ROLE][$PLATFORM] $*" >>"$LOG"; }
link_logs() { ln -sfn "$LOG" "$ROOT/${ROLE}_latest.log" 2>/dev/null || true; }

CHILD=""; SEQ=0; LAST_GROWTH=$(date +%s); FINALIZED=0

seg_latest_bytes() {
    ls -t "$RUN"/s*.ts 2>/dev/null | head -1 | xargs -I{} stat -f%z {} 2>/dev/null || echo 0
}

finalize() {
    [ "$FINALIZED" = "1" ] && return 0
    FINALIZED=1
    shopt -s nullglob
    local segs=("$RUN"/s*.ts)
    if [ ${#segs[@]} -eq 0 ]; then log "无分片, 不合成"; return 0; fi
    : >"$RUN/concat.txt"
    local f; for f in "${segs[@]}"; do printf "file '%s'\n" "$f" >>"$RUN/concat.txt"; done
    local out="$RUN/${TITLE}${SUFFIX}.mp4"
    log "收尾: 合并 ${#segs[@]} 个分片 → $out"
    ffmpeg -hide_banner -loglevel error -fflags +genpts -err_detect ignore_err \
        -f concat -safe 0 -i "$RUN/concat.txt" -c copy -movflags +faststart "$out" -y >>"$LOG" 2>&1
    local dur sz
    dur=$(ffprobe -v error -show_entries format=duration -of default=nw=1:nk=1 "$out" 2>/dev/null || echo 0)
    sz=$(stat -f%z "$out" 2>/dev/null || echo 0)
    log "✅ 完成 时长=${dur}s 大小=$((sz/1048576))MB 分片=${#segs[@]}"
    python3 - "$ROOT" "$TITLE" "$URL" "$PLATFORM" "$ROLE" "$RUN" "$dur" "$sz" "${#segs[@]}" <<'PY' >>"$LOG" 2>&1
import json, os, sys, datetime
root, title, url, platform, role, run, dur, sz, n = sys.argv[1:10]
rec = {
    "title": title, "url": url, "platform": platform, "role": role,
    "run": os.path.basename(run),
    "mp4": os.path.join(run, title + ("_shadow" if role == "shadow" else "") + ".mp4"),
    "duration_sec": float(dur or 0), "size_bytes": int(sz or 0), "segments": int(n),
    "finished_at": datetime.datetime.now().isoformat(timespec="seconds"),
}
with open(os.path.join(run, "session.json"), "w", encoding="utf-8") as f:
    json.dump(rec, f, ensure_ascii=False, indent=2)
with open(os.path.join(root, f"sessions_{role}.jsonl"), "a", encoding="utf-8") as f:
    f.write(json.dumps(rec, ensure_ascii=False) + "\n")
PY
}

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
    log "收到退出信号, 收尾中"
    [ -n "$CHILD" ] && kill_tree TERM "$CHILD"
    sleep 1
    [ -n "$CHILD" ] && kill_tree KILL "$CHILD"
    finalize
    log "===== 退出 ====="
    rm -f "$PIDFILE" 2>/dev/null
    exit 0
}
trap cleanup SIGTERM SIGINT

link_logs
log "===== 启动 | platform=$PLATFORM | role=$ROLE | seg=${SEG_SECONDS}s stall=${STALL_SEC}s ====="
log "目录 $RUN"

fails=0
ended_hits=0
while :; do
    SEQ=$((SEQ+1))
    segpre=$(printf '%03d' "$SEQ")
    build_ytdlp_args "$PLATFORM"
    if [ "$LIVE_FROM_START" = "1" ] && [ "$SEQ" -eq 1 ]; then
        YTDLP_ARGS+=(--live-from-start)
    fi
    log "▶ 第 $SEQ 段 开录"
    (
        "$YTDLP" "${YTDLP_ARGS[@]}" -f "$FORMAT" -o - \
            --retries infinite --fragment-retries infinite --retry-sleep 2 --socket-timeout 25 \
            "$URL" 2>>"$RUN/yt_${segpre}.log" | \
        ffmpeg -hide_banner -loglevel warning -nostdin \
            -fflags +genpts+igndts -err_detect ignore_err \
            -i pipe:0 -c copy \
            -f segment -segment_time "$SEG_SECONDS" -reset_timestamps 1 \
            -segment_format mpegts "$RUN/s${segpre}_%03d.ts" 2>>"$RUN/ff_${segpre}.log"
        :
    ) &
    CHILD=$!
    seg_start=$(date +%s)
    last=-1; silent=0
    while kill -0 "$CHILD" 2>/dev/null; do
        sleep 5
        cur=$(seg_latest_bytes)
        if [ "$cur" != "$last" ]; then
            last=$cur; silent=0; LAST_GROWTH=$(date +%s)
        else
            silent=$((silent+5))
        fi
        if [ "$silent" -ge "$STALL_SEC" ]; then
            log "🧊 静默 ${silent}s (最新分片 $((cur/1024))KB) → 杀管道重连"
            kill_tree KILL "$CHILD"
            break
        fi
        if [ "$ROTATE_SEC" -gt 0 ] && [ $(( $(date +%s) - seg_start )) -ge "$ROTATE_SEC" ]; then
            log "⏱ 到达轮换时长 ${ROTATE_SEC}s → 主动换新连接"
            kill_tree TERM "$CHILD"
            break
        fi
    done
    wait "$CHILD" 2>/dev/null
    CHILD=""
    now=$(date +%s)
    alive=$(( now - seg_start ))

    gapsec=$(( now - LAST_GROWTH ))
    printf '{"platform":"%s","role":"%s","run":"%s","seg":%s,"gap_sec":%s,"restart_at":"%s"}\n' \
        "$PLATFORM" "$ROLE" "$(basename "$RUN")" "$SEQ" "$gapsec" "$(date '+%F %T')" >>"$GAPS"
    log "■ 第 $SEQ 段结束 (存活 ${alive}s), 缺口 ${gapsec}s"

    if [ "$alive" -lt 15 ]; then fails=$((fails+1)); else fails=0; ended_hits=0; fi

    # 下播判定只认平台直播状态 (live_status)，绝不因流断线次数而擅自停录
    if [ "$fails" -ge 3 ]; then
        st=$(probe_live_status "$URL" "$PLATFORM")
        log "连续 ${fails} 次秒退 → 平台直播状态=$st"
        if [ "$st" = "ended" ]; then
            ended_hits=$((ended_hits+1))
            if [ "$ended_hits" -ge 2 ]; then
                log "📴 连续 ${ended_hits} 次确认平台状态为 ended，正式下播收尾"
                break
            fi
            log "⚠️ 首次探测到 ended，15s 后二次复核防误判"
            sleep 15
            continue
        fi
        ended_hits=0
        # 直播间仍在线 (live/upcoming) 或探测异常 (unknown)：不退出，退避等待主播恢复
        local_wait=15
        [ "$fails" -ge 6 ] && local_wait=30
        [ "$fails" -ge 12 ] && local_wait=60
        log "⏳ 直播间未下播 (status=$st)，${local_wait}s 后重试等待恢复"
        sleep "$local_wait"
        continue
    fi
    sleep 2
done

finalize
log "===== 退出 ====="
rm -f "$PIDFILE" 2>/dev/null
