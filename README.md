# FlClash iOS

[English](README.md) | [简体中文](README.zh-CN.md)

An experimental iOS port of [FlClash](https://github.com/concord-net/FlClash), combining the Flutter UI with the Rust-based Concord core and an iOS NetworkExtension integration.

> **Experimental — not tested on an iOS device yet.** The project builds an IPA, but the full on-device flow has not been verified. The iOS app, VPN tunnel, DNS, and traffic forwarding may not work as expected. Please treat this as a development preview, not a stable release.

## Attribution

This repository is a derivative work based on [FlClash](https://github.com/concord-net/FlClash) (originally by chen08209 and now maintained by concord-net), [Concord](https://github.com/concord-net/concord), and [prism_ui](https://github.com/chen08209/prism_ui). The project follows **GPL-3.0-or-later**. See [ATTRIBUTION.md](ATTRIBUTION.md) for the complete credits, upstream repositories, and license details.

The source is based on FlClash v0.9.6:

- `upstream/FlClash/` — Flutter app, Concord core, and prism_ui, with iOS port changes
- `scripts/` — build and signing scripts
- `env.sh` — local toolchain environment

## What the port includes

The iOS adaptation layer is in place, but the list below describes the intended integration rather than a verified feature set:

- **Flutter UI** — the upstream FlClash UI and application code, with iOS platform adapters for the parts that differ from desktop platforms.
- **Concord core** — an iOS static library (`libconcord_ios.a`) is built for the app and the NetworkExtension.
- **Two core locations** — while the VPN is off, the core runs inside the app process. When a tunnel is active, the core is intended to run in the `PacketTunnel` NetworkExtension, with the app communicating over JSON-RPC.
- **Packet tunnel** — the extension contains a packet-channel path between `packetFlow` and the core's userspace TCP/IP stack. This path still needs real-device validation.
- **App Group data sharing** — the app and extension use the App Group container `group.com.follow.clash.ios` for shared data, including configuration and caches.
- **Platform integration** — the repository includes iOS adaptations for configuration, logging, tunnel status, and the extension bridge. Desktop-only features such as system proxy settings, tray integration, and global shortcuts are not available on iOS.
- **Signing helper** — `scripts/adhoc-sign.sh` produces an ad-hoc signed IPA. It still needs to be re-signed with your own Apple ID or provisioning profile before installation.

## Known limitations

- **No on-device validation yet.** Building the IPA does not prove the app, NetworkExtension, packet forwarding, DNS, subscriptions, or other runtime features work on an iPhone.
- **NetworkExtension support is not guaranteed.** Free Apple developer accounts may reject the Network Extensions entitlement. A paid Apple Developer account or another valid provisioning setup may be required.
- **Memory limits apply.** The tunnel extension has a limited memory budget. Large rule sets or features such as MITM may cause the extension to be terminated by iOS.
- **Simulator limitations.** The iOS static library is built for the device architecture, and NetworkExtension is not available in the iOS Simulator.
- **Feature coverage is incomplete on iOS.** Some upstream desktop features do not have an iOS equivalent, and some UI entries are hidden or unavailable.
- **The exact device support and runtime matrix is unknown** until testing is completed.

## Build

Building requires macOS with Xcode and the toolchains configured in `env.sh`.

```bash
git clone https://github.com/wuuwuu26/flclash-ios.git
cd flclash-ios

bash scripts/build-ios.sh
```

The script builds the iOS static libraries, runs the Flutter iOS release build with code signing disabled, and exports an ad-hoc signed IPA at `upstream/FlClash/build/FlClash-ios.ipa`.

If your toolchains are installed somewhere other than the paths in `env.sh`, update that file or put the required tools on your `PATH`.

## Installation

The generated IPA is not ready to install as-is:

1. Open the IPA with a tool that can re-sign it, such as SideStore, AltStore, zsign, or SideKite.
2. Re-sign it with your own Apple ID or provisioning profile.
3. Install the re-signed app on a device and trust any enterprise certificate you use.
4. Open the app, review and accept the disclaimer, then try importing a profile or subscription.

If VPN startup fails, the app may open and show data, but the tunnel or traffic forwarding may not work. Build success is not evidence that installation or runtime behavior is verified.

## Repository layout

```text
upstream/FlClash/
  lib/core/ios/           iOS core adapter and frame channel
  lib/plugins/service.dart
                          iOS service bridge
  ios/Runner/             app target and NetworkExtension plugin
  ios/PacketTunnel/       NetworkExtension target and PacketTunnelProvider
  ios/Concord/            libconcord_ios.a build output
  concord/                Concord core and iOS port changes
scripts/                  build, toolchain, and signing scripts
env.sh                    local toolchain environment
```

## License and credits

The project is released under **GPL-3.0-or-later** as a derivative of its upstream projects. See [ATTRIBUTION.md](ATTRIBUTION.md) for the full attribution and license notes. Please keep the upstream credits and license notices when using or redistributing the code.

The repository does not claim ownership of FlClash, Concord, or prism_ui trademarks or copyrights.
