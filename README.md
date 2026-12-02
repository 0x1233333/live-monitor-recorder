# Live Monitor & Recorder（多平台直播监控、转播与双路录像）

支持 **X (Twitter) 直播**、**YouTube 公开直播**、**YouTube 会员直播**（以及所有 `yt-dlp` 兼容直播源）的高可靠双路录像、独立 OBS RTMP/HLS 转播与实时字节监控工具集。

## 核心设计

- **多平台统一抽象（`recorder/lib_platform.sh`）**：自动识别 `youtube` / `x` / `generic`，按平台组装拉流、cookies、代理、PO Token 与状态探测参数，后续接入更多平台只需扩展一个分支。
- **录像与推流彻底解耦**：主录、影子备份录、OBS RTMP 推流各自独立拉流，杜绝 `tee` 或单进程双输出导致的背压拖垮录制。
- **双路防断录（Primary + Shadow）**：两路独立拉流写入不同 `run_<时间戳>/` 目录，分片命名 `s<段序>_<片号>.ts` 单调递增，物理上防止覆盖旧分片。
- **弱网与卡顿差异化策略（核心）**：
  - **转播链路（`obs_push.sh`，低延迟优先）**：禁用重连前强制探测、`-fflags nobuffer+discardcorrupt -flags low_delay -rw_timeout 15000000`、`--fragment-retries 3`；通过 `ffmpeg -progress` 看门狗（默认 `OBS_STALL_SEC=15s`）一旦卡顿立即杀管道 1s 快重连，**宁可闪断也不攒延迟/冻屏**。
  - **录像链路（`rec_stream.sh`，完整性优先）**：`--retries infinite --fragment-retries infinite` + `-fflags +genpts+igndts -err_detect ignore_err` 抗编码抖动与花屏包；采用**错峰看门狗**（主录默认 `30s` 抗主播端短卡不误断，影子录默认 `20s` 遇本地假死更早切线），两路互补最大化视频完整性；支持 `LIVE_FROM_START=1`（YouTube DVR 补录开播前段）。
- **Preflight 闸门**：开录前先用 `yt-dlp -F` 验证可拿到真实视频流（过滤 YouTube storyboard-only 假成功），避免开播后 0 字节空录。
- **实时字节监控面板**：`monitor/rec_monitor.py`（`http://127.0.0.1:8787`）每 2 秒刷新主录/影子录总量、写入速率、PID 存活、缺口统计与 OBS 推流状态。

## 目录结构

```text
.
├── recorder/
│   ├── lib_platform.sh    # 多平台抽象层 (YouTube 公开/会员、X/Twitter、通用源)
│   ├── start_all.sh       # 一键启动：Preflight + 主录 + 影子录 + OBS 推流 + 监控
│   ├── rec_stream.sh      # 通用双路录制器（字节看门狗 + 进程树清理 + 自动收尾合成）
│   ├── obs_push.sh        # 独立 OBS RTMP 推流器
│   └── README.md          # 架构设计依据与事后核对命令
├── monitor/
│   ├── rec_monitor.py     # 本地 Web 监控服务 (127.0.0.1:8787)
│   └── widget.html        # 单文件独立监控小部件
└── tests/
    └── test_suite.sh      # 自动化回归测试
```

## 快速开始

### 1. 依赖准备
- `ffmpeg` / `ffprobe`
- `yt-dlp`（建议独立 venv 安装最新版）
- **YouTube 会员/PO Token 支持**：在 `yt-dlp` 所在 Python 环境中安装 `bgutil-ytdlp-pot-provider`，配合 `deno`（script 模式，零常驻进程）与 `--remote-components ejs:github`
- 可选：`mediamtx`（本地 RTMP `1935` / HLS `8888` 中转给 OBS）

### 2. 三种常见直播场景用法

#### A. YouTube 公开直播
```bash
cd recorder
URL="https://www.youtube.com/watch?v=<VIDEO_ID>" \
TITLE="yt_public_stream" \
PROXY="http://127.0.0.1:7890" \
bash start_all.sh
```

#### B. YouTube 会员限定直播
```bash
cd recorder
URL="https://www.youtube.com/watch?v=<VIDEO_ID>" \
TITLE="yt_member_stream" \
CK="$HOME/.secrets/yt_cookies.txt" \
PROXY="http://127.0.0.1:7890" \
bash start_all.sh
```

#### C. X (Twitter) 直播 / Broadcast
```bash
cd recorder
URL="https://x.com/i/broadcasts/<BROADCAST_ID>" \
TITLE="x_live_stream" \
PROXY="http://127.0.0.1:7890" \
bash start_all.sh
# 若为需登录态的受限直播，可附加: X_CK="$HOME/.secrets/x_cookies.txt"
```

启动后输出：
- 监控面板：`http://127.0.0.1:8787`
- OBS 主推流：`rtmp://127.0.0.1:1935/live/<STREAM_KEY>`（默认 `live`）
- OBS 备用 HLS：`http://127.0.0.1:8888/live/<STREAM_KEY>/index.m3u8`

## 运行测试

```bash
bash tests/test_suite.sh
```
