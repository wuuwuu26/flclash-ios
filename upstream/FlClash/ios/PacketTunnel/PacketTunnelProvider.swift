import Darwin
import Foundation
import NetworkExtension
import os

/// The Network Extension's packet tunnel provider. The Concord core runs in this process
/// (linked statically from libconcord_ios.a); the provider owns the utun interface, the core
/// owns routing and the proxy protocols.
///
/// Data plane: the core's TUN stack is a packet channel (`tun.start` with
/// `{"source": {"kind": "channel", "handle": H}}`). Packets from `packetFlow` are pushed with
/// `concord_ios_packet_write`; packets the stack writes are pulled with
/// `concord_ios_packet_read` and handed to `packetFlow`. Packets are bare IP datagrams in
/// both directions, never with a packet-information header.
///
/// Control plane: the app talks JSON-RPC 2.0 to the core through
/// `NETunnelProviderSession.sendProviderMessage`. The extension rewrites the app's request
/// ids into its own id space on the single core session, restores them in the reply, and
/// translates `$/cancel` back. Core notifications (`$/event`) that belong to app
/// subscriptions are appended to the App Group's `frames/` queue, which the app's Runner
/// plugin polls.
final class PacketTunnelProvider: NEPacketTunnelProvider {
    private static let log = Logger(subsystem: "com.follow.clash.ios", category: "PacketTunnel")
    private static let appGroupID = "group.com.follow.clash.ios"
    private static let tunnelAddress = "198.18.0.1"
    private static let tunnelAddressV6 = "fdfe:dcba:9876::1"
    private static let dnsAddressV4 = "198.18.0.2"
    private static let dnsAddressV6 = "fdfe:dcba:9876::2"
    private static let defaultMtu = 1500
    private static let maxQueuedFrames = 256

    private let coreQueue = DispatchQueue(label: "com.follow.clash.core")
    private let stateLock = NSLock()

    private var session: UInt64 = 0
    private var nextRequestID = 1
    private var pending: [Int: PendingRequest] = [:]
    private var subscriptions: [Int: String] = [:]
    private var forwardedRequestIDs: [Int: Int] = [:]
    private var frameSeq = 0
    private var isStopping = false
    private var wakeSource: DispatchSourceRead?
    private var wakeFD: Int32 = -1
    private var pumpScheduled = false
    private var packetHandle: UInt64 = 0
    private var appGroupURL: URL?

    private func locked<T>(_ work: () -> T) -> T {
        stateLock.lock()
        defer { stateLock.unlock() }
        return work()
    }

    // MARK: - Lifecycle

    override func startTunnel(options: [String: NSObject]?, completionHandler: @escaping (Error?) -> Void) {
        Task {
            do {
                try await self.boot(options: options)
                completionHandler(nil)
            } catch {
                Self.log.error("startTunnel failed: \(error.localizedDescription, privacy: .public)")
                self.tearDown()
                completionHandler(error)
            }
        }
    }

    override func stopTunnel(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {
        locked { isStopping = true }
        let group = appGroupURL
        coreQueue.async {
            if self.session != 0 {
                self.sendCoreNotification(method: "tun.stop", params: [:])
                self.sendCoreNotification(method: "engine.stop", params: [:])
            }
            self.tearDown()
            if let group {
                try? FileManager.default.removeItem(at: group.appendingPathComponent("frames"))
            }
            completionHandler()
        }
    }

    override func sleep(completionHandler: @escaping () -> Void) {
        completionHandler()
    }

    override func wake() {}

    private func tearDown() {
        locked { isStopping = true }
        wakeSource?.cancel()
        wakeSource = nil
        wakeFD = -1
        if packetHandle != 0 {
            concord_ios_packet_channel_close(packetHandle)
            packetHandle = 0
        }
        if session != 0 {
            concord_close(session)
            session = 0
        }
        coreQueue.sync {
            for (_, request) in pending {
                request.completion(Data(), "核心会话已关闭")
            }
            pending.removeAll()
            subscriptions.removeAll()
            forwardedRequestIDs.removeAll()
        }
    }

    // MARK: - Boot

    private func boot(options: [String: NSObject]?) async throws {
        guard let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: Self.appGroupID) else {
            throw TunnelError.noAppGroup
        }
        appGroupURL = container
        clearFrameQueue()

        guard concord_start() == 0 else {
            throw TunnelError.coreStartFailed
        }
        let context = Unmanaged.passRetained(self).toOpaque()
        let sessionID = concord_open_callback(Self.deliverCallback, context, Self.releaseCallback)
        guard sessionID != 0 else {
            throw TunnelError.sessionFailed
        }
        session = sessionID

        _ = try await rpc("core.hello", params: [
            "protocol": ["min": 1, "max": 1],
            "client": ["name": "flclash-ios", "version": "0.9.6"],
        ])
        _ = try await rpc("core.init", params: [
            "home": container.path,
            "sdkInt": ProcessInfo.processInfo.operatingSystemVersion.majorVersion,
        ])

        var applyParams: [String: Any] = [:]
        if let profile = options?["profile"] as? String, !profile.isEmpty,
           let profilePath = options?["profilePath"] as? String {
            // The Runner forwarded the profile it built; it is already on disk in the App Group
            // (the profile file lives under the shared home).
            var profileParams: [String: Any] = ["path": profilePath]
            if let overlay = readSharedJSON(container, "overlay.json") as? [String: Any], !overlay.isEmpty {
                profileParams["overlay"] = overlay
            }
            applyParams["profile"] = profileParams
        } else if let state = readSharedState(container),
                  let setup = state["setupParams"] as? [String: Any],
                  let base = setup["base"] as? [String: Any],
                  let path = base["path"] as? String,
                  let overlay = base["overlay"] as? [String: Any] {
            applyParams["profile"] = ["path": path, "overlay": overlay]
        }
        if let optionsJSON = readSharedJSON(container, "options.json") as? [String: Any], !optionsJSON.isEmpty {
            applyParams["options"] = optionsJSON
        }
        _ = try await rpc("config.apply", params: applyParams, timeoutSeconds: 60)
        _ = try await rpc("engine.start", params: [:], timeoutSeconds: 60)

        let tunnel = readTunnelSettings(container)
        guard tunnel.enabled else {
            throw TunnelError.tunDisabled
        }
        try await applyNetworkSettings(tunnel)

        let handle = concord_ios_packet_channel_open()
        guard handle != 0 else {
            throw TunnelError.packetChannelFailed
        }
        packetHandle = handle
        startWakePump()

        var addresses = ["\(Self.tunnelAddress)/30"]
        if tunnel.ipv6 {
            addresses.append("\(Self.tunnelAddressV6)/126")
        }
        var tunParams: [String: Any] = [
            "source": ["kind": "channel", "handle": NSNumber(value: handle)],
            "mtu": tunnel.mtu,
            "address": addresses,
            "dns": tunnel.dns,
        ]
        if let congestion = tunnel.congestionController, !congestion.isEmpty {
            tunParams["congestionController"] = congestion
        }
        _ = try await rpc("tun.start", params: tunParams, timeoutSeconds: 60)

        let streams: [(String, String, [String: Any])] = [
            ("traffic", "traffic.watch", ["intervalMs": 1000, "changesOnly": true, "credit": 8]),
            ("connections", "connection.watch", ["credit": 8]),
            ("logs", "log.watch", ["credit": 8]),
            ("dns", "dns.watch", ["credit": 8]),
            ("proxies", "proxy.watch", ["credit": 8]),
            ("events", "events.watch", ["credit": 8]),
            ("engine", "engine.watch", ["credit": 8]),
        ]
        for (name, method, params) in streams {
            do {
                let result = try await rpc(method, params: params)
                if let body = result as? [String: Any], let sub = body["sub"] as? Int {
                    subscriptions[sub] = name
                    if let snapshot = body["snapshot"] {
                        writeSnapshot(container, name: name, data: snapshot)
                    }
                }
            } catch {
                Self.log.error("subscribe \(name, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            }
        }
        Self.log.info("tunnel up: handle \(handle, privacy: .public), mtu \(tunnel.mtu, privacy: .public)")
    }

    private func applyNetworkSettings(_ tunnel: TunnelSettings) async throws {
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "127.0.0.1")
        settings.mtu = NSNumber(value: tunnel.mtu)
        var ipv4 = NEIPv4Settings(addresses: [Self.tunnelAddress], subnetMasks: ["255.255.255.252"])
        var includedV4: [NEIPv4Route] = []
        var includedV6: [NEIPv6Route] = []
        for cidr in tunnel.routeAddress {
            let route = Self.parseRoute(cidr)
            if let v4 = route.v4 { includedV4.append(v4) }
            if let v6 = route.v6 { includedV6.append(v6) }
        }
        ipv4.includedRoutes = includedV4.isEmpty ? [NEIPv4Route.default()] : includedV4
        var exclude = tunnel.routeExcludeAddress
        if tunnel.bypassPrivateRoute {
            exclude += ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "169.254.0.0/16", "fc00::/7", "fe80::/10"]
        }
        var excludedV4: [NEIPv4Route] = []
        var excludedV6: [NEIPv6Route] = []
        for cidr in exclude {
            let route = Self.parseRoute(cidr)
            if let v4 = route.v4 { excludedV4.append(v4) }
            if let v6 = route.v6 { excludedV6.append(v6) }
        }
        if !excludedV4.isEmpty { ipv4.excludedRoutes = excludedV4 }
        settings.ipv4Settings = ipv4
        if tunnel.ipv6 {
            let ipv6 = NEIPv6Settings(addresses: [Self.tunnelAddressV6], networkPrefixLengths: [NSNumber(value: 126)])
            ipv6.includedRoutes = includedV6.isEmpty ? [NEIPv6Route.default()] : includedV6
            if !excludedV6.isEmpty { ipv6.excludedRoutes = excludedV6 }
            settings.ipv6Settings = ipv6
        }
        if tunnel.dnsHijack {
            settings.dnsSettings = NEDNSSettings(servers: tunnel.dns)
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            self.setTunnelNetworkSettings(settings) { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
    }

    private static func parseRoute(_ cidr: String) -> (v4: NEIPv4Route?, v6: NEIPv6Route?) {
        let parts = cidr.split(separator: "/")
        guard parts.count == 2, let prefix = Int(parts[1]) else { return (nil, nil) }
        let address = String(parts[0])
        if address.contains(":") {
            guard (0...128).contains(prefix) else { return (nil, nil) }
            return (nil, NEIPv6Route(destinationAddress: address, networkPrefixLength: NSNumber(value: prefix)))
        }
        guard (0...32).contains(prefix) else { return (nil, nil) }
        let mask: UInt32 = prefix == 0 ? 0 : (~UInt32(0) << (32 - prefix))
        let text = "\(mask >> 24 & 0xFF).\(mask >> 16 & 0xFF).\(mask >> 8 & 0xFF).\(mask & 0xFF)"
        return (NEIPv4Route(destinationAddress: address, subnetMask: text), nil)
    }

    // MARK: - Packet pump

    /// Starts the thread that moves packets between `packetFlow` and the core's channel.
    /// The core's wake descriptor (the read end of the channel's wake socketpair) is polled
    /// by a dispatch source, so the pump sleeps while the tunnel is idle.
    private func startWakePump() {
        let handle = locked { packetHandle }
        guard handle != 0 else { return }
        let fd = concord_ios_packet_channel_wake_fd(handle)
        guard fd >= 0 else {
            Self.log.error("packet channel wake descriptor unavailable")
            return
        }
        wakeFD = fd
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: coreQueue)
        source.setEventHandler { [weak self] in
            self?.schedulePump()
        }
        source.resume()
        wakeSource = source
        schedulePump()
    }

    private func schedulePump() {
        if pumpScheduled { return }
        pumpScheduled = true
        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            self?.pumpOnce()
        }
    }

    private func pumpOnce() {
        defer {
            coreQueue.async {
                self.pumpScheduled = false
            }
        }
        let handle = locked { packetHandle }
        guard handle != 0 else { return }
        // Core -> packetFlow
        var buffer = [UInt8](repeating: 0, count: 65536)
        var packets: [Data] = []
        var protocols: [NSNumber] = []
        for _ in 0..<64 {
            let n = buffer.withUnsafeMutableBytes { raw in
                concord_ios_packet_read(handle, raw.bindMemory(to: UInt8.self).baseAddress, raw.count)
            }
            if n <= 0 { break }
            let packet = Data(buffer[0..<Int(n)])
            packets.append(packet)
            protocols.append(NSNumber(value: packet.first.map { $0 >> 4 == 6 ? AF_INET6 : AF_INET } ?? AF_INET))
        }
        if !packets.isEmpty {
            packetFlow.writePackets(packets, withProtocols: protocols)
        }
        // packetFlow -> core
        packetFlow.readPackets { [weak self] packets, _ in
            guard let self else { return }
            let handle = self.locked { self.packetHandle }
            if handle == 0 { return }
            for packet in packets {
                packet.withUnsafeBytes { raw in
                    guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
                    _ = concord_ios_packet_write(handle, base, raw.count)
                }
            }
            self.schedulePump()
        }
    }

    // MARK: - App messages

    override func handleAppMessage(_ messageData: Data, completionHandler: ((Data?) -> Void)?) {
        guard locked({ session != 0 }) else {
            completionHandler?(Self.errorEnvelope(id: nil, message: "核心未运行：请先启动 VPN"))
            return
        }
        guard var request = (try? JSONSerialization.jsonObject(with: messageData)) as? [String: Any],
              let method = request["method"] as? String else {
            completionHandler?(Self.errorEnvelope(id: nil, message: "无效的扩展请求：需要 method 和数字 id"))
            return
        }
        guard let appID = (request["id"] as? NSNumber)?.intValue else {
            // Notifications: $/credit and $/cancel carry no id and expect no reply.
            if method == "$/credit" {
                sendCoreNotification(method: method, params: (request["params"] as? [String: Any]) ?? [:])
                completionHandler?(nil)
            } else if method == "$/cancel" {
                let params = (request["params"] as? [String: Any]) ?? [:]
                if let dartID = (params["id"] as? NSNumber)?.intValue {
                    let extID = locked { forwardedRequestIDs.removeValue(forKey: dartID) }
                    if let extID {
                        var translated = params
                        translated["id"] = extID
                        sendCoreNotification(method: method, params: translated)
                    }
                }
                completionHandler?(nil)
            } else {
                completionHandler?(Self.errorEnvelope(id: nil, message: "无效的扩展请求：需要 method 和数字 id"))
            }
            return
        }
        if method == "config.apply" || method == "config.patch" {
            Task {
                do {
                    let response = try await self.forward(request, appID: appID)
                    completionHandler?(response)
                } catch {
                    completionHandler?(Self.errorEnvelope(id: appID, message: error.localizedDescription))
                }
            }
            return
        }
        Task {
            do {
                let response = try await self.forward(request, appID: appID)
                completionHandler?(response)
            } catch {
                completionHandler?(Self.errorEnvelope(id: appID, message: error.localizedDescription))
            }
        }
    }

    private func forward(_ request: [String: Any], appID: Int) async throws -> Data {
        let extID = locked { () -> Int in
            let id = nextRequestID
            nextRequestID += 1
            return id
        }
        var object = request
        object["jsonrpc"] = "2.0"
        object["id"] = extID
        let data = try JSONSerialization.data(withJSONObject: object)
        return try await withCheckedThrowingContinuation { continuation in
            coreQueue.async {
                guard self.session != 0 else {
                    continuation.resume(throwing: TunnelError.rpcFailed("核心会话已关闭"))
                    return
                }
                self.pending[extID] = PendingRequest(appID: appID, completion: { data, error in
                    if let error {
                        continuation.resume(throwing: TunnelError.rpcFailed(error))
                    } else {
                        continuation.resume(returning: data)
                    }
                })
                self.locked { self.forwardedRequestIDs[appID] = extID }
                let sent = data.withUnsafeBytes { raw -> Int32 in
                    guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                    return concord_send(self.session, base, data.count)
                }
                if sent == 0 {
                    self.pending.removeValue(forKey: extID)
                    self.locked { self.forwardedRequestIDs.removeValue(forKey: appID) }
                    continuation.resume(throwing: TunnelError.rpcFailed("会话不存在"))
                    return
                }
                self.coreQueue.asyncAfter(deadline: .now() + 120) {
                    if let request = self.pending.removeValue(forKey: extID) {
                        request.completion(Data(), "调用超时")
                    }
                }
            }
        }
    }

    // MARK: - Core session

    private static let deliverCallback: @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<UInt8>?, Int) -> Bool = { context, data, len in
        guard let context, let data, len > 0 else { return false }
        let provider = Unmanaged<PacketTunnelProvider>.fromOpaque(context).takeUnretainedValue()
        let message = Data(bytes: UnsafeRawPointer(data), count: len)
        provider.coreQueue.async {
            provider.handleCoreMessage(message)
        }
        return true
    }

    private static let releaseCallback: @convention(c) (UnsafeMutableRawPointer?) -> Void = { context in
        guard let context else { return }
        Unmanaged<PacketTunnelProvider>.fromOpaque(context).takeRetainedValue()
    }

    private func rpc(_ method: String, params: [String: Any], timeoutSeconds: TimeInterval = 30) async throws -> Any {
        let response = try await sendRequest(method: method, params: params, timeoutSeconds: timeoutSeconds)
        guard let object = (try? JSONSerialization.jsonObject(with: response)) as? [String: Any] else {
            throw TunnelError.rpcFailed("核心返回了无法解析的响应（\(method)）")
        }
        if let error = object["error"] as? [String: Any] {
            throw TunnelError.rpcFailed((error["message"] as? String) ?? "未知错误（\(method)）")
        }
        return object["result"] ?? NSNull()
    }

    private func sendRequest(method: String, params: [String: Any], timeoutSeconds: TimeInterval) async throws -> Data {
        let extID = locked { () -> Int in
            let id = nextRequestID
            nextRequestID += 1
            return id
        }
        let object: [String: Any] = ["jsonrpc": "2.0", "id": extID, "method": method, "params": params]
        let data = try JSONSerialization.data(withJSONObject: object)
        return try await withCheckedThrowingContinuation { continuation in
            coreQueue.async {
                guard self.session != 0 else {
                    continuation.resume(throwing: TunnelError.rpcFailed("核心会话已关闭"))
                    return
                }
                self.pending[extID] = PendingRequest(appID: nil, completion: { data, error in
                    if let error {
                        continuation.resume(throwing: TunnelError.rpcFailed(error))
                    } else {
                        continuation.resume(returning: data)
                    }
                })
                let sent = data.withUnsafeBytes { raw -> Int32 in
                    guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                    return concord_send(self.session, base, data.count)
                }
                if sent == 0 {
                    self.pending.removeValue(forKey: extID)
                    continuation.resume(throwing: TunnelError.rpcFailed("会话不存在"))
                    return
                }
                self.coreQueue.asyncAfter(deadline: .now() + timeoutSeconds) {
                    if let request = self.pending.removeValue(forKey: extID) {
                        request.completion(Data(), "调用超时（\(method)）")
                    }
                }
            }
        }
    }

    private func sendCoreNotification(method: String, params: [String: Any]) {
        guard locked({ session != 0 }) else { return }
        guard let data = try? JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "method": method, "params": params]) else { return }
        data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            _ = concord_send(self.session, base, data.count)
        }
    }

    /// Runs on coreQueue.
    private func handleCoreMessage(_ data: Data) {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return
        }
        if (object["method"] as? String) == "$/event" {
            let params = object["params"] as? [String: Any]
            let sub = (params?["sub"] as? NSNumber)?.intValue
            if let sub, subscriptions[sub] == nil {
                enqueuePushedFrame(data)
            }
            if let sub, let kind = subscriptions[sub] {
                handleStreamEvent(kind: kind, params: params)
            }
            return
        }
        guard let extID = (object["id"] as? NSNumber)?.intValue,
              let request = pending.removeValue(forKey: extID) else {
            return
        }
        var response = object
        if let appID = request.appID {
            response["id"] = appID
            let result = object["result"] as? [String: Any]
            if let sub = result?["sub"] as? NSNumber {
                locked { subscriptions[sub.intValue] = "app" }
            } else {
                locked { forwardedRequestIDs.removeValue(forKey: appID) }
            }
        }
        let out = (try? JSONSerialization.data(withJSONObject: response)) ?? data
        request.completion(out, nil)
    }

    // MARK: - Streams

    private func handleStreamEvent(kind: String, params: [String: Any]?) {
        guard let params else { return }
        if let snapshot = params["snapshot"], let container = appGroupURL {
            writeSnapshot(container, name: kind, data: snapshot)
        }
        if let events = params["data"] as? [Any], let container = appGroupURL {
            appendSnapshot(container, name: kind, events: events)
        }
        if let sub = (params["sub"] as? NSNumber)?.intValue {
            sendCoreNotification(method: "$/credit", params: ["sub": sub, "n": 1])
        }
    }

    private func writeSnapshot(_ container: URL, name: String, data: Any) {
        let payload: [String: Any] = ["updatedAt": Int(Date().timeIntervalSince1970 * 1000), "data": data]
        guard let encoded = try? JSONSerialization.data(withJSONObject: payload) else { return }
        let file = container.appendingPathComponent("snapshots").appendingPathComponent("\(name).json")
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? encoded.write(to: file, options: .atomic)
    }

    private func appendSnapshot(_ container: URL, name: String, events: [Any]) {
        let file = container.appendingPathComponent("snapshots").appendingPathComponent("\(name).json")
        var entries: [Any] = []
        if let existing = try? Data(contentsOf: file),
           let payload = (try? JSONSerialization.jsonObject(with: existing)) as? [String: Any],
           let data = payload["data"] as? [Any] {
            entries = data
        }
        entries.append(contentsOf: events)
        if entries.count > 500 {
            entries = Array(entries.suffix(500))
        }
        writeSnapshot(container, name: name, data: entries)
    }

    private func enqueuePushedFrame(_ data: Data) {
        guard let container = appGroupURL else { return }
        let dir = container.appendingPathComponent("frames")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        frameSeq += 1
        let file = dir.appendingPathComponent(String(format: "%010d.frame", frameSeq))
        try? data.write(to: file, options: .atomic)
        if let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
            let queued = files.filter { $0.pathExtension == "frame" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
            if queued.count > Self.maxQueuedFrames {
                for stale in queued.dropLast(Self.maxQueuedFrames) {
                    try? FileManager.default.removeItem(at: stale)
                }
            }
        }
    }

    private func clearFrameQueue() {
        frameSeq = 0
        guard let container = appGroupURL else { return }
        let dir = container.appendingPathComponent("frames")
        if let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
            for file in files where file.pathExtension == "frame" {
                try? FileManager.default.removeItem(at: file)
            }
        }
    }

    // MARK: - Shared files

    private func readSharedState(_ container: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: container.appendingPathComponent("shared-state.json")),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return nil
        }
        return object
    }

    private func readSharedJSON(_ container: URL, _ name: String) -> Any? {
        guard let data = try? Data(contentsOf: container.appendingPathComponent(name)) else { return nil }
        return try? JSONSerialization.jsonObject(with: data)
    }

    private struct TunnelSettings {
        let enabled: Bool
        let mtu: Int
        let ipv6: Bool
        let dns: [String]
        let routeAddress: [String]
        let routeExcludeAddress: [String]
        let bypassPrivateRoute: Bool
        let dnsHijack: Bool
        let congestionController: String?
    }

    private func readTunnelSettings(_ container: URL) -> TunnelSettings {
        let json = (readSharedJSON(container, "tunnel.json") as? [String: Any]) ?? [:]
        let enabled = json["enabled"] as? Bool ?? true
        let mtu = max(1280, min(65535, (json["mtu"] as? NSNumber)?.intValue ?? Self.defaultMtu))
        let ipv6 = json["ipv6"] as? Bool ?? false
        var dns = [Self.dnsAddressV4]
        if ipv6 { dns.append(Self.dnsAddressV6) }
        return TunnelSettings(
            enabled: enabled,
            mtu: mtu,
            ipv6: ipv6,
            dns: dns,
            routeAddress: json["route-address"] as? [String] ?? [],
            routeExcludeAddress: json["route-exclude-address"] as? [String] ?? [],
            bypassPrivateRoute: json["bypass-private-route"] as? Bool ?? false,
            dnsHijack: json["dns-hijack"] as? Bool ?? true,
            congestionController: json["congestion-controller"] as? String
        )
    }

    private static func errorEnvelope(id: Int?, message: String) -> Data {
        var envelope: [String: Any] = ["jsonrpc": "2.0", "error": ["code": -32001, "message": message]]
        envelope["id"] = id.map { NSNumber(value: $0) } ?? NSNull()
        return (try? JSONSerialization.data(withJSONObject: envelope)) ?? Data()
    }
}

private struct PendingRequest {
    let appID: Int?
    let completion: (Data, String?) -> Void
}

private enum TunnelError: LocalizedError {
    case noAppGroup
    case coreStartFailed
    case sessionFailed
    case tunDisabled
    case packetChannelFailed
    case rpcFailed(String)

    var errorDescription: String? {
        switch self {
        case .noAppGroup: return "App Group 容器不可用，请检查扩展的签名配置"
        case .coreStartFailed: return "Concord 核心启动失败"
        case .sessionFailed: return "无法打开核心会话"
        case .tunDisabled: return "TUN 未启用"
        case .packetChannelFailed: return "无法创建数据包通道"
        case .rpcFailed(let message): return message
        }
    }
}
