// Dart entry point convention: every Flutter app starts here.
import 'dart:async'; // for StreamSubscription, Timer
import 'dart:convert'; // jsonEncode / jsonDecode

import 'package:flutter/material.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

void main() {
  runApp(const WhiteboardApp());
}

class WhiteboardApp extends StatelessWidget {
  const WhiteboardApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Shared Whiteboard',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(seedColor: Colors.deepPurple),
        useMaterial3: true,
      ),
      home: const WhiteboardScreen(),
    );
  }
}

// -----------------------------------------------------------------------------
// DATA MODEL
// -----------------------------------------------------------------------------

class DrawPoint {
  final double x;
  final double y;
  final String action; // "down" | "move" | "up"
  final int? clientId; // nullable: Dart's null-safety (the `?`) mirrors Kotlin's

  DrawPoint({
    required this.x,
    required this.y,
    required this.action,
    this.clientId,
  });

  factory DrawPoint.fromJson(Map<String, dynamic> json) {
    return DrawPoint(
      x: (json['x'] as num).toDouble(),
      y: (json['y'] as num).toDouble(),
      action: json['action'] as String,
      clientId: json['clientId'] as int?,
    );
  }

  Map<String, dynamic> toJson() => {
        'x': x,
        'y': y,
        'action': action,
        if (clientId != null) 'clientId': clientId,
      };
}

class Stroke {
  final List<Offset> points = [];
  final Color color;
  Stroke(this.color);
}

// Connection lifecycle states, surfaced directly in the UI so the person
// always knows whether their strokes are actually reaching anyone.
enum ConnectionStatus { connecting, connected, reconnecting, offline }

// -----------------------------------------------------------------------------
// STATE MANAGEMENT — ChangeNotifier (no third-party package needed)
// -----------------------------------------------------------------------------
class WhiteboardModel extends ChangeNotifier {
  // IMPORTANT: replace with your machine's LAN IP when testing on a real
  // device (e.g. ws://192.168.1.20:8080/draw). 10.0.2.2 is the Android
  // emulator's alias for the host machine's localhost.
  static const String _wsUrl = 'ws://10.0.2.2:8080/draw';

  // Reconnect backoff schedule: starts fast, caps out so we're not hammering
  // a server that's genuinely down for a while.
  static const List<Duration> _backoffSchedule = [
    Duration(seconds: 1),
    Duration(seconds: 2),
    Duration(seconds: 4),
    Duration(seconds: 8),
    Duration(seconds: 15), // cap — repeats from here on
  ];

  WebSocketChannel? _channel;
  StreamSubscription? _subscription;
  Timer? _reconnectTimer;
  int _reconnectAttempt = 0;

  // Guards against calling notifyListeners()/setting state after this model
  // has been disposed — a common source of "used after dispose" crashes when
  // an async callback (like a reconnect timer) fires after the screen closes.
  bool _disposed = false;

  final List<Stroke> myStrokes = [];
  final Map<int, List<Stroke>> remoteStrokesByClient = {};
  final Map<int, Color> _colorForClient = {};

  ConnectionStatus status = ConnectionStatus.connecting;

  WhiteboardModel() {
    _connect();
  }

  void _safeNotify() {
    if (!_disposed) notifyListeners();
  }

  void _connect() {
    status = _reconnectAttempt == 0
        ? ConnectionStatus.connecting
        : ConnectionStatus.reconnecting;
    _safeNotify();

    try {
      _channel = WebSocketChannel.connect(Uri.parse(_wsUrl));
    } catch (e) {
      // Uri.parse or connect() can throw synchronously on a malformed URL;
      // treat that the same as an async connection failure.
      _handleDisconnect();
      return;
    }

    _subscription = _channel!.stream.listen(
      (event) {
        // A message arrived, so the socket is unambiguously alive — reset
        // backoff so a brief blip doesn't leave us waiting 15s next time.
        _reconnectAttempt = 0;
        if (status != ConnectionStatus.connected) {
          status = ConnectionStatus.connected;
          _safeNotify();
        }
        final Map<String, dynamic> decoded = jsonDecode(event as String);
        final point = DrawPoint.fromJson(decoded);
        _handleRemotePoint(point);
      },
      onError: (_) => _handleDisconnect(),
      onDone: () => _handleDisconnect(),
      cancelOnError: true,
    );

    // The stream won't emit anything until the first message arrives, so we
    // optimistically mark ourselves connected once the handshake resolves.
    // WebSocketChannel's `ready` future completes when the connection opens.
    _channel!.ready.then((_) {
      if (_disposed) return;
      _reconnectAttempt = 0;
      status = ConnectionStatus.connected;
      _safeNotify();
    }).catchError((_) {
      _handleDisconnect();
    });
  }

  void _handleDisconnect() {
    if (_disposed) return;
    _subscription?.cancel();
    _subscription = null;

    status = ConnectionStatus.reconnecting;
    _safeNotify();

    final delayIndex = _reconnectAttempt.clamp(0, _backoffSchedule.length - 1);
    final delay = _backoffSchedule[delayIndex];
    _reconnectAttempt++;

    _reconnectTimer?.cancel();
    _reconnectTimer = Timer(delay, () {
      if (!_disposed) _connect();
    });
  }

  // Lets the UI offer an immediate "Retry now" button instead of waiting
  // out the backoff timer.
  void retryNow() {
    _reconnectTimer?.cancel();
    _reconnectAttempt = 0;
    _connect();
  }

  Color _colorFor(int clientId) {
    return _colorForClient.putIfAbsent(
      clientId,
      () => Colors.primaries[clientId % Colors.primaries.length],
    );
  }

  void _handleRemotePoint(DrawPoint point) {
    if (point.clientId == null) return;
    final id = point.clientId!;
    final strokes = remoteStrokesByClient.putIfAbsent(id, () => []);

    switch (point.action) {
      case 'down':
        strokes.add(Stroke(_colorFor(id)));
        break;
      case 'move':
        if (strokes.isNotEmpty) {
          strokes.last.points.add(Offset(point.x, point.y));
        }
        break;
      case 'up':
        break;
    }
    _safeNotify();
  }

  void addLocalPoint(Offset offset, String action) {
    switch (action) {
      case 'down':
        myStrokes.add(Stroke(Colors.black));
        break;
      case 'move':
        if (myStrokes.isNotEmpty) {
          myStrokes.last.points.add(offset);
        }
        break;
    }
    _safeNotify();

    // Only attempt to send if we believe we're actually connected — avoids
    // throwing on every single drag frame while offline, which would just
    // spam the error log for no benefit (the point is already lost locally
    // once drawn, since this demo doesn't queue/replay offline strokes).
    if (status == ConnectionStatus.connected) {
      final point = DrawPoint(x: offset.dx, y: offset.dy, action: action);
      try {
        _channel?.sink.add(jsonEncode(point.toJson()));
      } catch (_) {
        // Sink write failed — the onError/onDone listener will handle
        // triggering reconnect; nothing further to do here.
      }
    }
  }

  void clearBoard() {
    myStrokes.clear();
    remoteStrokesByClient.clear();
    _safeNotify();
  }

  @override
  void dispose() {
    _disposed = true;
    _reconnectTimer?.cancel();
    _subscription?.cancel();
    _channel?.sink.close();
    super.dispose();
  }
}

// -----------------------------------------------------------------------------
// CUSTOM PAINTER — draws all strokes onto a Canvas
// -----------------------------------------------------------------------------
class WhiteboardPainter extends CustomPainter {
  final List<Stroke> myStrokes;
  final Map<int, List<Stroke>> remoteStrokes;

  WhiteboardPainter({required this.myStrokes, required this.remoteStrokes});

  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawRect(
      Rect.fromLTWH(0, 0, size.width, size.height),
      Paint()..color = Colors.white,
    );

    _paintStrokeList(canvas, myStrokes);
    for (final strokes in remoteStrokes.values) {
      _paintStrokeList(canvas, strokes);
    }
  }

  void _paintStrokeList(Canvas canvas, List<Stroke> strokes) {
    for (final stroke in strokes) {
      final paint = Paint()
        ..color = stroke.color
        ..strokeWidth = 4.0
        ..strokeCap = StrokeCap.round
        ..style = PaintingStyle.stroke;

      for (int i = 0; i < stroke.points.length - 1; i++) {
        canvas.drawLine(stroke.points[i], stroke.points[i + 1], paint);
      }
      if (stroke.points.length == 1) {
        canvas.drawCircle(stroke.points.first, 2.0, paint..style = PaintingStyle.fill);
      }
    }
  }

  @override
  bool shouldRepaint(covariant WhiteboardPainter oldDelegate) => true;
}

// -----------------------------------------------------------------------------
// UI SCREEN
// -----------------------------------------------------------------------------
class WhiteboardScreen extends StatefulWidget {
  const WhiteboardScreen({super.key});

  @override
  State<WhiteboardScreen> createState() => _WhiteboardScreenState();
}

class _WhiteboardScreenState extends State<WhiteboardScreen> {
  late final WhiteboardModel _model;

  @override
  void initState() {
    super.initState();
    _model = WhiteboardModel();
  }

  @override
  void dispose() {
    _model.dispose();
    super.dispose();
  }

  String _statusLabel(ConnectionStatus s) {
    switch (s) {
      case ConnectionStatus.connected:
        return 'Connected';
      case ConnectionStatus.connecting:
        return 'Connecting…';
      case ConnectionStatus.reconnecting:
        return 'Reconnecting…';
      case ConnectionStatus.offline:
        return 'Offline';
    }
  }

  Color _statusColor(ConnectionStatus s) {
    switch (s) {
      case ConnectionStatus.connected:
        return Colors.green;
      case ConnectionStatus.connecting:
      case ConnectionStatus.reconnecting:
        return Colors.orange;
      case ConnectionStatus.offline:
        return Colors.red;
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Shared Whiteboard'),
        actions: [
          ListenableBuilder(
            listenable: _model,
            builder: (context, _) {
              final isTroubled = _model.status == ConnectionStatus.reconnecting;
              return Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8),
                child: Row(
                  children: [
                    Icon(Icons.circle, size: 12, color: _statusColor(_model.status)),
                    const SizedBox(width: 6),
                    Text(_statusLabel(_model.status)),
                    // Only show a manual retry button when we're actively
                    // stuck reconnecting — no point showing it while already
                    // connected or on the very first connect attempt.
                    if (isTroubled)
                      IconButton(
                        icon: const Icon(Icons.refresh, size: 20),
                        tooltip: 'Retry now',
                        onPressed: _model.retryNow,
                      ),
                  ],
                ),
              );
            },
          ),
          IconButton(
            icon: const Icon(Icons.delete_outline),
            tooltip: 'Clear my strokes',
            onPressed: _model.clearBoard,
          ),
        ],
      ),
      body: LayoutBuilder(
        builder: (context, constraints) {
          return GestureDetector(
            onPanDown: (details) {
              _model.addLocalPoint(details.localPosition, 'down');
            },
            onPanUpdate: (details) {
              _model.addLocalPoint(details.localPosition, 'move');
            },
            onPanEnd: (_) {
              final last = _model.myStrokes.isNotEmpty && _model.myStrokes.last.points.isNotEmpty
                  ? _model.myStrokes.last.points.last
                  : Offset.zero;
              _model.addLocalPoint(last, 'up');
            },
            child: ListenableBuilder(
              listenable: _model,
              builder: (context, _) {
                return CustomPaint(
                  size: Size(constraints.maxWidth, constraints.maxHeight),
                  painter: WhiteboardPainter(
                    myStrokes: _model.myStrokes,
                    remoteStrokes: _model.remoteStrokesByClient,
                  ),
                );
              },
            ),
          );
        },
      ),
    );
  }
}
