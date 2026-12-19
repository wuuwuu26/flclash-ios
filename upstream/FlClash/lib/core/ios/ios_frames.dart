import 'dart:async';

import 'package:fl_clash/core/api/frame_channel.dart';
import 'package:flutter/services.dart';

/// The frames of the Core's JSON-RPC session on iOS.
///
/// Outbound frames go over the `core` method channel (`send`), which the Runner's
/// plugin hands to the in-app Core while the tunnel is down or to the PacketTunnel
/// extension (through `sendProviderMessage`) once it is up. Inbound frames (replies
/// and pushed `$/event` notifications) arrive on the `service` channel as `event`
/// calls and are handed to [receive].
final class IosFrameChannel implements SessionFrameChannel {
  final MethodChannel _coreChannel;
  final StreamController<Uint8List> _frames =
      StreamController<Uint8List>.broadcast();
  final StreamController<ChannelEvent> _events =
      StreamController<ChannelEvent>.broadcast();
  int _generation = 0;
  bool _connected = false;

  IosFrameChannel(this._coreChannel);

  @override
  Stream<Uint8List> get frames => _frames.stream;

  @override
  Stream<ChannelEvent> get events => _events.stream;

  @override
  int? get generation => _connected ? _generation : null;

  void receive(Uint8List frame) {
    if (_frames.isClosed) {
      return;
    }
    _frames.add(frame);
  }

  @override
  void connect() {
    if (_connected) {
      return;
    }
    _connected = true;
    _events.add(ChannelConnected(++_generation));
  }

  @override
  void disconnect([Object? error]) {
    if (!_connected) {
      return;
    }
    _connected = false;
    _events.add(ChannelDisconnected(_generation, error: error));
  }

  @override
  Future<int> waitUntilConnected(Duration timeout) {
    if (_connected) {
      return Future.value(_generation);
    }
    return events
        .firstWhere((event) => event is ChannelConnected)
        .then((event) => (event as ChannelConnected).generation)
        .timeout(timeout);
  }

  @override
  void send(List<int> frame) {
    final data = frame is Uint8List ? frame : Uint8List.fromList(frame);
    unawaited(
      _coreChannel.invokeMethod<void>('send', data).catchError((Object error) {
        disconnect(error);
      }),
    );
  }

  @override
  Future<void> close() async {
    disconnect();
    await _frames.close();
    await _events.close();
  }
}

SessionFrameChannel createIosFrames(
  MethodChannel coreChannel, {
  void Function(int session)? onSession,
}) {
  return IosFrameChannel(coreChannel);
}
