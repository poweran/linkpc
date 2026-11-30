import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import '../models/vpn_state.dart';
import 'vpn_service.dart';

class PingResult {
  /// Downstream (входящий) сетевой RTT и джиттер
  final int downLatencyMs;
  final int downJitterMs;

  /// Upstream (исходящий) сетевой RTT и джиттер
  final int upLatencyMs;
  final int upJitterMs;

  /// Обратная совместимость с компонентами, ожидающими latencyMs / jitterMs
  int get latencyMs => downLatencyMs;
  int get jitterMs => downJitterMs;

  const PingResult({
    required this.downLatencyMs,
    required this.downJitterMs,
    required this.upLatencyMs,
    required this.upJitterMs,
  });

  static const PingResult zero = PingResult(
    downLatencyMs: 0,
    downJitterMs: 0,
    upLatencyMs: 0,
    upJitterMs: 0,
  );

  @override
  String toString() =>
      'PingResult(down: ${downLatencyMs}ms/jitter:${downJitterMs}ms, up: ${upLatencyMs}ms/jitter:${upJitterMs}ms)';
}

/// Высокоточный движок сетевых замеров по методологии speed.cloudflare.com:
/// 1. Входящий канал (Downstream): 0-byte GET на https://speed.cloudflare.com/__down?bytes=0
/// 2. Исходящий канал (Upstream): 0-byte POST на https://speed.cloudflare.com/__up
/// 3. Постоянное HTTP/1.1 Keep-Alive соединение для изоляции чистого сетевого RTT без handshake.
/// 4. Извлечение серверного времени исполнения через заголовок Server-Timing.
/// 5. Расчет задержки (медиана) и джиттера (RFC 3550) для обоих направлений трафика.
class PingService {
  static const String _cfSpeedHost = 'speed.cloudflare.com';
  static const String _cfSpeedDownPath = '/__down?bytes=0';
  static const String _cfSpeedUpPath = '/__up';
  static const String _cfGen204Host = 'cp.cloudflare.com';
  static const String _cfGen204Path = '/generate_204';

  static const String _proxyHost = '127.0.0.1';
  static const int _proxyPort = 2080;

  static const Duration _idleTimeout = Duration(seconds: 15);
  static const Duration _connectTimeout = Duration(milliseconds: 5000);
  static const Duration _probeTimeout = Duration(milliseconds: 2500);

  static const String _userAgent =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36';

  static PingResult? lastResult;

  static _PersistentHttpsTunnel? _mainTunnel;
  static _PersistentHttpsTunnel? _fallbackTunnel;
  static int _activeSessionId = 0;
  static bool _isStopped = false;

  /// Принудительно останавливает любые сетевые замеры и немедленно разрывает TCP/TLS сокеты
  static void stopAndClose() {
    _isStopped = true;
    _activeSessionId++;
    _mainTunnel?.close();
    _mainTunnel = null;
    _fallbackTunnel?.close();
    _fallbackTunnel = null;
  }

  /// Сброс соединений при переключении состояния VPN
  static void resetClient() {
    stopAndClose();
    _isStopped = false;
  }

  static Future<_PersistentHttpsTunnel?> _acquireTunnel({
    required String host,
    required bool isMain,
    required int sessionId,
  }) async {
    final useProxy = VpnService.status.isConnected;
    final existing = isMain ? _mainTunnel : _fallbackTunnel;

    if (existing != null &&
        existing.isUsable(useProxy: useProxy, idleTimeout: _idleTimeout)) {
      return existing;
    }

    existing?.close();
    if (isMain) {
      _mainTunnel = null;
    } else {
      _fallbackTunnel = null;
    }

    if (_isStopped || _activeSessionId != sessionId) return null;

    final tunnel = await _PersistentHttpsTunnel.connect(
      host: host,
      useProxy: useProxy,
      proxyHost: _proxyHost,
      proxyPort: _proxyPort,
      timeout: _connectTimeout,
    );

    if (_isStopped || _activeSessionId != sessionId) {
      tunnel?.close();
      return null;
    }

    if (tunnel != null) {
      if (isMain) {
        _mainTunnel = tunnel;
      } else {
        _fallbackTunnel = tunnel;
      }
    }
    return tunnel;
  }

  static void _discardTunnel({required bool isMain}) {
    if (isMain) {
      _mainTunnel?.close();
      _mainTunnel = null;
    } else {
      _fallbackTunnel?.close();
      _fallbackTunnel = null;
    }
  }

  /// Замер входящей и исходящей задержки и джиттера по алгоритму speed.cloudflare.com
  static Future<PingResult?> measureLatencyAndJitter({int probeCount = 3}) async {
    _isStopped = false;
    final sessionId = ++_activeSessionId;
    final downSamples = <double>[];
    final upSamples = <double>[];

    final tunnel = await _acquireTunnel(
      host: _cfSpeedHost,
      isMain: true,
      sessionId: sessionId,
    );
    if (_isStopped || _activeSessionId != sessionId) return null;

    if (tunnel != null) {
      // Прогрев нужен на новом соединении, чтобы исключить cold-start туннеля и edge
      if (!tunnel.isWarmedUp) {
        final ok = await _runWarmup(
          tunnel,
          method: 'GET',
          path: _cfSpeedDownPath,
          isMain: true,
        );
        if (_isStopped || _activeSessionId != sessionId) return null;
        if (ok) {
          tunnel.isWarmedUp = true;
        }
      }

      // --- 1. Downstream (Входящий канал: 0-byte GET) ---
      for (int i = 0; i < probeCount; i++) {
        if (_isStopped || _activeSessionId != sessionId) return null;
        final activeTunnel = await _acquireTunnel(
          host: _cfSpeedHost,
          isMain: true,
          sessionId: sessionId,
        );
        if (activeTunnel == null || _isStopped || _activeSessionId != sessionId) {
          break;
        }
        final rtt = await _singleProbe(
          activeTunnel,
          method: 'GET',
          path: _cfSpeedDownPath,
          isMain: true,
        );
        if (_isStopped || _activeSessionId != sessionId) return null;
        if (rtt != null && rtt > 0) {
          downSamples.add(rtt);
        }
        if (i < probeCount - 1) {
          await Future.delayed(const Duration(milliseconds: 20));
        }
      }

      // --- 2. Upstream (Исходящий канал: 0-byte POST) ---
      for (int i = 0; i < probeCount; i++) {
        if (_isStopped || _activeSessionId != sessionId) return null;
        final activeTunnel = await _acquireTunnel(
          host: _cfSpeedHost,
          isMain: true,
          sessionId: sessionId,
        );
        if (activeTunnel == null || _isStopped || _activeSessionId != sessionId) {
          break;
        }
        final rtt = await _singleProbe(
          activeTunnel,
          method: 'POST',
          path: _cfSpeedUpPath,
          isMain: true,
        );
        if (_isStopped || _activeSessionId != sessionId) return null;
        if (rtt != null && rtt > 0) {
          upSamples.add(rtt);
        }
        if (i < probeCount - 1) {
          await Future.delayed(const Duration(milliseconds: 20));
        }
      }
    }

    // Fallback на cp.cloudflare.com, если основной хост заблокирован
    if (_isStopped || _activeSessionId != sessionId) return null;
    if (downSamples.isEmpty && upSamples.isEmpty) {
      final fallbackSamples = await _fallbackProbes(sessionId);
      if (_isStopped || _activeSessionId != sessionId) return null;
      downSamples.addAll(fallbackSamples);
    }

    if (_isStopped || _activeSessionId != sessionId) return null;
    if (downSamples.isEmpty && upSamples.isEmpty) {
      return null;
    }

    // Взаимный fallback, если одно из направлений было временно недоступно
    final effectiveDown = downSamples.isNotEmpty ? downSamples : upSamples;
    final effectiveUp = upSamples.isNotEmpty ? upSamples : effectiveDown;

    int calcLatency(List<double> samples) {
      if (samples.isEmpty) return 0;
      final sorted = List<double>.from(samples)..sort();
      final median = sorted[sorted.length ~/ 2];
      return max(1, median.round());
    }

    int calcJitter(List<double> samples) {
      if (samples.length <= 1) return 0;
      double sumDiff = 0.0;
      for (int i = 1; i < samples.length; i++) {
        sumDiff += (samples[i] - samples[i - 1]).abs();
      }
      final avg = sumDiff / (samples.length - 1);
      // Если есть микро-разброс задержки (0.05-1.0 мс), отображаем 1 мс
      if (avg > 0.05 && avg < 1.0) {
        return 1;
      }
      return max(0, avg.round());
    }

    final res = PingResult(
      downLatencyMs: calcLatency(effectiveDown),
      downJitterMs: calcJitter(effectiveDown),
      upLatencyMs: calcLatency(effectiveUp),
      upJitterMs: calcJitter(effectiveUp),
    );
    lastResult = res;
    return res;
  }

  /// Быстрый одиночный замер для обратной совместимости
  static Future<int> checkLatency() async {
    final res = await measureLatencyAndJitter(probeCount: 2);
    return res?.downLatencyMs ?? -1;
  }

  /// Парсинг времени обработки запроса на стороне серверов Cloudflare (Server-Timing)
  static double _extractServerTime(List<String>? timingHeaders) {
    if (timingHeaders == null || timingHeaders.isEmpty) return 0.0;
    final combined = timingHeaders.join(', ');

    // 1. Приоритет cfReqDur / cfRequestDuration
    final reReq = RegExp(
      r'(?:^|,\s*)cfReq(?:uest)?Dur(?:ation)?;\s*dur=([0-9.]+)',
      caseSensitive: false,
    ).firstMatch(combined);
    if (reReq != null) {
      final val = double.tryParse(reReq.group(1) ?? '0') ?? 0.0;
      if (val > 0.01) return val;
    }

    // 2. Сумма cfSpeed* фаз (cfSpeedEdge, cfSpeedWorker)
    double sum = 0.0;
    final matches = RegExp(
      r'(?:^|,\s*)cfSpeed[a-zA-Z]*;\s*dur=([0-9.]+)',
      caseSensitive: false,
    ).allMatches(combined);
    for (final m in matches) {
      sum += double.tryParse(m.group(1) ?? '0') ?? 0.0;
    }
    return sum > 0.01 ? sum : 0.0;
  }

  static Future<bool> _runWarmup(
    _PersistentHttpsTunnel tunnel, {
    required String method,
    required String path,
    required bool isMain,
  }) async {
    try {
      final res = await tunnel.sendRequest(
        method: method,
        path: path,
        userAgent: _userAgent,
        timeout: _probeTimeout,
      );
      return res.statusCode == 200 || res.statusCode == 204;
    } catch (_) {
      _discardTunnel(isMain: isMain);
      return false;
    }
  }

  /// Одиночный 0-байтный запрос к Cloudflare Speed Test по открытому TLS-соединению
  static Future<double?> _singleProbe(
    _PersistentHttpsTunnel tunnel, {
    required String method,
    required String path,
    required bool isMain,
  }) async {
    try {
      final res = await tunnel.sendRequest(
        method: method,
        path: path,
        userAgent: _userAgent,
        timeout: _probeTimeout,
      );

      if (res.statusCode != 200) {
        return null;
      }

      tunnel.isWarmedUp = true;
      final serverTime = _extractServerTime(res.headers['server-timing']);
      double ping = res.elapsedMs - serverTime;
      if (ping <= 1.0) {
        ping = max(
          1.0,
          res.elapsedMs - (serverTime > 0 && serverTime < res.elapsedMs ? serverTime : 0.0),
        );
      }
      return ping;
    } catch (_) {
      _discardTunnel(isMain: isMain);
      return null;
    }
  }

  /// Запасные зонды к edge-точке cp.cloudflare.com/generate_204 по keep-alive TLS-соединению
  static Future<List<double>> _fallbackProbes(int sessionId) async {
    final samples = <double>[];
    final tunnel = await _acquireTunnel(
      host: _cfGen204Host,
      isMain: false,
      sessionId: sessionId,
    );
    if (tunnel == null || _isStopped || _activeSessionId != sessionId) {
      return samples;
    }

    if (!tunnel.isWarmedUp) {
      final ok = await _runWarmup(
        tunnel,
        method: 'GET',
        path: _cfGen204Path,
        isMain: false,
      );
      if (_isStopped || _activeSessionId != sessionId) return samples;
      if (ok) tunnel.isWarmedUp = true;
    }

    for (int i = 0; i < 2; i++) {
      if (_isStopped || _activeSessionId != sessionId) break;
      final active = await _acquireTunnel(
        host: _cfGen204Host,
        isMain: false,
        sessionId: sessionId,
      );
      if (active == null || _isStopped || _activeSessionId != sessionId) break;
      try {
        final res = await active.sendRequest(
          method: 'GET',
          path: _cfGen204Path,
          userAgent: _userAgent,
          timeout: _probeTimeout,
        );
        if (res.statusCode == 204 && res.elapsedMs > 0) {
          samples.add(res.elapsedMs);
        }
      } catch (_) {
        _discardTunnel(isMain: false);
      }
    }
    return samples;
  }
}

class _HttpProbeResponse {
  final int statusCode;
  final Map<String, List<String>> headers;
  final double elapsedMs;

  const _HttpProbeResponse({
    required this.statusCode,
    required this.headers,
    required this.elapsedMs,
  });
}

/// Постоянный HTTP/1.1 Keep-Alive TLS-канал поверх RawSecureSocket.
/// В отличие от dart:io HttpClient (который открывает новый CONNECT-туннель на каждый
/// HTTPS-запрос при использовании findProxy), сохраняет единое TLS-соединение
/// поверх прокси 127.0.0.1:2080 для изоляции чистого 1-RTT сетевого пинга.
class _PersistentHttpsTunnel {
  final String host;
  final bool isProxied;
  final RawSecureSocket _tls;
  late final StreamSubscription<RawSocketEvent> _sub;

  final List<int> _rxBuffer = <int>[];
  final List<int> _txBuffer = <int>[];
  int _txOffset = 0;

  DateTime _lastUsedAt = DateTime.now();
  bool isWarmedUp = false;
  bool _closed = false;

  _InFlightRequest? _inFlight;

  _PersistentHttpsTunnel._({
    required this.host,
    required this.isProxied,
    required RawSecureSocket tls,
  }) : _tls = tls {
    _sub = _tls.listen(
      _onSocketEvent,
      onError: (Object err) => _failAndClose(err),
      onDone: () => _failAndClose(const SocketException('TLS connection closed')),
    );
  }

  bool isUsable({required bool useProxy, required Duration idleTimeout}) {
    if (_closed || isProxied != useProxy || _inFlight != null) return false;
    return DateTime.now().difference(_lastUsedAt) < idleTimeout;
  }

  static Future<_PersistentHttpsTunnel?> connect({
    required String host,
    required bool useProxy,
    required String proxyHost,
    required int proxyPort,
    required Duration timeout,
  }) async {
    RawSocket? raw;
    StreamSubscription<RawSocketEvent>? rawSub;
    RawSecureSocket? tls;

    try {
      if (useProxy) {
        raw = await RawSocket.connect(proxyHost, proxyPort, timeout: timeout);
        try {
          raw.setOption(SocketOption.tcpNoDelay, true);
        } catch (_) {}

        final connectReq = ascii.encode(
          'CONNECT $host:443 HTTP/1.1\r\n'
          'Host: $host:443\r\n'
          'Proxy-Connection: Keep-Alive\r\n\r\n',
        );
        raw.write(connectReq);

        final connectDone = Completer<void>();
        final headerBuf = <int>[];
        rawSub = raw.listen(
          (event) {
            if (event == RawSocketEvent.read) {
              final data = raw?.read();
              if (data != null && data.isNotEmpty) {
                headerBuf.addAll(data);
                final endIdx = _indexOfHeaderEnd(headerBuf);
                if (endIdx != -1) {
                  final statusText = latin1.decode(headerBuf.sublist(0, endIdx));
                  final firstLine = statusText.split('\r\n').first;
                  final parts = firstLine.split(' ');
                  final code = parts.length >= 2 ? int.tryParse(parts[1]) : null;
                  if (code == 200) {
                    if (!connectDone.isCompleted) connectDone.complete();
                  } else {
                    if (!connectDone.isCompleted) {
                      connectDone.completeError(HttpException('Proxy CONNECT failed: $firstLine'));
                    }
                  }
                }
              }
            } else if (event == RawSocketEvent.readClosed ||
                event == RawSocketEvent.closed) {
              if (!connectDone.isCompleted) {
                connectDone.completeError(const SocketException('Proxy closed during CONNECT'));
              }
            }
          },
          onError: (Object e) {
            if (!connectDone.isCompleted) connectDone.completeError(e);
          },
          onDone: () {
            if (!connectDone.isCompleted) {
              connectDone.completeError(const SocketException('Proxy stream ended during CONNECT'));
            }
          },
        );

        await connectDone.future.timeout(timeout);

        tls = await RawSecureSocket.secure(
          raw,
          subscription: rawSub,
          host: host,
          onBadCertificate: (_) => true,
        ).timeout(timeout);
      } else {
        tls = await RawSecureSocket.connect(
          host,
          443,
          timeout: timeout,
          onBadCertificate: (_) => true,
        );
        try {
          tls.setOption(SocketOption.tcpNoDelay, true);
        } catch (_) {}
      }

      return _PersistentHttpsTunnel._(
        host: host,
        isProxied: useProxy,
        tls: tls,
      );
    } catch (_) {
      try {
        await tls?.close();
      } catch (_) {}
      try {
        await rawSub?.cancel();
      } catch (_) {}
      try {
        await raw?.close();
      } catch (_) {}
      return null;
    }
  }

  Future<_HttpProbeResponse> sendRequest({
    required String method,
    required String path,
    required String userAgent,
    required Duration timeout,
  }) async {
    if (_closed) {
      throw const SocketException('Tunnel is closed');
    }
    if (_inFlight != null) {
      throw StateError('Concurrent request on sequential keep-alive tunnel');
    }

    final reqBuf = StringBuffer()
      ..write('$method $path HTTP/1.1\r\n')
      ..write('Host: $host\r\n')
      ..write('User-Agent: $userAgent\r\n')
      ..write('Accept: */*\r\n')
      ..write('Cache-Control: no-cache, no-store, must-revalidate\r\n')
      ..write('Pragma: no-cache\r\n')
      ..write('Connection: keep-alive\r\n');
    if (method == 'POST') {
      reqBuf.write('Content-Length: 0\r\n');
    }
    reqBuf.write('\r\n');

    final reqBytes = ascii.encode(reqBuf.toString());
    final sw = Stopwatch()..start();
    final reqState = _InFlightRequest(method: method, sw: sw);
    _inFlight = reqState;

    _writeBytes(reqBytes);

    try {
      final response = await reqState.completer.future.timeout(timeout);
      _lastUsedAt = DateTime.now();
      return response;
    } catch (e) {
      if (identical(_inFlight, reqState)) {
        _inFlight = null;
      }
      rethrow;
    }
  }

  void _writeBytes(List<int> bytes) {
    if (_closed) return;
    if (_txOffset >= _txBuffer.length) {
      _txBuffer.clear();
      _txOffset = 0;
      final written = _tls.write(bytes);
      if (written < bytes.length) {
        _txBuffer.addAll(bytes.sublist(written));
        _tls.writeEventsEnabled = true;
      }
    } else {
      _txBuffer.addAll(bytes);
      _tls.writeEventsEnabled = true;
    }
  }

  void _flushPendingWrites() {
    if (_closed || _txOffset >= _txBuffer.length) return;
    final remaining = _txBuffer.sublist(_txOffset);
    final written = _tls.write(remaining);
    _txOffset += written;
    if (_txOffset >= _txBuffer.length) {
      _txBuffer.clear();
      _txOffset = 0;
      _tls.writeEventsEnabled = false;
    }
  }

  void _onSocketEvent(RawSocketEvent event) {
    if (_closed) return;

    if (event == RawSocketEvent.write) {
      _flushPendingWrites();
      return;
    }

    if (event == RawSocketEvent.read) {
      final chunk = _tls.read();
      if (chunk != null && chunk.isNotEmpty) {
        _rxBuffer.addAll(chunk);
        _tryCompleteResponse();
      }
      return;
    }

    if (event == RawSocketEvent.readClosed || event == RawSocketEvent.closed) {
      final chunk = _tls.read();
      if (chunk != null && chunk.isNotEmpty) {
        _rxBuffer.addAll(chunk);
      }
      _tryCompleteResponse(eof: true);
      if (_inFlight != null && !_inFlight!.completer.isCompleted) {
        _failAndClose(const SocketException('Remote closed connection'));
      } else {
        close();
      }
    }
  }

  void _tryCompleteResponse({bool eof = false}) {
    final req = _inFlight;
    if (req == null || req.completer.isCompleted) return;

    if (!req.headersParsed) {
      final headerEnd = _indexOfHeaderEnd(_rxBuffer);
      if (headerEnd == -1) return;

      final headerStr = latin1.decode(_rxBuffer.sublist(0, headerEnd));
      final lines = headerStr.split('\r\n');
      if (lines.isEmpty) {
        _failAndClose(const HttpException('Empty HTTP response'));
        return;
      }

      final statusParts = lines.first.split(' ');
      final statusCode = statusParts.length >= 2 ? int.tryParse(statusParts[1]) : null;
      if (statusCode == null) {
        _failAndClose(HttpException('Malformed HTTP status line: ${lines.first}'));
        return;
      }

      final headers = <String, List<String>>{};
      for (int i = 1; i < lines.length; i++) {
        final colon = lines[i].indexOf(':');
        if (colon <= 0) continue;
        final key = lines[i].substring(0, colon).trim().toLowerCase();
        final val = lines[i].substring(colon + 1).trim();
        (headers[key] ??= <String>[]).add(val);
      }

      req.headersParsed = true;
      req.statusCode = statusCode;
      req.headers = headers;
      req.bodyStartOffset = headerEnd + 4;

      final connVals = headers['connection'];
      if (connVals != null &&
          connVals.any((v) => v.toLowerCase().contains('close'))) {
        req.closeAfterResponse = true;
      }

      final teVals = headers['transfer-encoding'];
      final isChunked =
          teVals != null && teVals.any((v) => v.toLowerCase().contains('chunked'));

      if (statusCode == 204 || statusCode == 304 || req.method == 'HEAD') {
        req.contentLength = 0;
      } else if (isChunked) {
        req.isChunked = true;
      } else {
        final clVals = headers['content-length'];
        if (clVals != null && clVals.isNotEmpty) {
          req.contentLength = int.tryParse(clVals.first.trim()) ?? 0;
        } else {
          // HTTP/1.1 without Content-Length or chunked reads until EOF
          req.readUntilEof = true;
          req.closeAfterResponse = true;
        }
      }
    }

    int? totalConsumed;
    if (req.isChunked) {
      totalConsumed = _findChunkedEnd(_rxBuffer, req.bodyStartOffset);
    } else if (req.readUntilEof) {
      if (eof) {
        totalConsumed = _rxBuffer.length;
      }
    } else {
      final expectedEnd = req.bodyStartOffset + req.contentLength;
      if (_rxBuffer.length >= expectedEnd) {
        totalConsumed = expectedEnd;
      }
    }

    if (totalConsumed == null) return;

    req.sw.stop();
    final elapsedMs = req.sw.elapsedMicroseconds / 1000.0;
    _rxBuffer.removeRange(0, totalConsumed);
    _inFlight = null;

    req.completer.complete(
      _HttpProbeResponse(
        statusCode: req.statusCode,
        headers: req.headers,
        elapsedMs: elapsedMs,
      ),
    );

    if (req.closeAfterResponse) {
      close();
    }
  }

  static int _indexOfHeaderEnd(List<int> buf) {
    for (int i = 0; i <= buf.length - 4; i++) {
      if (buf[i] == 13 &&
          buf[i + 1] == 10 &&
          buf[i + 2] == 13 &&
          buf[i + 3] == 10) {
        return i;
      }
    }
    return -1;
  }

  static int? _findChunkedEnd(List<int> buf, int startOffset) {
    int pos = startOffset;
    while (true) {
      int lineEnd = -1;
      for (int i = pos; i <= buf.length - 2; i++) {
        if (buf[i] == 13 && buf[i + 1] == 10) {
          lineEnd = i;
          break;
        }
      }
      if (lineEnd == -1) return null;

      final sizeLine = latin1.decode(buf.sublist(pos, lineEnd));
      final semi = sizeLine.indexOf(';');
      final hexStr = (semi >= 0 ? sizeLine.substring(0, semi) : sizeLine).trim();
      final chunkSize = int.tryParse(hexStr, radix: 16);
      if (chunkSize == null || chunkSize < 0) return null;

      pos = lineEnd + 2;
      if (chunkSize == 0) {
        // Consume optional trailers until empty line (\r\n)
        while (true) {
          if (pos + 2 <= buf.length && buf[pos] == 13 && buf[pos + 1] == 10) {
            return pos + 2;
          }
          int trailerEnd = -1;
          for (int i = pos; i <= buf.length - 2; i++) {
            if (buf[i] == 13 && buf[i + 1] == 10) {
              trailerEnd = i;
              break;
            }
          }
          if (trailerEnd == -1) return null;
          pos = trailerEnd + 2;
        }
      }

      if (buf.length < pos + chunkSize + 2) return null;
      pos += chunkSize + 2;
    }
  }

  void _failAndClose(Object err) {
    final req = _inFlight;
    _inFlight = null;
    if (req != null && !req.completer.isCompleted) {
      req.completer.completeError(err);
    }
    close();
  }

  void close() {
    if (_closed) return;
    _closed = true;
    final req = _inFlight;
    _inFlight = null;
    if (req != null && !req.completer.isCompleted) {
      req.completer.completeError(const SocketException('Tunnel closed'));
    }
    try {
      _sub.cancel();
    } catch (_) {}
    try {
      _tls.close();
    } catch (_) {}
  }
}

class _InFlightRequest {
  final String method;
  final Stopwatch sw;
  final Completer<_HttpProbeResponse> completer = Completer<_HttpProbeResponse>();

  bool headersParsed = false;
  int statusCode = 0;
  Map<String, List<String>> headers = const {};
  int bodyStartOffset = 0;
  int contentLength = 0;
  bool isChunked = false;
  bool readUntilEof = false;
  bool closeAfterResponse = false;

  _InFlightRequest({required this.method, required this.sw});
}
