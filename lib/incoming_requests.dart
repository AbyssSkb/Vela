import 'dart:async';

import 'src/rust/api/node.dart';

typedef IncomingHandler = Future<void> Function(
  VelaNode source,
  IncomingRequest request,
  IncomingRequestInfo info,
);

/// One bridge reader per UI attachment. Pairing is interactive; file offers are
/// bounded and serial so two prompts never compete for a receive slot.
class IncomingRequests {
  IncomingRequests({
    required this.source,
    required this.current,
    required this.canReceive,
    required this.onPair,
    required this.onTransfer,
    required this.onPending,
    required this.onFailure,
  });

  final VelaNode source;
  final bool Function() current;
  final Future<bool> Function() canReceive;
  final IncomingHandler onPair, onTransfer;
  final void Function(int delta) onPending;
  final Future<void> Function(Object error) onFailure;
  Future<void>? _reader;
  bool _paused = false;
  IncomingRequest? _held;

  void start() {
    if (_paused) source.pauseObservers(paused: false);
    _paused = false;
    _reader = _read();
  }

  /// The channel can already have delivered a handle when pauseObservers runs.
  /// In that case keep the UI owner and replay that exact handle, not a retry.
  Future<bool> pause() async {
    _paused = true;
    source.pauseObservers(paused: true);
    await _reader;
    return _held == null;
  }

  Future<void> _read() async {
    final offers =
        StreamController<({IncomingRequest offer, IncomingRequestInfo info})>();
    var queued = 0;
    final drain = offers.stream.asyncMap((request) async {
      queued--;
      try {
        if (current()) await onTransfer(source, request.offer, request.info);
      } finally {
        onPending(-1);
      }
    }).drain<void>();
    try {
      while (!_paused && current()) {
        final offer = _held ?? await source.nextRequest();
        _held = null;
        final allowed = !_paused && current() && await canReceive();
        if (_paused) {
          _held = offer;
          break;
        }
        if (!allowed || !current()) {
          unawaited(offer.defer());
          continue;
        }
        final info = offer.info();
        if (info.pairing != null) {
          unawaited(onPair(source, offer, info));
        } else if (queued < 16) {
          queued++;
          onPending(1);
          offers.add((offer: offer, info: info));
        } else {
          unawaited(offer.defer());
        }
      }
    } catch (error) {
      if (!_paused && current()) await onFailure(error);
    } finally {
      await offers.close();
      await drain;
    }
  }
}
