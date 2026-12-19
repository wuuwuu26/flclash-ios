# 署名与致谢 / Attribution & Acknowledgments

本项目是一个 **iOS 移植版**，其绝大部分代码来自上游开源项目。在此向原作者与社区致以诚挚感谢。

本项目本身是基于这些项目所做的 **衍生作品（derivative work）**，严格遵循各自的开源许可证（GPL-3.0）。

## 上游项目

### 1. FlClash（应用主体 / Flutter UI）
- **原作者/组织**：chen08209，现由 **concord-net** 组织维护
- **仓库**：https://github.com/concord-net/FlClash （原 https://github.com/chen08209/FlClash）
- **许可证**：GPL-3.0-or-later
- **用途**：本项目的 Flutter UI、应用逻辑、数据层、页面与全部业务代码均来自该项目的 v0.9.6 版本。iOS 移植仅新增平台适配层，未改动其核心 UI/逻辑。
- **许可文件**：`upstream/FlClash/LICENSE`

### 2. Concord（代理内核）
- **原作者/组织**：chen08209，现由 **concord-net** 组织维护
- **仓库**：https://github.com/concord-net/concord （原 https://github.com/chen08209/concord）
- **许可证**：GPL-3.0-or-later
- **用途**：本项目的 Rust 代理内核。iOS 移植新增了 `bins/ios` 静态库、packet-channel 数据面，以及针对 iOS 的 nix / rquickjs / tsnet 编译适配，核心路由、协议与规则能力均来自该项目。
- **许可文件**：`upstream/FlClash/concord/LICENSE`

### 3. prism_ui（UI 组件库）
- **原作者**：chen08209
- **仓库**：https://github.com/chen08209/prism_ui
- **许可证**：GPL-3.0（见 `upstream/FlClash/plugins/prism_ui/LICENSE`）
- **用途**：FlClash 使用的自绘 UI 组件库，作为上游依赖一并包含。

## iOS 移植部分

以下为本项目新增的 iOS 平台适配代码（在原上游项目中不存在）：

- `upstream/FlClash/lib/core/ios/` — iOS Core 后端与帧通道
- `upstream/FlClash/lib/plugins/service.dart` — iOS 方法通道桥（基于 Android 版改造）
- `upstream/FlClash/ios/Runner/` — App target 的 NetworkExtension 插件
- `upstream/FlClash/ios/PacketTunnel/` — NetworkExtension packet tunnel provider
- `upstream/FlClash/concord/bins/ios/` — Concord 的 iOS 静态库入口
- `upstream/FlClash/concord/crates/tun/src/device/channel.rs` 等 — iOS packet-channel 数据面
- `scripts/` — 构建与签名脚本

## 参考与致谢

iOS 移植的架构设计（尤其是 packet-channel 数据面、App Group 共享、JSON-RPC 双核心路由）参考了社区已有的 iOS 探索项目，包括：
- https://github.com/Sunny-qwe/FlClash-iOS
- https://github.com/carrolltony930/FlClash-iOS （及其镜像）

感谢这些先行者在 iOS NetworkExtension 接入方向的探索。

## 许可证声明

本项目作为上述 GPL-3.0 项目的衍生作品，整体以 **GPL-3.0-or-later** 许可证发布。你可以自由使用、修改和分发，但必须：
- 保留原作者署名与本声明；
- 在分发衍生作品时保持相同的开源许可证；
- 附带完整的许可证文本（见各上游项目的 `LICENSE` 文件）。

**本项目不声称拥有 FlClash、Concord、prism_ui 或其作者的任何商标或著作权。所有权利归各自原作者所有。**
