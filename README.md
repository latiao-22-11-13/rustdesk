# RustDesk 高刷极速直连定制版（2K / High-Refresh / Mac-Style UI）

> 基于开源项目 [rustdesk/rustdesk](https://github.com/rustdesk/rustdesk)（AGPL-3.0）深度定制，面向自建 `hbbs`/`hbbr` 服务器的 Windows 高分辨率高刷新率远程桌面场景。  
> **核心理念**：不折腾“办公/游戏”手动双模式，不引入外部串流 Sidecar，用单一自适应 Rust 内核 + Mac 风格原生桌面客户端，把 **IPv4 UDP 直连** 与 **2K 高刷流畅度** 压榨到极致。

---

## 下载与安装（Releases 直接下载）
- 前往 [Releases 最新版本](https://github.com/latiao-22-11-13/rustdesk/releases/latest) 下载 **`rustdesk-windows-x64-perf-v10.zip`**，解压后运行 **`RustDeskPerf.exe`** 即可使用。
- 采用独立便携配置身份（`RustDeskPerf`），**不覆盖、不干扰**系统已安装的生产版 RustDesk。

---

## 核心优化特性（`perf-v10`）

### 1. 极速高命中 IPv4 UDP WebRTC 直连与 4 MiB 全链路传输
- **WebRTC Offer 零空等快发（`src/client.rs`）**：携带 WebRTC SDP Offer 的建连轮次不再因国内低 RTT `hbbs` 被强制等待 400 ms 旧 UDP NAT 保护窗，上限收敛至 50 ms，出图建连再快 ~350 ms。
- **SDP Answer 后独立宽限计时（`src/client.rs`）**：早到的 TCP 中继不再提前消耗直连等待窗口；在 SDP Answer 真正落地后给予完整 4 秒直连宽限期，若确认无直连能力则立即放行中继不空等，并输出 `[direct_race]` 决策日志。
- **双向 120 次 ICE 打洞预算 + 对称 NAT 防误选（`libs/hbb_common/src/webrtc.rs`）**：修补上游 Offerer 默认仅 7 次绑定重试导致打洞提前取消的短板；主被控统一启用 50 ms ICE 探测间隔与 `host 0ms / srflx 120ms / prflx 260ms / relay 2000ms` 提名策略，避免办公网对称 NAT 并发多端口时误锁单向端口，跨网 IPv4 UDP 打洞压至 **~200–350 ms**。
- **国内网络环境定向优化**：Windows 直连锁定 `UDP4`，屏蔽 `169.254.0.0/16` APIPA 无效地址与 IPv6 STUN 噪声，替换超时的海外默认 STUN 为国内低延迟 STUN（保留 `ice-servers` 自定义覆盖），Trickle ICE 桥接轮询由 100 ms 降至 10 ms。
- **4 MiB 真实 WebRTC UDP + SCTP 全链路窗口（`webrtc-util` + `webrtc-sctp` + `libs/hbb_common/src/udp.rs`）**：将 Windows 上 WebRTC 底层 UDP `SO_RCVBUF`/`SO_SNDBUF` 由 64 KiB 提至 **4 MiB**，同步将 SCTP 接收与在途窗口由 1 MiB 提至 **4 MiB / 4096 chunks**，消除 2K 高码率关键帧突发丢包与阻塞。

### 2. 125 Hz 光标、1000 Hz 鼠标合并、双端高优调度与 2K 锐度
- **远端光标 125 Hz + 形状/焦点 60 Hz + 陈旧光标合并（`src/server/input_service.rs`, `src/server/connection.rs`）**：打破上游写死的 30 Hz 光标轮询，并在发送端零分配合并陈旧 `CursorPosition`，音频过期丢弃阈值收紧至 `250 ms`。
- **高回报率鼠标移动无损合并（`src/client/io_loop.rs`）**：在主控端事件循环中对连续同态绝对鼠标移动进行零分配合并，严格保留点击、拖拽、滚轮、相对位移与修饰键顺序，消除高回报率鼠标拖尾堆积。
- **双端实时线程优先级 + 双端 1 ms 定时器（`src/client.rs`, `src/server/video_service.rs`）**：被控采集编码线程与主控解码渲染线程统一启用 Windows `THREAD_PRIORITY_HIGHEST` 与 `timeBeginPeriod(1)`，降低后台负载下的 P99 抖动。
- **2K 文字锐度上限提升 + 40 ms 静止瞬锐（`libs/scrap/src/common/hwcodec.rs`, `src/server/video_service/static_refresh.rs`）**：提升 2K 高分辨 H.264/HEVC 码率衰减下限并将静止画面首帧锐化等待由 100 ms 压至 40 ms（最高 60 FPS）。
- **DXGI `ACCESS_LOST` 原地无感恢复（`libs/scrap/src/dxgi/mod.rs`）**：仅重建 `IDXGIOutputDuplication` 而不销毁 `VRamEncoder`，彻底消除周期性百毫秒级画面冻结。
- **AMD AMF / VRAM 零拷贝深度调优**：引入 FFmpeg 7.1.1 非阻塞轮询补丁 [0016-amf-async-poll-pending.patch](res/vcpkg/ffmpeg/patch/0016-amf-async-poll-pending.patch)，启用 `ultralowlatency`、`speed`、`vbr_latency`、`me_quarter_pel=0`、`me_half_pel=0`、`CONSTRAINED_BASELINE` / `CAVLC` 与单槽 DXGI 预采集重叠，同时开启 Windows `timeBeginPeriod(1)` 1 ms 定时器精度。
- **实测对比（2560×1440，RX 580 被控 ↔ RTX 3070 Ti 主控，公网直连）**：
  - WebRTC 直连建连：`1,177 ms` → **`209 ms`**（提速 5.6×）
  - 开屏第 1 秒帧率 / 码率：`10 FPS / 400 KB/s` → **`49 FPS / 36.2 Mbps`**
  - 2K 实时帧率与长尾：`~34 FPS`（每 5 秒卡 170 ms）→ **`57.7 FPS`**（PresentMon `P50=18.0 ms`, `P99=30.1 ms`, `Max=35.6 ms`, `>50ms = 0`）

### 3. 全自动双端刷新率交集 & 直连 QoS 快启动
- **双端刷新率自动取交集（`src/platform/windows.rs`, `src/client.rs`, `src/server/video_qos.rs`）**：通过 Win32 `EnumDisplaySettingsW` 自动读取主控端与被控端显示器实时刷新率，自动按 `min(Hz_host, Hz_viewer)` 设定帧率上限（最高支持 **240 Hz**），无需任何手动配置。
- **直连首秒高帧起步 + 码率快恢复**：已验证的 IPv4 WebRTC 直连会话首秒直接以最高 60 FPS 起步（不再按默认 15 FPS 慢爬 5 秒）；短暂网络抖动恢复干净后快速爬回先前稳定码率。

### 4. Mac 风格原生桌面客户端 UI
- 基于 Flutter 桌面端重写主界面（[flutter/lib/desktop/pages/mac_home_shell.dart](flutter/lib/desktop/pages/mac_home_shell.dart)），采用简洁侧边栏 + 设备大卡片 + 一键进入桌面 / 文件传输 / 原生观看模式 / 终端 / 端口映射 + 持久化快捷启动 + 明暗双色主题与悬浮工具栏。

---

## 目录与分支说明
- **当前默认分支（`ci/1440p-windows-package`）**：包含全部性能优化、极速直连、自动刷新率与 Mac 风格 UI 改动。
- **`master` 分支**：保留上游原版基线快照，便于对照与回溯。
- **Windows 构建工作流**：[.github/workflows/windows-x64-perf-package.yml](.github/workflows/windows-x64-perf-package.yml)（支持独立身份隔离编译与自动校验，不干扰已安装的生产版 RustDesk）。

## 构建说明（Windows x64）
- **云端 CI**：在 GitHub Actions 中运行 `Windows x64 isolated 1440p test package`（支持 `push` 与手动 `workflow_dispatch`）。
- **本地增量构建**：配置 MSVC Build Tools、Rust `1.75`、LLVM `15.0.6`、Flutter `3.24.5` 与固定版本 `vcpkg`（`x64-windows-static`）后执行：
  ```powershell
  python .\build.py --portable --flutter --skip-portable-pack --hwcodec --vram
  ```

## 开源协议与致谢
本项目基于 [rustdesk/rustdesk](https://github.com/rustdesk/rustdesk) 开发，沿用原项目 [AGPL-3.0](LICENCE) 开源协议。中文原版文档仍保留于 [README-ZH.md](README-ZH.md)。
