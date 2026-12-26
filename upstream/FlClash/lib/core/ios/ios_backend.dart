import 'dart:async';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/core/api/core_api.dart';
import 'package:fl_clash/core/api/core_client.dart';
import 'package:fl_clash/core/api/dto.dart';
import 'package:fl_clash/core/api/frame_channel.dart';
import 'package:fl_clash/core/api/mapping.dart';
import 'package:fl_clash/core/api/rpc_core_api.dart';
import 'package:fl_clash/core/backend.dart';
import 'package:fl_clash/core/desktop/model.dart';
import 'package:fl_clash/core/error_message.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/plugins/service.dart';
import 'package:fl_clash/providers/providers.dart';
import 'package:fl_clash/state.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;

/// The iOS Core backend.
///
/// The Core runs in two places, like on Android: in this process while the VPN tunnel is
/// down (so profiles, rules and delay tests still work), and inside the PacketTunnel
/// extension once the tunnel is up. Both are reached over the same JSON-RPC session: the
/// Runner's plugin routes each `send` to whichever Core is live, and the Core's replies and
/// events come back on the `service` channel's `event` call.
///
/// Lifecycle: [start] initializes the platform plugin (the in-app Core starts lazily) and
/// opens the session; [restart] asks the plugin to stop any tunnel and re-open the in-app
/// Core; [close] closes the session and stops the tunnel. The tunnel itself is started and
/// stopped through [Service] (`start`/`stop`) by the setup action.
class CoreIos extends CoreBackend {
  static CoreIos? _instance;

  final Service _service;

  @override
  final CoreApi api;

  final StreamController<String> _crashController =
      StreamController<String>.broadcast();
  late final StreamSubscription<ChannelEvent> _sessionEvents;
  StreamSubscription<List<LogEntry>>? _logFeed;
  bool _connected = false;
  Future<CoreLifecycleResult>? _closeOperation;
  Future<void> _lastOperation = Future<void>.value();
  int _lifecycleRevision = 0;
  final bool _closed = false;

  bool get _isClosed => _closeOperation != null;

  @visibleForTesting
  CoreIos.scoped(this._service, {CoreApi? api})
    : api = api ?? RpcCoreApi(CoreClient(_service.frames)) {
    _watchSession();
  }

  factory CoreIos() => _instance ??= CoreIos.scoped(Service());

  @override
  Stream<String> get crashes => _crashController.stream;

  void _watchSession() {
    _sessionEvents = _service.frames.events.listen((event) {
      if (event is ChannelDisconnected && _connected && !_closed) {
        commonPrint.log(
          'Core session lost (generation ${event.generation}): ${event.error}',
          logLevel: LogLevel.warning,
        );
        _crashController.add(
          coreSessionLostMessage(event.error, currentAppLocalizations),
        );
      }
    });
  }

  /// Runs one transition at a time, so a close waits for a start in flight to give back
  /// what it had already opened.
  Future<CoreLifecycleResult> _enqueue(
    Future<CoreLifecycleResult> Function(int revision) transition,
  ) {
    final revision = ++_lifecycleRevision;
    final result = _lastOperation.then((_) => transition(revision));
    _lastOperation = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  Future<CoreLifecycleResult> _requestRun(
    Future<CoreLifecycleResult> Function(int revision) transition,
  ) => _isClosed
      ? Future.error(StateError('Core lifecycle is closed'))
      : _enqueue(transition);

  @override
  Future<CoreLifecycleResult> start() => _requestRun(_start);

  Future<CoreLifecycleResult> _start(int revision) async {
    if (_connected) {
      return CoreLifecycleResult(
        revision: revision,
        outcome: CoreLifecycleOutcome.coalesced,
      );
    }
    if (_isClosed) {
      return _superseded(revision);
    }
    final timer = Stopwatch()..start();
    void elapsed(String stage) {
      commonPrint.log(
        'Core startup (iOS) $stage ${timer.elapsedMicroseconds} us',
      );
      timer.reset();
    }

    final String initializationError;
    try {
      initializationError = await _service.init();
    } finally {
      elapsed('service.init');
    }
    if (initializationError.isNotEmpty) {
      throw StateError(initializationError);
    }
    if (_isClosed) {
      return _superseded(revision);
    }
    try {
      _service.frames.connect();
    } finally {
      elapsed('frames.connect');
    }
    _connected = true;
    _logFeed = api.watchLogs().listen(
      (entries) {
        if (entries.isEmpty || _isClosed) return;
        globalState.container
            .read(logsProvider.notifier)
            .update((state) => state.appendAll(entries.map(logOf)));
      },
      onError: (Object error) => commonPrint.log(
        'Core log feed error: $error',
        logLevel: LogLevel.debug,
      ),
    );
    final String syncError;
    try {
      try {
        await globalState.container.read(vpnOptionsProvider.future);
      } finally {
        elapsed('vpnOptions');
      }
      try {
        syncError = await _service.syncState(
          globalState.container.read(sharedStateProvider),
        );
      } finally {
        elapsed('syncState');
      }
    } catch (_) {
      _disconnect();
      rethrow;
    }
    if (syncError.isNotEmpty) {
      _disconnect();
      throw StateError(syncError);
    }
    if (_isClosed) {
      return _superseded(revision);
    }
    return CoreLifecycleResult(
      revision: revision,
      outcome: CoreLifecycleOutcome.applied,
    );
  }

  void _disconnect() {
    _connected = false;
    unawaited(_logFeed?.cancel());
    _logFeed = null;
    _service.frames.disconnect();
  }

  CoreLifecycleResult _superseded(int revision) => CoreLifecycleResult(
    revision: revision,
    outcome: CoreLifecycleOutcome.superseded,
  );

  @override
  int get lifecycleRevision => _lifecycleRevision;

  /// Stops any tunnel and the in-app Core, then opens a fresh session on a new in-app Core.
  @override
  Future<CoreLifecycleResult> restart() => _requestRun((revision) async {
    await _stop(revision);
    await _service.shutdown();
    return _start(revision);
  });

  Future<CoreLifecycleResult> _stop(int revision) async {
    if (!_connected) {
      return CoreLifecycleResult(
        revision: revision,
        outcome: CoreLifecycleOutcome.coalesced,
      );
    }
    _disconnect();
    return CoreLifecycleResult(
      revision: revision,
      outcome: CoreLifecycleOutcome.applied,
    );
  }

  @override
  Future<CoreLifecycleResult> close() {
    return _closeOperation ??= _close();
  }

  Future<CoreLifecycleResult> _close() async {
    try {
      return await _enqueue(_stop);
    } finally {
      await _sessionEvents.cancel();
      await _crashController.close();
    }
  }

  Service get iosService => _service;
}

CoreIos? get coreIos => system.isIOS ? CoreIos() : null;
