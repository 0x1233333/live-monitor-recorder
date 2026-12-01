#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
通用直播录像实时监控 (v3, 单进程, 127.0.0.1:8787)
  /              → 仪表盘 (每 2s 自动刷新)
  /api/status    → JSON 状态
判据全部来自文件系统实测: 分片字节数、增长速率、ffprobe 时长、PID 存活、缺口台账、磁盘余量。
不探测上游平台 (避免和取流抢配额)。
"""
import json
import os
import re
import shutil
import subprocess
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlparse

DIR = os.environ.get("REC_DIR", "./recordings/sample")
PORT = int(os.environ.get("REC_PORT", "8787"))
TITLE = os.environ.get("REC_TITLE", os.path.basename(DIR.rstrip("/")) or "Live Stream")
HLS_URL = os.environ.get("HLS_URL", "http://127.0.0.1:8888/live/live/index.m3u8")

_hist = []          # [(ts, total_bytes)]
_lock = threading.Lock()
_dur_cache = {"ts": 0.0, "val": None, "file": ""}

SEG_RE = re.compile(r"^(s\d+_\d+\.ts|seg_\d+\.ts)$")


def latest_run_dir(base_dir, shadow=False):
    """查找最新的 v3 run_* 目录；若不存在则回退到 base_dir 本身（兼容 v1/v2）。"""
    try:
        entries = []
        for name in os.listdir(base_dir):
            if not name.startswith("run_"):
                continue
            is_shadow = name.endswith("_shadow")
            if is_shadow != shadow:
                continue
            full = os.path.join(base_dir, name)
            if os.path.isdir(full):
                entries.append(full)
        if entries:
            return sorted(entries)[-1]
    except OSError:
        pass
    return None if shadow else base_dir


def segments_in(target_dir):
    out = []
    if not target_dir:
        return out
    try:
        for name in sorted(os.listdir(target_dir)):
            if not SEG_RE.fullmatch(name):
                continue
            p = os.path.join(target_dir, name)
            try:
                st = os.stat(p)
            except OSError:
                continue
            out.append({"name": name, "path": p, "bytes": st.st_size, "mtime": st.st_mtime})
    except OSError:
        pass
    return out


def pid_alive(pidfile):
    try:
        with open(pidfile, "r", encoding="utf-8") as f:
            pid = int(f.read().strip())
        os.kill(pid, 0)
        return pid
    except Exception:
        return None


def read_gaps(path):
    count = 0
    total_sec = 0
    recent = []
    try:
        with open(path, "r", encoding="utf-8") as f:
            for line in f:
                line = line.strip()
                if not line:
                    continue
                try:
                    row = json.loads(line)
                    g = int(row.get("gap_sec", 0))
                    count += 1
                    total_sec += g
                    recent.append(row)
                except Exception:
                    continue
    except OSError:
        pass
    return count, total_sec, recent[-5:]


def media_duration(path):
    now = time.time()
    if _dur_cache["file"] == path and now - _dur_cache["ts"] < 20:
        return _dur_cache["val"]
    val = None
    try:
        env = os.environ.copy()
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:" + env.get("PATH", "")
        r = subprocess.run(
            ["ffprobe", "-v", "error", "-show_entries", "format=duration",
             "-of", "default=nw=1:nk=1", path],
            capture_output=True, text=True, timeout=25, env=env)
        if r.returncode == 0:
            val = float(r.stdout.strip() or 0)
    except Exception:
        val = None
    _dur_cache.update({"ts": now, "val": val, "file": path})
    return val


def pgrep(pat):
    try:
        r = subprocess.run(["pgrep", "-f", pat], capture_output=True, text=True, timeout=10)
        return [int(x) for x in r.stdout.split() if x.strip().isdigit()]
    except Exception:
        return []


def tail(path, n=5):
    try:
        with open(path, "rb") as f:
            f.seek(0, 2)
            size = f.tell()
            f.seek(max(0, size - 8192))
            lines = f.read().decode("utf-8", "replace").strip().splitlines()
        return [re.sub(r"\x1b\[[0-9;]*m", "", l)[:300] for l in lines[-n:]]
    except Exception:
        return []


def status():
    run_dir = latest_run_dir(DIR, shadow=False)
    shadow_dir = latest_run_dir(DIR, shadow=True)

    segs = segments_in(run_dir)
    shadow_segs = segments_in(shadow_dir)
    total = sum(s["bytes"] for s in segs)
    shadow_total = sum(s["bytes"] for s in shadow_segs)
    now = time.time()

    with _lock:
        _hist.append((now, total))
        while _hist and now - _hist[0][0] > 120:
            _hist.pop(0)
        rate = 0.0
        if len(_hist) >= 2:
            t0, b0 = _hist[0]
            if now - t0 >= 5:
                rate = max(0.0, (total - b0) / (now - t0))

    primary_pid = pid_alive(os.path.join(DIR, ".primary.pid"))
    shadow_pid = pid_alive(os.path.join(DIR, ".shadow.pid"))
    obs_pid = pid_alive(os.path.join(DIR, ".obs.pid"))

    # 兼容旧字段名
    keeper_pids = [p for p in (primary_pid, shadow_pid) if p is not None]
    live_pids = pgrep(r"ffmpeg.*-f segment")
    ytdlp_pids = pgrep("yt-dlp --no-warnings --cookies")

    last = segs[-1] if segs else None
    idle = (now - last["mtime"]) if last else None
    dur = media_duration(last["path"]) if last else None

    obs = False
    try:
        r = subprocess.run(["lsof", "-nP", "-iTCP:1935"], capture_output=True, text=True, timeout=10)
        obs = "ESTABLISHED" in r.stdout
    except Exception:
        pass

    hls_ok = False
    try:
        r = subprocess.run(["curl", "-sSL", "--max-time", "5", "-o", "/dev/null",
                            "-w", "%{http_code}", HLS_URL],
                           capture_output=True, text=True, timeout=12)
        hls_ok = r.stdout.strip() == "200"
    except Exception:
        pass

    try:
        du = shutil.disk_usage(DIR)
        free_gb = round(du.free / 1024**3, 1)
    except Exception:
        free_gb = None

    gaps_count, gaps_total_sec, _ = read_gaps(os.path.join(DIR, "gaps.jsonl"))

    primary_log = tail(os.path.join(DIR, "primary.log"), 6)
    if not primary_log:
        primary_log = tail(os.path.join(DIR, "keeper.log"), 6)

    state = "no-data"
    if last is None:
        state = "waiting"
    elif rate > 20000:
        state = "recording"
    elif idle is not None and idle < 45:
        state = "slow"
    else:
        state = "stalled"

    return {
        "ts": now,
        "title": TITLE,
        "dir": DIR,
        "run_dir": os.path.basename(run_dir) if run_dir and run_dir != DIR else ".",
        "state": state,
        "total_mb": round(total / 1048576, 1),
        "shadow_mb": round(shadow_total / 1048576, 1),
        "shadow_segments": len(shadow_segs),
        "rate_kbps": round(rate / 1024, 1),
        "rate_mbps": round(rate * 8 / 1e6, 2),
        "segments": len(segs),
        "last_seg": last["name"] if last else None,
        "last_seg_mb": round(last["bytes"] / 1048576, 1) if last else None,
        "idle_sec": round(idle, 1) if idle is not None else None,
        "media_duration_sec": round(dur, 1) if dur else None,
        "primary_pid": primary_pid,
        "shadow_pid": shadow_pid,
        "obs_pid": obs_pid,
        "pipeline_pids": live_pids,
        "keeper_pids": keeper_pids,
        "ytdlp_pids": ytdlp_pids,
        "gaps_count": gaps_count,
        "gaps_total_sec": gaps_total_sec,
        "free_gb": free_gb,
        "obs_publishing": obs,
        "obs_hls_ok": hls_ok,
        "primary_log": primary_log,
        "keeper_log": primary_log,
    }


PAGE = """<!doctype html><html lang="zh"><head><meta charset="utf-8">
<title>Live Stream Monitor (v3)</title>
<meta name="viewport" content="width=device-width,initial-scale=1">
<style>
:root{--bg:#0d1117;--fg:#e6edf3;--dim:#8b949e;--ok:#3fb950;--warn:#d29922;--bad:#f85149;--card:#161b22;--bd:#30363d}
*{box-sizing:border-box}body{margin:0;background:var(--bg);color:var(--fg);
font:14px/1.5 -apple-system,"PingFang SC",Helvetica,Arial,sans-serif;padding:18px}
h1{font-size:17px;margin:0 0 4px}p.sub{margin:0 0 16px;color:var(--dim);font-size:12px}
.grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(150px,1fr));gap:10px}
.card{background:var(--card);border:1px solid var(--bd);border-radius:10px;padding:12px}
.k{color:var(--dim);font-size:11px;letter-spacing:.04em;text-transform:uppercase}
.v{font-size:22px;font-weight:600;margin-top:6px;font-variant-numeric:tabular-nums}
.v.sm{font-size:14px;font-weight:500;word-break:break-all}
.badge{display:inline-block;padding:3px 10px;border-radius:99px;font-size:12px;font-weight:600}
.rec{background:rgba(63,185,80,.15);color:var(--ok);border:1px solid rgba(63,185,80,.4)}
.warn{background:rgba(210,153,34,.15);color:var(--warn);border:1px solid rgba(210,153,34,.4)}
.bad{background:rgba(248,81,73,.15);color:var(--bad);border:1px solid rgba(248,81,73,.4)}
.spark{display:flex;align-items:flex-end;gap:2px;height:46px;margin-top:8px}
.spark i{flex:1;background:var(--ok);opacity:.55;border-radius:1px 1px 0 0;min-height:2px}
pre{background:#0b0f14;border:1px solid var(--bd);border-radius:8px;padding:10px;overflow:auto;
font:11px/1.45 SFMono-Regular,Menlo,monospace;color:var(--dim);margin:6px 0 0;max-height:150px}
footer{margin-top:16px;color:var(--dim);font-size:11px}
</style></head><body>
<h1>直播录像实时监控 · <span id="title"></span></h1>
<p class="sub" id="dir"></p>
<div class="grid">
  <div class="card"><div class="k">状态</div><div class="v"><span id="st" class="badge">…</span></div></div>
  <div class="card"><div class="k">主录总量</div><div class="v"><span id="total">…</span> MB</div><div class="k" style="margin-top:6px" id="shadow"></div></div>
  <div class="card"><div class="k">写入速率</div><div class="v"><span id="rate">…</span> KB/s</div></div>
  <div class="card"><div class="k">当前分片</div><div class="v sm" id="seg">…</div><div class="k" style="margin-top:6px" id="segmb"></div></div>
  <div class="card"><div class="k">本片时长</div><div class="v" id="dur">…</div></div>
  <div class="card"><div class="k">分片数 / 缺口</div><div class="v" id="nseg">…</div><div class="k" style="margin-top:6px" id="gaps"></div></div>
  <div class="card"><div class="k">写入静默</div><div class="v" id="idle">…</div></div>
  <div class="card"><div class="k">磁盘剩余</div><div class="v" id="free">…</div></div>
  <div class="card"><div class="k">主录 / 影子 / OBS</div><div class="v sm" id="procs">…</div></div>
  <div class="card"><div class="k">OBS 推流</div><div class="v"><span id="obs" class="badge">…</span></div><div class="k" style="margin-top:6px" id="hls"></div></div>
</div>
<div class="card" style="margin-top:10px"><div class="k">近 2 分钟写入曲线</div><div class="spark" id="spark"></div></div>
<div class="card" style="margin-top:10px"><div class="k">primary.log</div><pre id="klog"></pre></div>
<footer>每 2 秒轮询 /api/status · v3 字节实测 · <span id="ts"></span></footer>
<script>
const fmt=(n,d=1)=>n==null?'—':Number(n).toFixed(d);
const pidSpan=(label,pid)=>label+' '+(pid?'<span style="color:var(--ok)">'+pid+'</span>':'<span style="color:var(--bad)">无</span>');
async function tick(){
  try{
    const r=await fetch('/api/status',{cache:'no-store'}); const s=await r.json();
    document.getElementById('title').textContent=s.title;
    document.getElementById('dir').textContent=s.dir+' ('+s.run_dir+')';
    const st=document.getElementById('st');
    const map={recording:['录像中','rec'],slow:['偏慢','warn'],stalled:['已停滞','bad'],
               waiting:['等待开始','warn'],'no-data':['无数据','bad']};
    const [txt,cls]=map[s.state]||[s.state,'warn'];
    st.textContent=txt; st.className='badge '+cls;
    document.getElementById('total').textContent=fmt(s.total_mb);
    document.getElementById('shadow').textContent='影子 '+fmt(s.shadow_mb)+' MB ('+s.shadow_segments+'片)';
    document.getElementById('rate').textContent=fmt(s.rate_kbps);
    document.getElementById('seg').textContent=s.last_seg||'—';
    document.getElementById('segmb').textContent=s.last_seg_mb?('本片 '+fmt(s.last_seg_mb)+' MB'):'';
    document.getElementById('dur').textContent=s.media_duration_sec?
      (Math.floor(s.media_duration_sec/60)+'m '+Math.round(s.media_duration_sec%60)+'s'):'—';
    document.getElementById('nseg').textContent=s.segments;
    document.getElementById('gaps').textContent='缺口 '+s.gaps_count+' 次 / '+s.gaps_total_sec+'s';
    document.getElementById('idle').textContent=s.idle_sec==null?'—':fmt(s.idle_sec,0)+'s';
    document.getElementById('free').textContent=s.free_gb==null?'—':s.free_gb+' GB';
    document.getElementById('procs').innerHTML=
      pidSpan('主',s.primary_pid)+' · '+pidSpan('影',s.shadow_pid)+' · '+pidSpan('推',s.obs_pid);
    const ob=document.getElementById('obs');
    ob.textContent=s.obs_publishing?'已发布':'未发布';
    ob.className='badge '+(s.obs_publishing?'rec':'bad');
    document.getElementById('hls').textContent='HLS '+(s.obs_hls_ok?'可播':'不可用');
    document.getElementById('klog').textContent=(s.primary_log||[]).join('\\n')||'(空)';
    document.getElementById('ts').textContent=new Date(s.ts*1000).toLocaleTimeString();
    document.getElementById('spark').innerHTML=
      (s.spark||[]).map(v=>'<i style="height:'+Math.max(2,Math.round(v*100))+'%"></i>').join('');
  }catch(e){
    document.getElementById('st').textContent='监控服务断开';
    document.getElementById('st').className='badge bad';
  }
}
setInterval(tick,2000); tick();
</script></body></html>"""


class H(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def do_GET(self):
        path = urlparse(self.path).path
        if path == "/api/status":
            s = status()
            with _lock:
                if len(_hist) >= 2:
                    vals = [b for _, b in _hist]
                    mx = max(vals) - min(vals) or 1
                    s["spark"] = [round((b - min(vals)) / mx, 2) for b in vals[-40:]]
                else:
                    s["spark"] = []
            body = json.dumps(s, ensure_ascii=False).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Cache-Control", "no-store")
            self.send_header("Access-Control-Allow-Origin", "*")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
        elif path in ("/", "/index.html"):
            body = PAGE.encode()
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
        else:
            self.send_error(404)


if __name__ == "__main__":
    print(f"monitor on http://127.0.0.1:{PORT}  dir={DIR}", flush=True)
    ThreadingHTTPServer(("127.0.0.1", PORT), H).serve_forever()
