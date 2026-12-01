# 直播录制与转播固定流程 (v3)

## 一句话用法

```bash
cd recorder
URL="<直播链接>" TITLE="<场次标题>" bash start_all.sh
```

## 产物目录结构

```text
<BASE>/<TITLE>/
  primary.log                          主录日志
  shadow.log                           影子录日志
  .primary.pid .shadow.pid .obs.pid    进程锁（防重复启动）
  gaps.jsonl                           缺口台账（每条含平台、段序、缺口秒数、重连时刻）
  run_<时间戳>/                         主录分片 s001_000.ts … + session.json + <TITLE>.mp4
  run_<时间戳>_shadow/                  影子录分片 + session.json + <TITLE>_shadow.mp4
  sessions_primary.jsonl / sessions_shadow.jsonl
```

## 组件职责（一个进程只干一件事）

| 脚本 | 职责 | 故障隔离 |
|---|---|---|
| `lib_platform.sh` | 平台识别、参数组装、状态探测、Preflight 闸门 | 集中维护多平台差异 |
| `rec_stream.sh` | **只录像**：`yt-dlp → ffmpeg -f segment`，5s 字节看门狗 | 自己递归清进程树并 2s 重连 |
| `ROLE=shadow rec_stream.sh` | 影子备份录，独立拉流、独立目录 | 与主录互不影响 |
| `obs_push.sh` | **只推流**：`yt-dlp → ffmpeg -f flv → mediamtx` | 挂了只影响 OBS，**录像不受影响** |
| `monitor/rec_monitor.py` | 监控页（只读文件系统与 PID，2s 刷新） | 不影响录制 |
| `start_all.sh` | Preflight 闸门 + 按 pidfile 拉起全套 | 已在跑自动跳过 |

## 事后核对命令

```bash
# 查看缺口总账
python3 -c "import json,sys;rows=[json.loads(l) for l in open(sys.argv[1])];print('缺口合计',sum(r['gap_sec'] for r in rows),'秒');[print(r['restart_at'],r['gap_sec'],'s') for r in rows]" "./recordings/<TITLE>/gaps.jsonl"

# 核对成片时长
ffprobe -v error -show_entries format=duration -of default=nw=1:nk=1 "./recordings/<TITLE>/run_*/<TITLE>.mp4"
```
