#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"

echo "=== 1. Syntax checks ==="
bash -n "$ROOT/recorder/lib_platform.sh"
bash -n "$ROOT/recorder/rec_stream.sh"
bash -n "$ROOT/recorder/obs_push.sh"
bash -n "$ROOT/recorder/start_all.sh"
python3 -m py_compile "$ROOT/monitor/rec_monitor.py"
echo "PASS: syntax"

echo "=== 2. Platform detection & arg building ==="
# shellcheck source=../recorder/lib_platform.sh
source "$ROOT/recorder/lib_platform.sh"
[ "$(detect_platform "https://www.youtube.com/watch?v=abc123")" = "youtube" ]
[ "$(detect_platform "https://youtu.be/abc123")" = "youtube" ]
[ "$(detect_platform "https://x.com/i/broadcasts/123456")" = "x" ]
[ "$(detect_platform "https://twitter.com/user/status/999")" = "x" ]
[ "$(detect_platform "https://example.com/live.m3u8")" = "generic" ]

PROXY="http://127.0.0.1:7890"
build_ytdlp_args "youtube"
echo "${YTDLP_ARGS[*]}" | grep -q -- "--remote-components ejs:github"
echo "${YTDLP_ARGS[*]}" | grep -q -- "--proxy http://127.0.0.1:7890"

build_ytdlp_args "x"
! echo "${YTDLP_ARGS[*]}" | grep -q -- "ejs:github"
echo "${YTDLP_ARGS[*]}" | grep -q -- "--proxy http://127.0.0.1:7890"
echo "PASS: platform abstraction"

echo "=== 3. Required URL guard ==="
if URL="" bash "$ROOT/recorder/obs_push.sh" 2>/dev/null; then
    echo "FAIL: obs_push allowed empty URL"; exit 1
fi
if URL="" TITLE="" bash "$ROOT/recorder/rec_stream.sh" 2>/dev/null; then
    echo "FAIL: rec_stream allowed empty URL"; exit 1
fi
echo "PASS: guards"

echo "=== 4. Monitor v3 status check ==="
python3 - "$ROOT/monitor/rec_monitor.py" <<'PY'
import importlib.util, json, os, sys, tempfile
with tempfile.TemporaryDirectory() as tmp:
    os.makedirs(os.path.join(tmp, "run_20261201_190000"))
    os.makedirs(os.path.join(tmp, "run_20261201_190000_shadow"))
    with open(os.path.join(tmp, "run_20261201_190000", "s001_000.ts"), "wb") as f:
        f.write(b"0" * (2 * 1024 * 1024))
    with open(os.path.join(tmp, "run_20261201_190000_shadow", "s001_000.ts"), "wb") as f:
        f.write(b"0" * (1 * 1024 * 1024))
    with open(os.path.join(tmp, "gaps.jsonl"), "w") as f:
        f.write(json.dumps({"gap_sec": 4}) + "\n")
    with open(os.path.join(tmp, ".primary.pid"), "w") as f:
        f.write(str(os.getpid()))
    os.environ["REC_DIR"] = tmp
    os.environ["REC_TITLE"] = "test_stream"
    spec = importlib.util.spec_from_file_location("rec_monitor", sys.argv[1])
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    st = mod.status()
    assert st["run_dir"] == "run_20261201_190000"
    assert st["total_mb"] == 2.0
    assert st["shadow_mb"] == 1.0
    assert st["gaps_total_sec"] == 4
    assert st["primary_pid"] == os.getpid()
print("PASS: monitor")
PY

echo "=== 5. Zero host/streamer leak check ==="
if grep -rnE --exclude-dir=__pycache__ "guanyuhan|gy426|pc426|426转播|wjjzzd|kjsqrFKeKHI|7M_3_AtgBPE" "$ROOT/README.md" "$ROOT/recorder" "$ROOT/monitor"; then
    echo "FAIL: found leftover streamer/host info!"; exit 1
fi
echo "PASS: clean repo (zero streamer/host info)"
