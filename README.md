# FlClash iOS

把 macOS 版 FlClash（Concord 内核 + Flutter UI）移植到 iOS，可在 iPhone 8 及更新机型上使用。

> **署名 / Attribution**：本项目是上游开源项目 [FlClash](https://github.com/concord-net/FlClash)（原作者 chen08209，现由 concord-net 维护）、[Concord](https://github.com/concord-net/concord) 与 [prism_ui](https://github.com/chen08209/prism_ui) 的 iOS 衍生移植版，整体遵循 GPL-3.0。完整的原作者署名、仓库与许可证说明见 **[ATTRIBUTION.md](ATTRIBUTION.md)**。感谢原作者与社区！

本仓库是从上游 `concord-net/FlClash` v0.9.6 的完整源码树构建的 iOS 移植版：

- `upstream/FlClash/` — 上游 Flutter 应用 + Concord 内核 + prism_ui（含 iOS 移植改动）
- `scripts/` — 构建 / 签名脚本
- `env.sh` — 本地工具链环境（Flutter 3.50.3 / Rust 1.100 / Go 1.27.3 / CMake）

## 已实现

- **完整 UI**：上游 FlClash 的全部 Dart 代码（仪表盘、代理、订阅、规则、连接、日志、设置、MITM 等），只做 iOS 平台适配。
- **双核心运行**：
  - VPN 未开启时，核心在 App 进程内运行（`libconcord_ios.a`），订阅解析、规则、测速等照常可用。
  - VPN 开启时，核心在 `PacketTunnel` NetworkExtension 进程内运行，App 通过 `sendProviderMessage` 走 JSON-RPC。
- **真实数据面**：NetworkExtension 用 packet-channel（`tun.start` 的 `channel` source）把 `packetFlow` 的 IP 包交给核心的 userspace TCP/IP 栈，核心写回的包再交给 `packetFlow`。
- **功能对应**：配置下发（profile + overlay + DNS/MITM/NTP/sniffer）、流量/连接/日志/DNS/代理/事件流、测速、外部控制器、按 Wi-Fi 直连、MITM CA 安装引导等。
- **数据目录**：使用 App Group 共享容器（`group.com.follow.clash.ios`），App 和扩展共享配置、GeoIP 与规则缓存。
- **签名**：`scripts/adhoc-sign.sh` 用 ad-hoc 签名并嵌入 `packet-tunnel-provider` 权限，便于用 SideStore / AltStore / 自签名工具重签安装。

## 构建

```bash
cd /Users/dwyane/Documents/FLClashIOS
bash scripts/build-ios.sh
```

产物：`./FlClash-ios.ipa`（已构建好的 67 MB IPA，同时保存在 `upstream/FlClash/build/`）。

构建脚本会依次：构建 Tailscale 静态库 → 构建 `libconcord_ios.a` → `flutter build ios` → ad-hoc 签名导出 IPA。

## 安装

未签名 IPA 需要重签才能装到 iPhone：

1. 用 **SideStore / AltStore / zsign / SideKite** 打开 `FlClash-ios.ipa`。
2. 用你自己的 Apple ID 签名（需要免费开发者账号；NetworkExtension 权限在部分免费账号上可能受限，报 `Personal development teams do not support the Network Extensions capability` 时改用付费账号或对应的企业签名）。
3. 安装后首次启动：设置 → 通用 → VPN 与设备管理 → 信任该企业证书（如果使用企业签名）。
4. 打开 App，同意免责声明，导入订阅，打开主开关即可。

### 真机可用性的已知边界

- **未做真机数据面验证**：本机构建通过并产出 IPA，但 packet-channel 能否在真实 `packetFlow` 上转发流量需要真机测试。
- **NetworkExtension 内存上限**：扩展进程内存有限（历史上约 15 MB），大规则集 / MITM 可能触发 Jetsam 被杀。
- **iOS 限制**：系统代理、TUN 路由、按应用分流、快捷键、托盘等桌面特性在 iOS 上不存在；代码里这些入口在 iOS 上不显示或不可用。
- **模拟器不可测**：`libconcord_ios.a` 是 device 架构，且 NetworkExtension 本身在模拟器上不可用。

## 目录说明

```
upstream/FlClash/
  lib/core/ios/           iOS Core 后端（帧通道 + 双核心生命周期）
  lib/plugins/service.dart iOS Service（NEVPNManager + 帧轮询）
  lib/common/system.dart  iOS 主版本号
  ios/Runner/             App target + ConcordTunnelPlugin（方法通道桥）
  ios/PacketTunnel/       NetworkExtension target + PacketTunnelProvider
  ios/Concord/            libconcord_ios.a（构建产物）
  concord/                内核（含 iOS 移植：bins/ios、packet channel、tsnet 静态链接、nix/rquickjs iOS 修复）
scripts/                  构建 / 签名 / 内核脚本
env.sh                    工具链环境
```
