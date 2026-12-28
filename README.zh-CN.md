# FlClash iOS

[English](README.md) | [简体中文](README.zh-CN.md)

这是 [FlClash](https://github.com/concord-net/FlClash) 的实验性 iOS 移植版，使用 Flutter 界面、Rust 编写的 Concord 内核，并尝试通过 iOS NetworkExtension 接入 VPN。

> **实验性项目，尚未在 iOS 真机上完成测试。** 目前仓库可以构建出 IPA，但 App、VPN、DNS 和流量转发等完整流程尚未在真实设备上验证，可能无法按预期工作。请把它当作开发预览，而不是稳定版本。

## 署名

本项目是基于 [FlClash](https://github.com/concord-net/FlClash)（原作者 chen08209，现由 concord-net 维护）、[Concord](https://github.com/concord-net/concord) 和 [prism_ui](https://github.com/chen08209/prism_ui) 的 iOS 衍生移植版，整体遵循 **GPL-3.0-or-later**。完整的原作者署名、上游仓库和许可证说明见 [ATTRIBUTION.md](ATTRIBUTION.md)。

代码以上游 FlClash v0.9.6 为基础：

- `upstream/FlClash/` — Flutter 应用、Concord 内核、prism_ui 以及 iOS 移植改动
- `scripts/` — 构建和签名脚本
- `env.sh` — 本地工具链环境

## 已加入的移植内容

下面描述的是已经加入代码或脚本的 iOS 适配内容，不代表这些功能已经在真机上验证通过：

- **Flutter 界面**：沿用上游 FlClash 的界面和业务代码，并加入 iOS 平台适配。
- **Concord 内核**：为 iOS 编译 `libconcord_ios.a`，供 App 和 NetworkExtension 使用。
- **核心运行方式**：VPN 关闭时，内核在 App 进程内运行；VPN 开启后，设计上由 `PacketTunnel` 扩展中的内核处理流量，App 通过 JSON-RPC 与它通信。
- **Packet tunnel**：扩展中加入了 `packetFlow` 与内核用户态 TCP/IP 栈之间的 packet-channel 路径，但这条数据面还需要在真实设备上验证。
- **App Group 数据共享**：App 和扩展使用共享容器 `group.com.follow.clash.ios` 保存配置和相关缓存。
- **平台接入**：仓库包含配置、日志、隧道状态以及扩展桥接的 iOS 适配。系统代理、托盘、全局快捷键等桌面功能在 iOS 上不可用。
- **签名辅助脚本**：`scripts/adhoc-sign.sh` 可以导出带 ad-hoc 签名的 IPA，正式安装前仍需使用自己的 Apple ID 或描述文件重签。

## 已知限制

- **尚未完成真机验证**：能构建 IPA 不等于 App、NetworkExtension、流量转发、DNS、订阅等功能已经可以在 iPhone 上正常工作。
- **NetworkExtension 权限不保证可用**：免费 Apple 开发者账号可能不支持 Network Extensions 权限，可能需要付费账号或其他有效的签名配置。
- **扩展内存有限**：大型规则集或 MITM 等功能可能让扩展占用过多内存，从而被 iOS 终止。
- **模拟器不可用**：iOS 静态库面向设备架构构建，而且 NetworkExtension 本身不能在模拟器中使用。
- **功能覆盖不完整**：部分上游桌面功能没有对应的 iOS 实现，部分入口在 iOS 上会隐藏或不可用。
- **设备兼容性未知**：尚未完成真机测试，具体支持哪些机型和系统版本仍不确定。

## 构建

需要 macOS、Xcode，以及 `env.sh` 中配置的本机工具链。构建过程依赖 Flutter、Rust、Go 和 CMake 等工具。

```bash
git clone https://github.com/wuuwuu26/flclash-ios.git
cd flclash-ios

bash scripts/build-ios.sh
```

脚本会构建 iOS 静态库，执行 Flutter iOS release 构建，并导出 ad-hoc 签名的 IPA，输出路径为 `upstream/FlClash/build/FlClash-ios.ipa`。

如果本机工具链路径与 `env.sh` 中的路径不同，请修改该文件，或把所需工具加入 `PATH`。

## 安装

生成的 IPA 不能直接安装：

1. 使用 SideStore、AltStore、zsign 或 SideKite 等工具打开 IPA。
2. 使用自己的 Apple ID 或描述文件重新签名。
3. 安装到设备，并按需信任企业证书。
4. 打开 App，阅读并同意免责声明后，尝试导入配置或订阅。

如果 VPN 无法启动，即使 App 能打开并显示页面，隧道或流量转发也可能不可用。构建成功并不代表安装和运行已经验证。

## 目录说明

```text
upstream/FlClash/
  lib/core/ios/           iOS 核心适配与帧通道
  lib/plugins/service.dart
                          iOS 服务桥接
  ios/Runner/             App target 与 NetworkExtension 插件
  ios/PacketTunnel/       NetworkExtension target 与 PacketTunnelProvider
  ios/Concord/            libconcord_ios.a 构建产物
  concord/                Concord 内核与 iOS 移植改动
scripts/                  构建、工具链和签名脚本
env.sh                    本地工具链环境
```

## 许可证与致谢

本项目作为上游 GPL-3.0 项目的衍生作品，使用 **GPL-3.0-or-later** 许可证。完整说明见 [ATTRIBUTION.md](ATTRIBUTION.md)。使用或再分发时请保留原作者署名与许可证声明。

本项目不声称拥有 FlClash、Concord 或 prism_ui 的商标权或著作权。
