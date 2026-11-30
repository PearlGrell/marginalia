import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/services.dart';
import 'package:flutter/material.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import '../theme/tokens.dart';

// Set at build time: flutter build apk --dart-define=RELAY_HOST=your-vm.ts.net
const _relayHost = String.fromEnvironment('RELAY_HOST', defaultValue: 'localhost:3001');
const _chunkSize = 32 * 1024; // 32 KB

enum PcSessionStatus { waiting, connected, transferring, ready, error }

extension PcSessionStatusLabel on PcSessionStatus {
  String get label => switch (this) {
    PcSessionStatus.waiting      => 'Waiting for PC…',
    PcSessionStatus.connected    => 'PC connected — sending book…',
    PcSessionStatus.transferring => 'Sending book to PC…',
    PcSessionStatus.ready        => 'Ready — reading on PC',
    PcSessionStatus.error        => 'PC reported an error',
  };
}

class PcSession {
  PcSession._({required this.token, required WebSocketChannel channel})
      : _channel = channel {
    _sub = channel.stream.listen(_onMessage, onError: _onError, onDone: _onDone);
  }

  final String token;
  final WebSocketChannel _channel;
  late final StreamSubscription _sub;

  final _statusController   = StreamController<PcSessionStatus>.broadcast();
  final _positionController = StreamController<String>.broadcast();
  final _clientJoined       = Completer<void>();

  PcSessionStatus _status = PcSessionStatus.waiting;
  String? _errorMessage;

  Stream<PcSessionStatus> get statusUpdates   => _statusController.stream;
  Stream<String>          get positionUpdates => _positionController.stream;
  PcSessionStatus         get status          => _status;
  String?                 get errorMessage    => _errorMessage;

  static String get _scheme => _relayHost.startsWith('localhost') ? 'ws' : 'wss';
  String get link => '${_scheme == 'ws' ? 'http' : 'https'}://$_relayHost/read/$token';

  static String _token() {
    final r = Random.secure();
    return List.generate(16, (_) => r.nextInt(256).toRadixString(16).padLeft(2, '0')).join();
  }

  static Future<PcSession> create() async {
    final token = _token();
    final uri   = Uri.parse('$_scheme://$_relayHost/ws?token=$token&role=host');
    final ch    = WebSocketChannel.connect(uri);
    await ch.ready;
    return PcSession._(token: token, channel: ch);
  }

  /// Connects as host for an existing token (phone scanned the PC's QR).
  static Future<PcSession> fromToken(String token) async {
    final uri = Uri.parse('$_scheme://$_relayHost/ws?token=$token&role=host');
    final ch  = WebSocketChannel.connect(uri);
    await ch.ready;
    return PcSession._(token: token, channel: ch);
  }

  void _onMessage(dynamic data) {
    if (data is! String) return;
    final msg = jsonDecode(data) as Map<String, dynamic>;
    switch (msg['type'] as String?) {
      case 'client_joined':
        if (!_clientJoined.isCompleted) _clientJoined.complete();
        _emit(PcSessionStatus.connected);
      case 'position':
        final cfi = msg['cfi'] as String?;
        if (cfi != null && !_positionController.isClosed) _positionController.add(cfi);
      case 'error':
        _errorMessage = msg['message'] as String?;
        _emit(PcSessionStatus.error);
      case 'client_left':
        _emit(PcSessionStatus.waiting);
    }
  }

  void _onError(Object _) => _emit(PcSessionStatus.error);
  void _onDone()          => _emit(PcSessionStatus.error);

  void _emit(PcSessionStatus s) {
    _status = s;
    if (!_statusController.isClosed) _statusController.add(s);
  }

  /// Waits for the PC to connect, then streams the EPUB to it.
  Future<void> transferBook({
    required File epubFile,
    required String bookTitle,
    String? coverBase64,
    String? currentLocator,
    void Function(double)? onProgress,
  }) async {
    await _clientJoined.future;

    _channel.sink.add(jsonEncode({
      'type': 'meta',
      'title': bookTitle,
      if (coverBase64 != null) 'cover': coverBase64,
      if (currentLocator != null) 'locator': currentLocator,
    }));

    _emit(PcSessionStatus.transferring);
    final bytes = await epubFile.readAsBytes();
    final total = max(1, (bytes.length / _chunkSize).ceil());

    for (var i = 0; i < total; i++) {
      final start = i * _chunkSize;
      final end   = min(start + _chunkSize, bytes.length);
      _channel.sink.add(jsonEncode({
        'type':  'chunk',
        'index': i,
        'total': total,
        'data':  base64Encode(bytes.sublist(start, end)),
      }));
      onProgress?.call((i + 1) / total);
      // Yield every 10 chunks so the UI can breathe.
      if (i % 10 == 9) await Future.delayed(Duration.zero);
    }

    _channel.sink.add(jsonEncode({'type': 'done'}));
    _emit(PcSessionStatus.ready);
  }

  /// Call on every page turn to keep the PC in sync.
  void sendPosition(String locatorJson, double percent) {
    if (_status == PcSessionStatus.ready || _status == PcSessionStatus.connected) {
      _channel.sink.add(jsonEncode({
        'type':    'position',
        'locator': locatorJson,
        'percent': percent,
      }));
    }
  }

  void close() {
    _sub.cancel();
    _channel.sink.close();
    if (!_statusController.isClosed)   _statusController.close();
    if (!_positionController.isClosed) _positionController.close();
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// Sheet shown when the user taps "PC"
// ─────────────────────────────────────────────────────────────────────────────

class PcSessionSheet extends StatefulWidget {
  const PcSessionSheet({super.key, required this.session});

  final PcSession session;

  @override
  State<PcSessionSheet> createState() => _PcSessionSheetState();
}

class _PcSessionSheetState extends State<PcSessionSheet> {
  late PcSessionStatus _status;
  StreamSubscription<PcSessionStatus>? _sub;

  @override
  void initState() {
    super.initState();
    _status = widget.session.status;
    _sub = widget.session.statusUpdates.listen((s) {
      if (mounted) setState(() => _status = s);
    });
  }

  @override
  void dispose() {
    _sub?.cancel();
    super.dispose();
  }

  String get _statusText {
    if (_status == PcSessionStatus.error) {
      final detail = widget.session.errorMessage;
      return detail != null ? 'Error: $detail' : _status.label;
    }
    return _status.label;
  }

  @override
  Widget build(BuildContext context) {
    final link = widget.session.link;
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(Space.xl, Space.xl, Space.xl, Space.lg),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              'Read on PC',
              style: Theme.of(context).textTheme.titleMedium,
            ),
            const SizedBox(height: Space.lg),
            Container(
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(Radii.md),
              ),
              padding: const EdgeInsets.all(Space.md),
              child: QrImageView(
                data: link,
                size: 180,
                version: QrVersions.auto,
                gapless: true,
              ),
            ),
            const SizedBox(height: Space.md),
            Text(
              _statusText,
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                color: Theme.of(context).colorScheme.primary,
              ),
            ),
            const SizedBox(height: Space.sm),
            GestureDetector(
              onTap: () async {
                await Clipboard.setData(ClipboardData(text: link));
                if (context.mounted) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(
                      content: Text('Link copied'),
                      duration: Duration(seconds: 2),
                    ),
                  );
                }
              },
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: Space.md,
                  vertical: Space.sm,
                ),
                decoration: BoxDecoration(
                  color: Theme.of(context).colorScheme.surfaceContainerHighest,
                  borderRadius: BorderRadius.circular(Radii.md),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Flexible(
                      child: Text(
                        link,
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          fontFamily: 'monospace',
                        ),
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    const SizedBox(width: Space.sm),
                    const Icon(Icons.copy_outlined, size: 15),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// Full-screen QR scanner — phone scans the QR shown at /<host>/scan
// Returns the token string when a valid Marginalia read URL is detected.
// ─────────────────────────────────────────────────────────────────────────────

class PcScannerSheet extends StatefulWidget {
  const PcScannerSheet({super.key});

  @override
  State<PcScannerSheet> createState() => _PcScannerSheetState();
}

class _PcScannerSheetState extends State<PcScannerSheet> {
  bool _done = false;

  void _onDetect(BarcodeCapture capture) {
    if (_done) return;
    for (final barcode in capture.barcodes) {
      final raw = barcode.rawValue;
      if (raw == null) continue;
      final uri = Uri.tryParse(raw);
      if (uri == null) continue;
      final segs = uri.pathSegments;
      final idx  = segs.indexOf('read');
      if (idx >= 0 && idx + 1 < segs.length && segs[idx + 1].isNotEmpty) {
        _done = true;
        Navigator.of(context).pop(segs[idx + 1]);
        return;
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final size   = MediaQuery.of(context).size;
    final finder = size.width * 0.72;

    return Scaffold(
      backgroundColor: Colors.black,
      body: Stack(
        fit: StackFit.expand,
        children: [
          // Camera
          MobileScanner(onDetect: _onDetect),

          // Dimmed overlay with a clear square cut-out
          _ScannerOverlay(finderSize: finder),

          // Top bar
          SafeArea(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
              child: Row(
                children: [
                  IconButton(
                    icon: const Icon(Icons.arrow_back, color: Colors.white),
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                  const Expanded(
                    child: Text(
                      'Scan PC QR',
                      style: TextStyle(
                        color: Colors.white,
                        fontSize: 17,
                        fontWeight: FontWeight.w600,
                      ),
                      textAlign: TextAlign.center,
                    ),
                  ),
                  const SizedBox(width: 48),
                ],
              ),
            ),
          ),

          // Bottom hint
          Align(
            alignment: Alignment.bottomCenter,
            child: SafeArea(
              child: Padding(
                padding: const EdgeInsets.only(bottom: 48),
                child: Text(
                  'Open $_relayHost/scan on your PC',
                  style: const TextStyle(
                    color: Colors.white70,
                    fontSize: 13,
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _ScannerOverlay extends StatelessWidget {
  const _ScannerOverlay({required this.finderSize});
  final double finderSize;

  @override
  Widget build(BuildContext context) {
    return CustomPaint(
      painter: _OverlayPainter(finderSize: finderSize),
    );
  }
}

class _OverlayPainter extends CustomPainter {
  const _OverlayPainter({required this.finderSize});
  final double finderSize;

  @override
  void paint(Canvas canvas, Size size) {
    final dim   = Paint()..color = const Color(0x99000000);
    final clear = Paint()..blendMode = BlendMode.clear;
    final corner = Paint()
      ..color = Colors.white
      ..style = PaintingStyle.stroke
      ..strokeWidth = 3
      ..strokeCap = StrokeCap.round;

    final cx = size.width / 2;
    final cy = size.height / 2;
    final half = finderSize / 2;
    final rect = Rect.fromCenter(center: Offset(cx, cy), width: finderSize, height: finderSize);
    final r = const Radius.circular(12);
    final rr = RRect.fromRectAndRadius(rect, r);

    // Dim everywhere
    canvas.saveLayer(Offset.zero & size, Paint());
    canvas.drawRect(Offset.zero & size, dim);
    canvas.drawRRect(rr, clear);
    canvas.restore();

    // Corner brackets
    const arm = 28.0;
    final corners = [
      Offset(cx - half, cy - half), // top-left
      Offset(cx + half, cy - half), // top-right
      Offset(cx - half, cy + half), // bottom-left
      Offset(cx + half, cy + half), // bottom-right
    ];
    final signs = [
      [1.0, 1.0], [-1.0, 1.0], [1.0, -1.0], [-1.0, -1.0],
    ];
    for (var i = 0; i < 4; i++) {
      final o = corners[i];
      final sx = signs[i][0];
      final sy = signs[i][1];
      canvas.drawLine(o, o + Offset(sx * arm, 0), corner);
      canvas.drawLine(o, o + Offset(0, sy * arm), corner);
    }
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}
