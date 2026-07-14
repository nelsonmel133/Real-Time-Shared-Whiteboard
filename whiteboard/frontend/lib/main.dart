// Dart entry point convention: every Flutter app starts here.
import 'dart:async'; // for StreamSubscription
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

// A plain Dart class representing one point in a stroke. We keep it simple —
// no code-gen packages (json_serializable) needed for this small shape.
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

  // Factory constructors are Dart's idiomatic way to build an object from
  // a different input shape (here, a decoded JSON Map).
  factory DrawPoint.fromJson(Map<String, dynamic> json) {
    return DrawPoint(
      x: (json['x'] as num).toDouble(), // JSON numbers decode as num; cast explicitly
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

// A single continuous stroke: a list of offsets plus the color assigned
// to whichever client drew it (so remote strokes look visually distinct).
class Stroke {
  final List<Offset> points = [];
  final Color color;
  Stroke(this.color);
}

// -----------------------------------------------------------------------------
// STATE MANAGEMENT — ChangeNotifier (no third-party package needed)
// -----------------------------------------------------------------------------
// ChangeNotifier is part of Flutter's foundation library. It implements the
// Observer pattern: widgets call `notifyListeners()` to trigger a rebuild in
// any listening `AnimatedBuilder` / `ListenableBuilder`. This is the same
// primitive that packages like Provider wrap — here we use it directly.
class WhiteboardModel extends ChangeNotifier {
  // IMPORTANT: replace with your machine's LAN IP when testing on a real
  // device (e.g. ws://192.168.1.20:8080/draw). 10.0.2.2 is the Android
  // emulator's alias for the host machine's localhost.
  static const String _wsUrl = 'ws://10.0.2.2:8080/draw';

  late final WebSocketChannel _channel;
  StreamSubscription? _subscription;

  // Local strokes (drawn by THIS user).
  final List<Stroke> myStrokes = [];
  // Remote strokes keyed by clientId, so each remote user's line stays
  // separate even if two people draw at the same time.
  final Map<int, List<Stroke>> remoteStrokesByClient = {};

  final Map<int, Color> _colorForClient = {};
  bool isConnected = false;

  WhiteboardModel() {
    _connect();
  }

  void _connect() {
    // WebSocketChannel.connect() returns immediately; the actual TCP/WS
    // handshake happens asynchronously under the hood.
    _channel = WebSocketChannel.connect(Uri.parse(_wsUrl));
    isConnected = true;

    // `_channel.stream` is a Dart Stream<dynamic> — the async sequence of
    // incoming WebSocket frames. We `listen` to react to each event,
    // which is Dart's equivalent of Kotlin's Flow.collect {}.
    _subscription = _channel.stream.listen(
      (event) {
        final Map<String, dynamic> decoded = jsonDecode(event as String);
        final point = DrawPoint.fromJson(decoded);
        _handleRemotePoint(point);
      },
      onError: (error) {
        isConnected = false;
        notifyListeners();
      },
      onDone: () {
        isConnected = false;
        notifyListeners();
      },
    );
  }

  Color _colorFor(int clientId) {
    // Deterministically assign each remote client a distinct color.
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
        // stroke finished; nothing extra to do, next 'down' starts a new one
        break;
    }
    notifyListeners(); // triggers a repaint of the CustomPainter
  }

  // Called locally when the user drags a finger/mouse across the canvas.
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
    notifyListeners();

    // Immediately push this point to the server over the WebSocket sink.
    final point = DrawPoint(x: offset.dx, y: offset.dy, action: action);
    _channel.sink.add(jsonEncode(point.toJson()));
  }

  void clearBoard() {
    myStrokes.clear();
    remoteStrokesByClient.clear();
    notifyListeners();
  }

  // dispose() is called when the model is destroyed — always cancel
  // subscriptions and close sinks to avoid leaking the socket connection.
  @override
  void dispose() {
    _subscription?.cancel();
    _channel.sink.close();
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
    // Draw a white background so exported/rendered image has a solid base.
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

      // Connect consecutive points with line segments to form a smooth stroke.
      for (int i = 0; i < stroke.points.length - 1; i++) {
        canvas.drawLine(stroke.points[i], stroke.points[i + 1], paint);
      }
      // Draw a dot for single-point taps (down immediately followed by up).
      if (stroke.points.length == 1) {
        canvas.drawCircle(stroke.points.first, 2.0, paint..style = PaintingStyle.fill);
      }
    }
  }

  // shouldRepaint is called every frame candidate; returning true keeps this
  // simple demo always repainting when the model notifies listeners (which
  // is already gated by ListenableBuilder, so this is safe/cheap enough here).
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
  // The model lives in State so it survives rebuilds but is disposed
  // correctly when the screen is removed from the widget tree.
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

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Shared Whiteboard'),
        actions: [
          // ListenableBuilder rebuilds only this small widget when the
          // model calls notifyListeners() — showing live connection status.
          ListenableBuilder(
            listenable: _model,
            builder: (context, _) => Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              child: Row(
                children: [
                  Icon(
                    Icons.circle,
                    size: 12,
                    color: _model.isConnected ? Colors.green : Colors.red,
                  ),
                  const SizedBox(width: 6),
                  Text(_model.isConnected ? 'Connected' : 'Offline'),
                ],
              ),
            ),
          ),
          IconButton(
            icon: const Icon(Icons.delete_outline),
            tooltip: 'Clear my strokes',
            onPressed: _model.clearBoard,
          ),
        ],
      ),
      // LayoutBuilder gives us responsive constraints so the canvas fills
      // whatever space is available on phone, tablet, or desktop widths.
      body: LayoutBuilder(
        builder: (context, constraints) {
          return GestureDetector(
            // onPanDown/Update/End cover the full drag lifecycle — mapped
            // directly onto our "down"/"move"/"up" action strings.
            onPanDown: (details) {
              _model.addLocalPoint(details.localPosition, 'down');
            },
            onPanUpdate: (details) {
              _model.addLocalPoint(details.localPosition, 'move');
            },
            onPanEnd: (_) {
              // Send a synthetic "up" using the last known point so the
              // server (and other clients) know the stroke ended.
              final last = _model.myStrokes.isNotEmpty && _model.myStrokes.last.points.isNotEmpty
                  ? _model.myStrokes.last.points.last
                  : Offset.zero;
              _model.addLocalPoint(last, 'up');
            },
            // ListenableBuilder here rebuilds ONLY the CustomPaint whenever
            // the model changes — this is our lightweight state management,
            // avoiding a full-screen setState() on every draw event.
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
