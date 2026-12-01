#!/bin/bash
# =============================================================================
# lib_platform.sh — 多平台直播源抽象层 (YouTube 公开/会员、X/Twitter、通用源)
# =============================================================================

export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"

YTDLP="${YTDLP:-$HOME/ytdlp-venv/bin/yt-dlp}"
if [ ! -x "$YTDLP" ]; then
    YTDLP="$(command -v yt-dlp || echo yt-dlp)"
fi

PROXY="${PROXY:-}"
CK="${CK:-}"
X_CK="${X_CK:-}"
YT_EXTRA="${YT_EXTRA:---remote-components ejs:github}"

# 根据 URL 自动识别平台: youtube | x | generic
detect_platform() {
    local url="$1"
    case "$url" in
        *youtube.com/*|*youtu.be/*) echo "youtube" ;;
        *x.com/*|*twitter.com/*|*pscp.tv/*|*periscope.tv/*) echo "x" ;;
        *) echo "generic" ;;
    esac
}

# 将通用 yt-dlp 参数填充到全局数组 YTDLP_ARGS
build_ytdlp_args() {
    local platform="$1"
    YTDLP_ARGS=(--no-warnings)

    if [ -n "$PROXY" ]; then
        YTDLP_ARGS+=(--proxy "$PROXY")
    fi

    case "$platform" in
        youtube)
            if [ -n "$CK" ] && [ -r "$CK" ]; then
                YTDLP_ARGS+=(--cookies "$CK")
            fi
            if [ -n "$YT_EXTRA" ]; then
                local _tok
                for _tok in $(printf '%s' "$YT_EXTRA"); do
                    YTDLP_ARGS+=("$_tok")
                done
            fi
            ;;
        x)
            local xck="${X_CK:-$CK}"
            if [ -n "$xck" ] && [ -r "$xck" ]; then
                YTDLP_ARGS+=(--cookies "$xck")
            fi
            ;;
        *)
            if [ -n "$CK" ] && [ -r "$CK" ]; then
                YTDLP_ARGS+=(--cookies "$CK")
            fi
            ;;
    esac
}

# 统一探测直播状态: live | upcoming | ended | unknown
probe_live_status() {
    local url="$1"
    local platform="$2"
    build_ytdlp_args "$platform"

    local out
    out=$(timeout 45 "$YTDLP" "${YTDLP_ARGS[@]}" --print live_status "$url" 2>&1 || true)
    case "$out" in
        *is_live*)
            echo "live" ;;
        *is_upcoming*)
            echo "upcoming" ;;
        *"not currently live"*|*was_live*|*"Video unavailable"*|*"This live event"*|*"not live"*|*"Broadcast has ended"*)
            echo "ended" ;;
        *)
            # X/Twitter 部分直播 live_status 可能返回 NA，但 -F 有真实流
            if [ "$platform" = "x" ] && echo "$out" | grep -qE "^NA$"; then
                echo "live"
            else
                echo "unknown"
            fi
            ;;
    esac
}

# 开录前闸门: 验证是否能拿到真实视频流（过滤 YouTube storyboard-only 假成功）
preflight_check() {
    local url="$1"
    local platform="$2"
    build_ytdlp_args "$platform"

    local out
    out=$(timeout 45 "$YTDLP" "${YTDLP_ARGS[@]}" -F "$url" 2>&1 || true)
    # 至少存在一条包含分辨率 (如 1920x1080 / 1280x720) 或 mp4/hls/m3u8 且非 storyboard 的格式
    if echo "$out" | grep -v "storyboard" | grep -qE "[0-9]{3,4}x[0-9]{3,4}|mp4|hls|m3u8|webm"; then
        return 0
    fi
    echo "$out" | tail -n 15 >&2
    return 1
}
