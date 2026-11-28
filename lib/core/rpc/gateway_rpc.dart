import 'dart:async';
import 'dart:convert';

import 'package:web_socket_channel/web_socket_channel.dart';

class GatewayRpc {
  int _seq = 0;
  final Map<int, Completer<dynamic>> _pending = {};
  WebSocketChannel? _ws;
  StreamSubscription<dynamic>? _subscription;
  final StreamController<Map<String, dynamic>> _events =
      StreamController.broadcast();
  bool _closed = false;

  Stream<Map<String, dynamic>> get events => _events.stream;

  bool get isConnected => _ws != null && !_closed;

  Future<void> connect(String url, List<String> subprotocols) async {
    if (_closed) throw StateError('GatewayRpc already disposed');

    // 清理旧连接，但保留事件流，供重连后继续使用。
    disconnect();

    final channel = WebSocketChannel.connect(
      Uri.parse(url),
      protocols: subprotocols,
    );
    _ws = channel;
    _subscription = channel.stream.listen(
      (data) {
        if (_closed) return;
        try {
          final decoded = jsonDecode(_decodeData(data));
          if (decoded is! Map) return;
          final frame = _stringKeyMap(decoded);
          final id = frame['id'];
          if (id is int) {
            final completer = _pending.remove(id);
            if (completer != null && !completer.isCompleted) {
              if (frame.containsKey('error')) {
                completer.completeError(frame['error']);
              } else {
                completer.complete(frame['result'] ?? {});
              }
            }
          } else if (frame['method'] != null) {
            _addEvent(frame);
          }
        } catch (e) {
          _addEvent({'method': '_rpc_error', 'error': e.toString()});
        }
      },
      onError: (Object e) {
        _addEvent({'method': '_rpc_error', 'error': e.toString()});
      },
      onDone: () {
        if (identical(_ws, channel)) {
          _ws = null;
          _subscription = null;
        }
        _addEvent({'method': '_disconnected'});
      },
      cancelOnError: false,
    );
  }

  Future<dynamic> rpc(String method, {Map<String, dynamic>? params}) async {
    final ws = _ws;
    if (ws == null || _closed) throw StateError('Not connected');

    _seq++;
    final id = _seq;
    final completer = Completer<dynamic>();
    _pending[id] = completer;
    final frame = {
      'jsonrpc': '2.0',
      'id': id,
      'method': method,
      'params': params ?? {},
    };
    try {
      ws.sink.add(jsonEncode(frame));
    } catch (e) {
      _pending.remove(id);
      rethrow;
    }
    return completer.future;
  }

  /// 关闭当前 socket，但不关闭事件流，可用于重连。
  void disconnect() {
    _subscription?.cancel();
    _subscription = null;
    final ws = _ws;
    _ws = null;

    try {
      ws?.sink.close();
    } catch (_) {
      // 忽略关闭时的异常。
    }

    for (final completer in _pending.values) {
      if (!completer.isCompleted) {
        completer.completeError(StateError('Connection closed'));
      }
    }
    _pending.clear();
  }

  void dispose() {
    if (_closed) return;
    _closed = true;
    disconnect();
    _events.close();
  }

  void _addEvent(Map<String, dynamic> frame) {
    if (!_closed && !_events.isClosed) _events.add(frame);
  }

  static String _decodeData(dynamic data) {
    if (data is String) return data;
    if (data is List<int>) return String.fromCharCodes(data);
    return data.toString();
  }

  static Map<String, dynamic> _stringKeyMap(Object? value) {
    if (value is! Map) return <String, dynamic>{};
    return value.map(
      (key, dynamicValue) => MapEntry<String, dynamic>(
        key.toString(),
        dynamicValue,
      ),
    );
  }
}
