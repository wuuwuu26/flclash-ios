import CoreLocation
import Flutter
import Foundation
import NetworkExtension
import Network
import Security
import UIKit

/// Bridges Dart's `Service` (`lib/plugins/service.dart`) to iOS.
///
/// - `com.follow.clash/service`: `init`, `syncState`, `start`, `stop`, `isRunning`,
///   `drainFrames`, `shutdown`; `start`/`stop` drive the `NETunnelProviderManager` whose
///   protocol is the bundled `PacketTunnel` extension. `syncState` saves the shared state in
///   the App Group so the extension can boot from the current profile and VPN options.
/// - `com.follow.clash/core`: `send` carries one JSON-RPC frame. While the tunnel is up it
///   goes to the extension's core through `sendProviderMessage`; while it is down it goes
///   to the in-app core (`libconcord_ios.a`). Replies and pushed frames come back as
///   `event` calls on the service channel.
/// - `com.follow.clash/app`: `watchNetwork` (NWPathMonitor → `networkChanged`),
///   `openAppSettings`, `openCertificateSettings`, `verifyMitmLeaf`.
/// - `com.follow.clash/wifi_ssid`: `getSsid`, `checkPermission`, `requestPermission`.
public final class ConcordTunnelPlugin: NSObject, FlutterPlugin, CLLocationManagerDelegate {
  private static let serviceChannelName = "com.follow.clash/service"
  private static let coreChannelName = "com.follow.clash/core"
  private static let appChannelName = "com.follow.clash/app"
  private static let wifiSsidChannelName = "com.follow.clash/wifi_ssid"
  private static let appGroupID = "group.com.follow.clash.ios"
  private static let providerBundleID = "com.follow.clash.ios.PacketTunnel"
  private static let mitmCheckHost = "mitm-check.flclash.invalid"

  private let serviceChannel: FlutterMethodChannel
  private let coreChannel: FlutterMethodChannel
  private let appChannel: FlutterMethodChannel
  private let wifiChannel: FlutterMethodChannel
  private var manager: NETunnelProviderManager?
  private var statusObserver: NSObjectProtocol?
  private var pathMonitor: NWPathMonitor?
  private var pathQueue = DispatchQueue(label: "com.follow.clash.path")
  private var lastPathStatus: Network.NWPath.Status = .requiresConnection
  private var commandRevision = 0
  private var startRequested = false
  private var connectedAt: Date?
  private var appCoreSession: UInt64 = 0
  private var appCoreStarted = false
  private var inAppCoreReady = false
  private var locationManager: CLLocationManager?
  private var wifiPermissionResult: FlutterResult?

  private init(serviceChannel: FlutterMethodChannel, coreChannel: FlutterMethodChannel, appChannel: FlutterMethodChannel, wifiChannel: FlutterMethodChannel) {
    self.serviceChannel = serviceChannel
    self.coreChannel = coreChannel
    self.appChannel = appChannel
    self.wifiChannel = wifiChannel
  }

  public static func register(with registrar: FlutterPluginRegistrar) {
    let messenger = registrar.messenger()
    let service = FlutterMethodChannel(name: serviceChannelName, binaryMessenger: messenger)
    let core = FlutterMethodChannel(name: coreChannelName, binaryMessenger: messenger)
    let app = FlutterMethodChannel(name: appChannelName, binaryMessenger: messenger)
    let wifi = FlutterMethodChannel(name: wifiSsidChannelName, binaryMessenger: messenger)
    let instance = ConcordTunnelPlugin(serviceChannel: service, coreChannel: core, appChannel: app, wifiChannel: wifi)
    registrar.addMethodCallDelegate(instance, channel: service)
    registrar.addMethodCallDelegate(instance, channel: core)
    registrar.addMethodCallDelegate(instance, channel: app)
    registrar.addMethodCallDelegate(instance, channel: wifi)
    instance.loadExistingManager()
  }

  /// Attaches to the tunnel the system already runs, so a launch with the VPN up routes RPC
  /// to the extension and reports it running instead of treating the tunnel as stopped.
  private func loadExistingManager() {
    NETunnelProviderManager.loadAllFromPreferences { managers, _ in
      guard let existing = managers?.first(where: { manager in
        (manager.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == Self.providerBundleID
      }) else { return }
      DispatchQueue.main.async {
        if self.manager == nil {
          self.manager = existing
          self.observeStatus(of: existing)
          if existing.connection.status == .connected {
            self.connectedAt = Date()
            self.serviceChannel.invokeMethod("status", arguments: true)
          }
        }
      }
    }
  }

  deinit {
    if let statusObserver {
      NotificationCenter.default.removeObserver(statusObserver)
    }
  }

  public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "init":
      handleInit(result: result)
    case "session":
      result(nil)
    case "syncState":
      handleSyncState(call, result: result)
    case "start":
      commandRevision = call.arguments as? Int ?? commandRevision + 1
      startRequested = true
      handleStart(result: result)
    case "stop":
      commandRevision = call.arguments as? Int ?? commandRevision + 1
      startRequested = false
      handleStop(result: result)
    case "isRunning":
      let status = manager?.connection.status
      result(status == .connected || status == .connecting || status == .reasserting)
    case "drainFrames":
      handleDrainFrames(call, result: result)
    case "shutdown":
      handleShutdown(result: result)
    case "getRunTime":
      result(connectedAt.map { Int($0.timeIntervalSince1970 * 1000) } ?? 0)
    case "send":
      handleSend(call, result: result)
    case "appGroupPath":
      if let container = appGroupContainer() {
        result(container.path)
      } else {
        result(FlutterError(code: "no_app_group", message: "App Group container unavailable", details: nil))
      }
    case "openAppSettings", "openCertificateSettings":
      guard let url = URL(string: UIApplication.openSettingsURLString) else {
        result(false)
        return
      }
      UIApplication.shared.open(url, options: [:]) { opened in result(opened) }
    case "verifyMitmLeaf":
      handleVerifyMitmLeaf(call, result: result)
    case "getSsid":
      handleGetSsid(result: result)
    case "checkPermission":
      result(wifiPermissionCode())
    case "requestPermission":
      handleRequestWifiPermission(result: result)
    case "watchNetwork":
      handleWatchNetwork(call, result: result)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  // MARK: - Shared container

  private func appGroupContainer() -> URL? {
    FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: Self.appGroupID)
  }

  // MARK: - In-app core

  private static let appCoreDeliver: @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<UInt8>?, Int) -> Bool = { context, data, len in
    guard let context, let data, len > 0 else { return false }
    let plugin = Unmanaged<ConcordTunnelPlugin>.fromOpaque(context).takeUnretainedValue()
    let bytes = Data(bytes: UnsafeRawPointer(data), count: len)
    DispatchQueue.main.async {
      plugin.serviceChannel.invokeMethod("event", arguments: FlutterStandardTypedData(bytes: bytes))
    }
    return true
  }

  private static let appCoreRelease: @convention(c) (UnsafeMutableRawPointer?) -> Void = { context in
    guard let context else { return }
    Unmanaged<ConcordTunnelPlugin>.fromOpaque(context).takeRetainedValue()
  }

  /// Starts the Concord core in this process (once) and opens the session the app uses
  /// while the tunnel is down: profiles, rules, delay tests and config validation all work
  /// without a VPN connection.
  private func startAppCore() {
    guard !appCoreStarted else { return }
    appCoreStarted = true
    guard concord_start() == 0 else {
      NSLog("[ConcordTunnelPlugin] in-app Core failed to start")
      return
    }
    let context = Unmanaged.passRetained(self).toOpaque()
    let session = concord_open_callback(Self.appCoreDeliver, context, Self.appCoreRelease)
    guard session != 0 else {
      NSLog("[ConcordTunnelPlugin] in-app Core session failed to open")
      return
    }
    appCoreSession = session
  }

  private func handleInit(result: @escaping FlutterResult) {
    startAppCore()
    if appGroupContainer() != nil {
      result("")
      return
    }
    result("App Group container unavailable")
  }

  private func handleShutdown(result: @escaping FlutterResult) {
    if appCoreSession != 0 {
      concord_close(appCoreSession)
      appCoreSession = 0
      appCoreStarted = false
      inAppCoreReady = false
    }
    result("")
  }

  // MARK: - Shared state

  /// Saves the shared state the extension boots from: the `shared-state.json` and the
  /// `tunnel.json` derived from its `vpnOptions`, in the App Group container.
  private func handleSyncState(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    guard let container = appGroupContainer(),
          let json = call.arguments as? String,
          let data = json.data(using: .utf8)
    else {
      result("shared state could not be saved")
      return
    }
    do {
      try data.write(to: container.appendingPathComponent("shared-state.json"), options: .atomic)
      writeTunnelSettings(fromSharedStateJSON: json, to: container)
      result("")
    } catch {
      result(error.localizedDescription)
    }
  }

  private func writeTunnelSettings(fromSharedStateJSON json: String, to container: URL) {
    guard let data = json.data(using: .utf8),
          let state = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
          let vpn = state["vpnOptions"] as? [String: Any]
    else {
      NSLog("[ConcordTunnelPlugin] tunnel.json skipped: no vpnOptions in shared state")
      return
    }
    var tunnel: [String: Any] = [
      "enabled": vpn["enable"] as? Bool ?? true,
      "ipv6": vpn["ipv6"] as? Bool ?? false,
      "dns-hijack": true,
      "route-address": vpn["routes"] as? [String] ?? [],
      "route-exclude-address": vpn["routeExcludeAddress"] as? [String] ?? [],
      "bypass-private-route": vpn["bypassPrivateRoute"] as? Bool ?? false,
    ]
    if let mtu = vpn["mtu"] as? NSNumber, mtu.intValue > 0 {
      tunnel["mtu"] = mtu
    }
    if let congestion = vpn["congestionController"] as? String, !congestion.isEmpty {
      tunnel["congestion-controller"] = congestion
    }
    do {
      let out = try JSONSerialization.data(withJSONObject: tunnel, options: [.sortedKeys])
      try out.write(to: container.appendingPathComponent("tunnel.json"), options: .atomic)
    } catch {
      NSLog("[ConcordTunnelPlugin] tunnel.json write failed: \(error.localizedDescription)")
    }
  }

  // MARK: - Tunnel

  private func handleStart(result: @escaping FlutterResult) {
    withManager { managerResult in
      switch managerResult {
      case .success(let manager):
        self.startTunnel(with: manager, result: result)
      case .failure(let error):
        NSLog("[ConcordTunnelPlugin] withManager failed at start: \(Self.startErrorDetail(error))")
        self.reportStopped(failure: "service", detail: Self.startErrorDetail(error))
        result(false)
      }
    }
  }

  private func startTunnel(with manager: NETunnelProviderManager, result: @escaping FlutterResult) {
    var options: [String: NSObject] = [:]
    if let container = appGroupContainer(),
       let data = try? Data(contentsOf: container.appendingPathComponent("shared-state.json")),
       let state = String(data: data, encoding: .utf8) {
      options["sharedState"] = state as NSString
      if let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
         let setup = object["setupParams"] as? [String: Any],
         let base = setup["base"] as? [String: Any],
         let path = base["path"] as? String,
         let profile = try? String(contentsOfFile: path, encoding: .utf8),
         !profile.isEmpty {
        options["profile"] = profile as NSString
        options["profilePath"] = path as NSString
      }
    }
    do {
      try manager.connection.startVPNTunnel(options: options)
      result(true)
    } catch {
      let detail = Self.startErrorDetail(error)
      NSLog("[ConcordTunnelPlugin] startVPNTunnel failed: \(detail)")
      self.reportStopped(failure: self.failureCode(error), detail: detail)
      result(false)
    }
  }

  private func handleStop(result: @escaping FlutterResult) {
    if let manager {
      manager.connection.stopVPNTunnel()
      result(true)
      return
    }
    NETunnelProviderManager.loadAllFromPreferences { managers, _ in
      let existing = managers?.first(where: { manager in
        (manager.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == Self.providerBundleID
      })
      DispatchQueue.main.async {
        if let existing {
          self.manager = existing
          self.connectedAt = nil
        }
        existing?.connection.stopVPNTunnel()
        result(true)
      }
    }
  }

  private func withManager(_ completion: @escaping (Result<NETunnelProviderManager, Error>) -> Void) {
    if let manager {
      arm(manager, completion: completion)
      return
    }
    NETunnelProviderManager.loadAllFromPreferences { managers, error in
      if let error {
        completion(.failure(error))
        return
      }
      if let existing = managers?.first(where: { manager in
        (manager.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == Self.providerBundleID
      }) {
        self.arm(existing, completion: completion)
        return
      }
      let created = NETunnelProviderManager()
      created.localizedDescription = "FlClash"
      let proto = NETunnelProviderProtocol()
      proto.providerBundleIdentifier = Self.providerBundleID
      proto.serverAddress = "FlClash"
      proto.includeAllNetworks = false
      proto.excludeLocalNetworks = true
      created.protocolConfiguration = proto
      created.isEnabled = true
      created.saveToPreferences { error in
        if let error {
          completion(.failure(error))
          return
        }
        created.loadFromPreferences { error in
          if let error {
            completion(.failure(error))
            return
          }
          self.arm(created, completion: completion)
        }
      }
    }
  }

  private func arm(_ manager: NETunnelProviderManager, completion: @escaping (Result<NETunnelProviderManager, Error>) -> Void) {
    manager.isEnabled = true
    if let proto = manager.protocolConfiguration as? NETunnelProviderProtocol {
      proto.disconnectOnSleep = false
      proto.includeAllNetworks = false
      proto.excludeLocalNetworks = true
    }
    manager.saveToPreferences { error in
      if let error {
        completion(.failure(error))
        return
      }
      manager.loadFromPreferences { error in
        if let error {
          NSLog("[ConcordTunnelPlugin] arm loadFromPreferences failed (tolerated): \(error.localizedDescription)")
        }
        self.manager = manager
        self.observeStatus(of: manager)
        completion(.success(manager))
      }
    }
  }

  private func observeStatus(of manager: NETunnelProviderManager) {
    if let statusObserver {
      NotificationCenter.default.removeObserver(statusObserver)
    }
    statusObserver = NotificationCenter.default.addObserver(
      forName: .NEVPNStatusDidChange,
      object: manager.connection,
      queue: .main
    ) { [weak self] _ in
      guard let self else { return }
      switch manager.connection.status {
      case .connected:
        if self.connectedAt == nil {
          self.connectedAt = Date()
        }
        self.serviceChannel.invokeMethod("status", arguments: true)
      case .disconnected, .invalid:
        self.connectedAt = nil
        self.serviceChannel.invokeMethod("status", arguments: false)
        if self.startRequested {
          self.startRequested = false
          self.reportStopped(
            failure: "service",
            detail: "tunnel dropped before connected (status \(manager.connection.status.rawValue)); check Settings > Privacy > Analytics for a PacketTunnel crash"
          )
        }
      default:
        break
      }
    }
  }

  private func reportStopped(failure: String?, detail: String?) {
    var report: [String: Any] = ["revision": commandRevision, "tunnelDropped": true]
    if let failure { report["failure"] = failure }
    if let detail { report["errorDetail"] = detail }
    serviceChannel.invokeMethod("stopped", arguments: report)
  }

  private func failureCode(_ error: Error) -> String {
    let ns = error as NSError
    if ns.domain == NEVPNErrorDomain, ns.code == NEVPNError.configurationInvalid.rawValue {
      return "vpn_permission"
    }
    return "service"
  }

  private static func startErrorDetail(_ error: Error) -> String {
    let ns = error as NSError
    return "\(ns.domain):\(ns.code) — \(ns.localizedDescription)"
  }

  // MARK: - JSON-RPC frames

  private func handleSend(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    guard let data = call.arguments as? FlutterStandardTypedData else {
      result(FlutterError(code: "bad_frame", message: "send expects Uint8List", details: nil))
      return
    }
    if manager?.connection.status == .connected,
       let session = manager?.connection as? NETunnelProviderSession {
      do {
        try session.sendProviderMessage(data.data) { [weak self] reply in
          guard let self, let reply else { return }
          self.serviceChannel.invokeMethod("event", arguments: FlutterStandardTypedData(bytes: reply))
        }
      } catch {
        result(FlutterError(code: "send_failed", message: error.localizedDescription, details: nil))
        return
      }
      result(nil)
      return
    }
    guard appCoreSession != 0 else {
      result(FlutterError(code: "not_connected", message: "Tunnel session is not up", details: nil))
      return
    }
    // The in-app core gets its home and Geo databases from here: the session is one JSON-RPC
    // conversation shared with the app, so the first `core.init` the app sends takes over
    // the handshake.
    if let request = (try? JSONSerialization.jsonObject(with: data.data)) as? [String: Any],
       (request["method"] as? String) == "core.init" {
      absorbHandshake(request)
    }
    let frame = data.data
    let sent = frame.withUnsafeBytes { raw -> Int32 in
      guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return 0 }
      return concord_send(appCoreSession, base, frame.count)
    }
    guard sent != 0 else {
      result(FlutterError(code: "core_not_running", message: "In-app Core session is closed", details: nil))
      return
    }
    result(nil)
  }

  /// Runs `core.hello` and `core.init` on the in-app core once, before the app's own frames
  /// reach it, so every session starts with the handshake the core requires.
  private func absorbHandshake(_ request: [String: Any]) {
    guard !inAppCoreReady, let container = appGroupContainer() else { return }
    inAppCoreReady = true
    ensureGeo(container)
    let home = container.path
    let version = (request["params"] as? [String: Any])?["sdkInt"] as? Int ?? 0
    // A string id never collides with the app's numeric ids; replies to these are dropped
    // by the Dart client (unknown id) and harmless.
    let hello: [String: Any] = [
      "jsonrpc": "2.0",
      "id": "plugin-hello",
      "method": "core.hello",
      "params": ["protocol": ["min": 1, "max": 1], "client": ["name": "flclash-ios", "version": "0.9.6"]],
    ]
    let initRequest: [String: Any] = [
      "jsonrpc": "2.0",
      "id": "plugin-init",
      "method": "core.init",
      "params": ["home": home, "sdkInt": version],
    ]
    for message in [hello, initRequest] {
      if let data = try? JSONSerialization.data(withJSONObject: message) {
        data.withUnsafeBytes { raw in
          guard let base = raw.bindMemory(to: UInt.self).baseAddress else { return }
          _ = concord_send(appCoreSession, base, data.count)
        }
      }
    }
  }

  /// Writes the embedded Geo databases into the core's home if they are missing.
  private func ensureGeo(_ container: URL) {
    guard let bundle = Bundle.main.resourcePath else { return }
    for name in ["GEOIP.metadb", "GEOSITE.dat"] {
      let target = container.appendingPathComponent(name)
      if FileManager.default.fileExists(atPath: target.path) { continue }
      let candidates = [
        "\(bundle)/flutter_assets/assets/data/\(name)",
        "\(bundle)/Frameworks/App.framework/flutter_assets/assets/data/\(name)",
      ]
      for source in candidates where FileManager.default.fileExists(atPath: source) {
        try? FileManager.default.removeItem(at: target)
        try? FileManager.default.copyItem(atPath: source, toPath: target.path)
        break
      }
    }
  }

  /// Frames the extension queued in the App Group (`frames/<seq>.frame`), newer than `after`.
  private func handleDrainFrames(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    guard let container = appGroupContainer() else {
      result([Any]())
      return
    }
    let args = call.arguments as? [String: Any]
    let after = (args?["after"] as? NSNumber)?.intValue ?? -1
    let dir = container.appendingPathComponent("frames")
    guard let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else {
      result([Any]())
      return
    }
    var frames: [[String: Any]] = []
    for file in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
      guard file.pathExtension == "frame",
            let seq = Int(file.deletingPathExtension().lastPathComponent),
            seq > after,
            let data = try? Data(contentsOf: file) else { continue }
      frames.append(["seq": seq, "data": FlutterStandardTypedData(bytes: data)])
    }
    result(frames)
  }

  // MARK: - App channel

  private func handleWatchNetwork(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let on = call.arguments as? Bool ?? false
    if on {
      if pathMonitor == nil {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
          guard let self else { return }
          let status = path.status
          let wifi = path.usesInterfaceType(.wifi)
          let vpn = path.usesInterfaceType(.other)
          if status != self.lastPathStatus || wifi || vpn {
            self.lastPathStatus = status
            DispatchQueue.main.async {
              self.appChannel.invokeMethod("networkChanged", arguments: ["wifi": wifi, "vpn": vpn])
            }
          }
        }
        monitor.start(queue: pathQueue)
        pathMonitor = monitor
      }
    } else {
      pathMonitor?.cancel()
      pathMonitor = nil
    }
    result(true)
  }

  private func handleVerifyMitmLeaf(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    guard let args = call.arguments as? [String: Any],
          let data = (args["der"] as? FlutterStandardTypedData)?.data else {
      result(false)
      return
    }
    DispatchQueue.global(qos: .userInitiated).async {
      result(Self.verifyMitmLeaf(data))
    }
  }

  private static func verifyMitmLeaf(_ der: Data) -> Bool {
    guard let cert = SecCertificateCreateWithData(nil, der as CFData) else { return false }
    var trust: SecTrust?
    let policy = SecPolicyCreateSSL(true, Self.mitmCheckHost as CFString)
    guard SecTrustCreateWithCertificates(cert, policy, &trust) == errSecSuccess, let trust else {
      return false
    }
    var error: CFError?
    return SecTrustEvaluateWithError(trust, &error)
  }

  // MARK: - Wi-Fi SSID (On-Demand page)

  private func handleGetSsid(result: @escaping FlutterResult) {
    if #available(iOS 14.0, *) {
      NEHotspotNetwork.fetchCurrent { network in
        DispatchQueue.main.async {
          result(network?.ssid)
        }
      }
    } else {
      result(nil)
    }
  }

  private func wifiPermissionCode() -> Int {
    switch CLLocationManager().authorizationStatus {
    case .authorizedAlways, .authorizedWhenInUse: return 0
    case .denied, .restricted: return 2
    default: return 1
    }
  }

  private func handleRequestWifiPermission(result: @escaping FlutterResult) {
    wifiPermissionResult = result
    if locationManager == nil {
      let manager = CLLocationManager()
      manager.delegate = self
      locationManager = manager
    }
    let status = locationManager?.authorizationStatus ?? .notDetermined
    if status == .notDetermined {
      locationManager?.requestWhenInUseAuthorization()
    } else {
      wifiPermissionResult = nil
      result(wifiPermissionCode())
    }
  }

  public func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
    if let result = wifiPermissionResult, manager.authorizationStatus != .notDetermined {
      wifiPermissionResult = nil
      result(wifiPermissionCode())
    }
  }
}
