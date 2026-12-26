import 'dart:async';
import 'dart:convert';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/core/api/frame_channel.dart';
import 'package:fl_clash/core/api/channels/ffi_channel.dart';
import 'package:fl_clash/core/ios/ios_frames.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

typedef ServiceRun = ({VpnOptions options, DateTime startedAt});

typedef ServiceRunId = ({int generation, int serial});

final class ServiceObservation {
  ServiceObservation.fromSnapshot(this.seen, Map<String, dynamic> data)
    : seq = data['seq'] as int,
      intent = data['intent'] as int,
      wanted = data['wanted'] as bool,
      paused = data['paused'] as bool,
      settled = data['settled'] as bool,
      owner = data['owner'] as int?,
      failure = ServiceFailure.fromCode(data['failure']),
      failureMessage = data['failureMessage'] as String?,
      failedControl = data['failedControl'] as int?,
      failedOperation = data['failedOperation'] as int?,
      run = data['run'] == null
          ? null
          : (
              generation: data['run']['generation'] as int,
              serial: data['run']['serial'] as int,
            ),
      actual = data['actual'] == null
          ? null
          : _decodeRun(data['actual'] as Map<String, dynamic>) {
    if ((run == null) != (actual == null) ||
        paused && !wanted ||
        settled && wanted && !paused && run == null) {
      throw const FormatException('Inconsistent service observation');
    }
  }

  final int seq, seen, intent;
  final bool wanted, paused, settled;
  final int? owner, failedOperation, failedControl;
  final ServiceFailure? failure;
  final String? failureMessage;
  final ServiceRunId? run;
  final ServiceRun? actual;
}

ServiceRun _decodeRun(Map<String, dynamic> run) => (
  options: VpnOptions.fromJson(run['options'] as Map<String, dynamic>),
  startedAt: DateTime.fromMillisecondsSinceEpoch(run['startedAt'] as int),
);

typedef ServiceClaim = (int revision, Future<bool> taken);

abstract mixin class ServiceListener {
  /// [revision] is the command the stop answers; whether it still matters is the listener's call.
  void onServiceStopped(int revision, [int? control]) {}

  Future<bool> onServiceStart() async => false;

  void onUsageKept() {}

  /// The tunnel's actual status flipped on iOS: true once the PacketTunnel extension is
  /// connected and the session's frames are served by it, false when it is not running.
  void onTunnelStatus(bool connected) {}

  /// The tunnel dropped before it connected; [failure] is the plugin's failure code.
  void onTunnelFailed(String? failure, String? errorDetail) {}
}

class Service {
  static Service? _instance;
  late MethodChannel methodChannel;
  MethodChannel? _coreChannel;
  Timer? _frameTimer;
  int _lastFrameSeq = -1;
  bool? _lastTunnelStatus;
  int _commandRevision = 0;

  @visibleForTesting
  static SessionFrameChannel Function({void Function(int session)? onSession})
  framesFactory = _defaultFramesFactory;

  static SessionFrameChannel _defaultFramesFactory({
    void Function(int session)? onSession,
  }) {
    return system.isIOS
        ? createIosFrames(
            const MethodChannel('$packageName/core'),
            onSession: onSession,
          )
        : FfiFrameChannel(onSession: onSession);
  }

  /// The frames of the Core's JSON-RPC session.
  late final SessionFrameChannel frames = framesFactory(
    onSession: _attachSession,
  );

  final ObserverList<ServiceListener> _listeners =
      ObserverList<ServiceListener>();

  int _listener = 0;
  int minimumSeen = 0;
  void Function()? onUncertainDelivery;

  Stream<ServiceObservation> observe() {
    final id = ++_listener;
    return const EventChannel('$packageName/service/observation')
        .receiveBroadcastStream(id)
        .where((event) => event is Map && event['listener'] == id)
        .map((event) {
          final data = event as Map;
          return ServiceObservation.fromSnapshot(
            data['seen'] as int,
            json.decode(data['snapshot'] as String) as Map<String, dynamic>,
          );
        });
  }

  Future<T?> _issue<T>(
    String method,
    int revision,
    Map<String, Object> args,
  ) async {
    final previous = minimumSeen;
    minimumSeen = revision;
    try {
      return await methodChannel.invokeMethod<T>(method, args);
    } catch (_) {
      if (minimumSeen == revision) {
        minimumSeen = previous;
        onUncertainDelivery?.call();
      }
      rethrow;
    }
  }

  (int, Future<bool>) restart(int expected, ServiceRunId run) {
    final revision = ++_commandRevision;
    final answer = _issue<int>('restart', revision, {
      'revision': revision,
      'expected': expected,
      'generation': run.generation,
      'serial': run.serial,
    });
    return (revision, answer.then((value) => value != null));
  }

  @visibleForTesting
  static void resetInstance() {
    _instance = null;
  }

  factory Service() {
    _instance ??= Service._internal();
    return _instance!;
  }

  Service._internal() {
    methodChannel = const MethodChannel('$packageName/service');
    _coreChannel = const MethodChannel('$packageName/core');
    methodChannel.setMethodCallHandler((call) async {
      switch (call.method) {
        case 'event':
          _receiveFrame(call.arguments);
          return null;
        case 'start':
          var accepted = false;
          for (final listener in List.of(_listeners)) {
            try {
              if (await listener.onServiceStart()) accepted = true;
            } catch (error) {
              commonPrint.log(
                'Service start delivery failed: $error',
                logLevel: LogLevel.error,
              );
            }
          }
          return accepted;
        case 'stopped':
          final report = call.arguments as Map<Object?, Object?>;
          final revision = report['revision'];
          if (revision is! int) {
            break;
          }
          if (report['tunnelDropped'] == true) {
            final detail = report['errorDetail'];
            final failure = report['failure'];
            _dispatch(
              'tunnel failure',
              (listener) => listener.onTunnelFailed(
                failure is String ? failure : null,
                detail is String && detail.isNotEmpty ? detail : null,
              ),
            );
            if (detail is String && detail.isNotEmpty) {
              commonPrint.log(
                'iOS tunnel failed: $detail',
                logLevel: LogLevel.error,
              );
            }
            break;
          }
          _dispatch(
            'stop report',
            (listener) =>
                listener.onServiceStopped(revision, report['control'] as int?),
          );
          break;
        case 'status':
          final connected = call.arguments;
          if (connected is bool && connected != _lastTunnelStatus) {
            _lastTunnelStatus = connected;
            if (connected) {
              startFramePolling();
            } else {
              _stopFramePolling();
            }
            _dispatch(
              'tunnel status',
              (listener) => listener.onTunnelStatus(connected),
            );
          }
          break;
        case 'usageKept':
          _dispatch('usage report', (listener) => listener.onUsageKept());
          break;
        default:
          throw MissingPluginException();
      }
      return null;
    });
  }

  /// Hands one frame from the platform to the session's frame channel. The Android FFI
  /// channel delivers through its native port, so only the iOS channel takes frames here.
  void _receiveFrame(Object? frame) {
    final channel = frames;
    final Uint8List bytes;
    if (frame is Uint8List) {
      bytes = frame;
    } else if (frame is List<int>) {
      bytes = Uint8List.fromList(frame);
    } else {
      return;
    }
    if (channel is IosFrameChannel) {
      channel.receive(bytes);
    }
  }

  void _dispatch(String label, void Function(ServiceListener) deliver) {
    for (final listener in List.of(_listeners)) {
      try {
        deliver(listener);
      } catch (error) {
        commonPrint.log(
          'Unable to dispatch $label: $error',
          logLevel: LogLevel.error,
        );
      }
    }
  }

  (int, Future<int?>) _claim(
    String method, {
    int? expected,
    bool autoRun = false,
  }) {
    final revision = ++_commandRevision;
    final reply = _issue<int>(method, revision, {
      'revision': revision,
      'expected': ?expected,
      if (autoRun) 'autoRun': true,
    });
    return (revision, reply);
  }

  ServiceClaim _taken(String method, {int? expected}) {
    final (revision, reply) = _claim(method, expected: expected);
    return (revision, reply.then((time) => time != null));
  }

  /// Since when the run to keep has run, in ms: 0 for one yet to start, null for none.
  (int revision, Future<int?> startedAt) restore({required bool autoRun}) =>
      _claim('restore', autoRun: autoRun);

  ServiceClaim take() => _taken('take');

  ServiceClaim claimStart() => _taken('claim');

  ServiceClaim stop() => _taken('stop');

  ServiceClaim rollback(int expected) => _taken('rollback', expected: expected);

  ServiceClaim pause(int expected) => _taken('pause', expected: expected);

  ServiceClaim resume(int expected) => _taken('resume', expected: expected);

  Future<void> start(int revision) =>
      methodChannel.invokeMethod<void>('start', {'revision': revision});

  Future<void> cancel(int revision) =>
      methodChannel.invokeMethod<void>('cancel', {'revision': revision});

  /// Starts the VPN tunnel on iOS, through the Runner's NetworkExtension plugin.
  Future<bool> startTunnel() async {
    final revision = ++_commandRevision;
    _lastFrameSeq = -1;
    final started =
        await methodChannel.invokeMethod<bool>('start', revision) ?? false;
    if (started) {
      startFramePolling();
    }
    return started;
  }

  /// Stops the VPN tunnel on iOS.
  Future<bool> stopTunnel() async {
    final revision = ++_commandRevision;
    final stopped =
        await methodChannel.invokeMethod<bool>('stop', revision) ?? false;
    _stopFramePolling();
    return stopped;
  }

  /// Starts the VPN tunnel when it is not running, stops it when it is.
  Future<bool> toggleTunnel() async {
    if (await isTunnelRunning()) {
      return stopTunnel();
    }
    return startTunnel();
  }

  Future<bool> isTunnelRunning() async {
    try {
      return await methodChannel.invokeMethod<bool>('isRunning') ?? false;
    } catch (_) {
      return false;
    }
  }

  /// The millisecond time the tunnel connected, or null when it is not running.
  Future<int?> tunnelStartedAt() async {
    if (!await isTunnelRunning()) {
      return null;
    }
    startFramePolling();
    try {
      final time = await methodChannel.invokeMethod<int>('getRunTime');
      return (time != null && time > 0) ? time : 0;
    } catch (_) {
      return 0;
    }
  }

  void startFramePolling() {
    if (_frameTimer != null || !system.isIOS) {
      return;
    }
    _frameTimer = Timer.periodic(const Duration(milliseconds: 100), (_) {
      drainServiceFrames();
    });
  }

  void _stopFramePolling() {
    _frameTimer?.cancel();
    _frameTimer = null;
  }

  /// Delivers the frames the PacketTunnel extension queued in the App Group while the app
  /// was in the background or busy. Called by the plugin's frame poller and here as well.
  Future<int> drainServiceFrames() async {
    if (!system.isIOS || _frameTimer == null) {
      return 0;
    }
    try {
      final frames = await methodChannel.invokeMethod<List<Object?>?>(
        'drainFrames',
        {'after': _lastFrameSeq},
      );
      if (frames == null || frames.isEmpty) {
        return 0;
      }
      for (final item in frames) {
        if (item is Map) {
          final seq = item['seq'];
          final data = item['data'];
          if (seq is int && data is Uint8List) {
            if (seq > _lastFrameSeq) {
              _lastFrameSeq = seq;
            }
            _receiveFrame(data);
          }
        }
      }
      return frames.length;
    } catch (_) {
      return 0;
    }
  }

  Future<String> init() async {
    return await methodChannel.invokeMethod<String>('init') ?? '';
  }

  Future<String> syncState(SharedState state) async {
    return await methodChannel.invokeMethod<String>(
          'syncState',
          json.encode(state),
        ) ??
        '';
  }

  Future<String> shutdown() async {
    _stopFramePolling();
    _lastFrameSeq = -1;
    return await methodChannel.invokeMethod<String>('shutdown') ?? '';
  }

  Future<void> setUsageRecording(bool on) {
    return methodChannel.invokeMethod<void>('setUsageRecording', on);
  }

  Future<void> collectUsage() =>
      methodChannel.invokeMethod<void>('collectUsage');

  Future<List<String>> listUsage() async =>
      await methodChannel.invokeListMethod<String>('listUsage') ?? const [];

  Future<String> readUsage(String file) async =>
      (await methodChannel.invokeMethod<String>('readUsage', file))!;

  Future<void> dropUsage(String file) {
    return methodChannel.invokeMethod<void>('dropUsage', file);
  }

  Future<void> clearUsage() => methodChannel.invokeMethod<void>('clearUsage');

  bool get hasListeners {
    return _listeners.isNotEmpty;
  }

  void addListener(ServiceListener listener) {
    _listeners.add(listener);
  }

  void removeListener(ServiceListener listener) {
    _listeners.remove(listener);
  }

  /// Tells the platform which session the engine owns, so that it ends with the engine.
  void _attachSession(int session) {
    _coreChannel?.invokeMethod<void>('session', session).catchError((
      Object error,
    ) {
      commonPrint.log(
        'Unable to report the Core session: $error',
        logLevel: LogLevel.debug,
      );
    });
  }
}

Service? get service => system.isAndroid || system.isIOS ? Service() : null;
