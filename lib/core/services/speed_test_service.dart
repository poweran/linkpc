import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import '../models/log_entry.dart';
import '../models/vpn_state.dart';
import 'ping_service.dart';
import 'vpn_service.dart';

enum SpeedTestPhase {
  calibrating,
  download,
  upload,
  completed,
  failed,
}

class SpeedTestProgress {
  final SpeedTestPhase phase;
  final double currentMbps;
  final double progress; // 0.0 to 1.0
  final bool isRunning;
  final String statusText;
  final int? downLatencyMs;
  final int? downJitterMs;
  final int? upLatencyMs;
  final int? upJitterMs;
  final double? downloadMbps;
  final double? uploadMbps;

  bool get isDownloadPhase => phase == SpeedTestPhase.download;
  bool get isUploadPhase => phase == SpeedTestPhase.upload;

  /// Обратная совместимость с кодом, ожидающим latencyMs / jitterMs
  int? get latencyMs => downLatencyMs;
  int? get jitterMs => downJitterMs;

  const SpeedTestProgress({
    this.phase = SpeedTestPhase.calibrating,
    this.currentMbps = 0.0,
    this.progress = 0.0,
    this.isRunning = false,
    this.statusText = '',
    this.downLatencyMs,
    this.downJitterMs,
    this.upLatencyMs,
    this.upJitterMs,
    this.downloadMbps,
    this.uploadMbps,
  });
}

class SpeedTestResult {
  final double downloadSpeedMbps;
  final double uploadSpeedMbps;
  final int downLatencyMs;
  final int downJitterMs;
  final int upLatencyMs;
  final int upJitterMs;
  final DateTime timestamp;

  /// Обратная совместимость
  int get latencyMs => downLatencyMs;
  int get jitterMs => downJitterMs;

  const SpeedTestResult({
    required this.downloadSpeedMbps,
    this.uploadSpeedMbps = 0.0,
    required this.downLatencyMs,
    this.downJitterMs = 0,
    required this.upLatencyMs,
    this.upJitterMs = 0,
    required this.timestamp,
  });

  String get formattedDownloadMbps => '${downloadSpeedMbps.toStringAsFixed(1)} Мбит/с';
  String get formattedUploadMbps => '${uploadSpeedMbps.toStringAsFixed(1)} Мбит/с';

  String get formattedMbps {
    if (uploadSpeedMbps > 0) {
      return '↓ ${downloadSpeedMbps.toStringAsFixed(1)}  ↑ ${uploadSpeedMbps.toStringAsFixed(1)} Мбит/с';
    }
    return '${downloadSpeedMbps.toStringAsFixed(1)} Мбит/с';
  }

  String get formattedMBps => '${(downloadSpeedMbps / 8).toStringAsFixed(1)} МБ/с';
}

class SpeedTestService {
  static SpeedTestResult? lastResult;
  static HttpClient? _activeClient;
  static int _activeSessionId = 0;
  static bool _isCancelled = false;

  /// Отмена активного замера скорости и мгновенный разрыв всех сокетов
  static void cancelTest() {
    _isCancelled = true;
    _activeSessionId++;
    try {
      _activeClient?.close(force: true);
    } catch (_) {}
    _activeClient = null;
  }

  static bool get isTesting => _activeClient != null;

  static void _reportCancelled(Function(SpeedTestProgress) onProgress) {
    onProgress(const SpeedTestProgress(
      phase: SpeedTestPhase.failed,
      isRunning: false,
      statusText: 'Замер отменён',
    ));
  }

  static const String _userAgent =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36';

  static HttpClient _createHttpClient() {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 8)
      ..userAgent = _userAgent
      ..badCertificateCallback =
          ((X509Certificate cert, String host, int port) => true);

    // Маршрутизация через локальный mixed proxy sing-box на 127.0.0.1:2080 при активном туннеле
    if (VpnService.status.isConnected) {
      client.findProxy = (uri) => 'PROXY 127.0.0.1:2080; DIRECT';
    }
    return client;
  }

  static void _applyCommonHeaders(
    HttpClientRequest req, {
    bool isBinaryUpload = false,
  }) {
    req.headers.set(HttpHeaders.userAgentHeader, _userAgent);
    req.headers.set(HttpHeaders.acceptHeader, '*/*');
    req.headers.set(HttpHeaders.cacheControlHeader, 'no-cache, no-store');
    if (isBinaryUpload) {
      req.headers
          .set(HttpHeaders.contentTypeHeader, 'application/octet-stream');
    }
  }

  static void _closeClient(HttpClient? client) {
    if (client == null) return;
    try {
      client.close(force: true);
    } catch (_) {}
    if (_activeClient == client) {
      _activeClient = null;
    }
  }

  /// Вычисляет доминирующую установившуюся скорость по интервальным замерам:
  /// отбрасывает начальный разгон (TCP slow-start / прогрев буферов),
  /// а также крайние выбросы (кратковременные провалы и локальные всплески буфера).
  static double _computeDominantSpeedMbps(
    List<double> samples, {
    required int totalBytes,
    required double activeSec,
    double warmUpFraction = 0.20,
  }) {
    final valid = samples.where((v) => v.isFinite && v > 0.0).toList();
    if (valid.isEmpty) {
      return activeSec > 0.05
          ? (totalBytes * 8.0 / (1000 * 1000)) / activeSec
          : 0.0;
    }
    if (valid.length == 1) {
      return valid.first;
    }
    if (valid.length <= 3) {
      valid.sort();
      final tail = valid.sublist(1);
      return tail.reduce((a, b) => a + b) / tail.length;
    }

    final warmUpCount =
        (valid.length * warmUpFraction).floor().clamp(1, valid.length - 3);
    final steady = valid.sublist(warmUpCount)..sort();

    if (steady.length >= 5) {
      final lowTrim = (steady.length * 0.20).floor();
      final highTrim = (steady.length * 0.10).floor();
      final end = max(lowTrim + 1, steady.length - highTrim);
      final core = steady.sublist(lowTrim, end);
      return core.reduce((a, b) => a + b) / core.length;
    }

    final core = steady.sublist(1);
    return core.reduce((a, b) => a + b) / core.length;
  }

  static Uint8List _buildUploadBuffer(int size) {
    final buffer = Uint8List(size);
    for (int i = 0; i < size; i++) {
      buffer[i] = (i * 31 + 17) & 0xFF;
    }
    return buffer;
  }

  /// Выполняет двухсторонний замер скорости через зашифрованный туннель:
  /// 1. Калибровка RTT и Jitter для входящего и исходящего каналов.
  /// 2. Замер установившейся скорости скачивания (входящий трафик).
  /// 3. Замер установившейся скорости загрузки (исходящий трафик).
  static Future<SpeedTestResult?> runTest({
    required Function(SpeedTestProgress) onProgress,
  }) async {
    _isCancelled = false;
    final sessionId = ++_activeSessionId;

    HttpClient? phaseClient;

    try {
      if (_isCancelled || _activeSessionId != sessionId) {
        _reportCancelled(onProgress);
        return null;
      }

      onProgress(const SpeedTestProgress(
        phase: SpeedTestPhase.calibrating,
        isRunning: true,
        progress: 0.05,
        statusText: 'Калибровка канала...',
      ));

      // Фаза 1: Высокоточный замер RTT и Jitter
      final pingRes =
          await PingService.measureLatencyAndJitter(probeCount: 3) ??
              PingService.lastResult;
      if (_isCancelled || _activeSessionId != sessionId) {
        _reportCancelled(onProgress);
        return null;
      }
      final downLatency = pingRes?.downLatencyMs ?? 0;
      final downJitter = pingRes?.downJitterMs ?? 0;
      final upLatency = pingRes?.upLatencyMs ?? downLatency;
      final upJitter = pingRes?.upJitterMs ?? downJitter;

      onProgress(SpeedTestProgress(
        phase: SpeedTestPhase.download,
        isRunning: true,
        progress: 0.15,
        statusText: 'Тестирование скачивания...',
        downLatencyMs: downLatency > 0 ? downLatency : null,
        downJitterMs: downJitter > 0 ? downJitter : null,
        upLatencyMs: upLatency > 0 ? upLatency : null,
        upJitterMs: upJitter > 0 ? upJitter : null,
      ));

      // Фаза 2: Замер скорости скачивания (Downlink)
      double finalDownMbps = 0.0;
      int finalDownLatency = downLatency;
      int finalUpLatency = upLatency;

      const downloadDurationMs = 6500;
      const sampleIntervalMs = 300;
      const reportIntervalMs = 200;

      final downloadPlans = <({String url, int streams})>[
        (url: 'https://speed.cloudflare.com/__down?bytes=52428800', streams: 2),
        (url: 'https://speed.cloudflare.com/__down?bytes=26214400', streams: 1),
        (url: 'https://vless.linkpc.net/downloads/sing-box', streams: 1),
      ];

      for (final plan in downloadPlans) {
        if (_isCancelled || _activeSessionId != sessionId) break;

        phaseClient = _createHttpClient();
        _activeClient = phaseClient;

        final measureSw = Stopwatch();
        bool firstByteSeen = false;
        int totalReceivedBytes = 0;
        int lastSampleBytes = 0;
        int lastSampleMs = 0;
        int lastReportMs = 0;
        final samples = <double>[];
        final recentWindows = <({int bytes, int ms})>[];

        try {
          Future<void> runStream() async {
            final handshakeSw = Stopwatch()..start();
            final req = await phaseClient!
                .getUrl(Uri.parse(plan.url))
                .timeout(const Duration(seconds: 8));
            if (_isCancelled || _activeSessionId != sessionId) return;
            _applyCommonHeaders(req);
            final res = await req.close().timeout(const Duration(seconds: 8));
            if (_isCancelled || _activeSessionId != sessionId) return;

            if (res.statusCode != 200 && res.statusCode != 206) {
              throw HttpException('Статус сервера: ${res.statusCode}');
            }

            final responseLatency = handshakeSw.elapsedMilliseconds;
            if (finalDownLatency <= 0) {
              finalDownLatency = responseLatency;
            }
            if (finalUpLatency <= 0) {
              finalUpLatency = finalDownLatency;
            }

            await for (final chunk in res) {
              if (_isCancelled || _activeSessionId != sessionId) break;
              if (firstByteSeen &&
                  measureSw.elapsedMilliseconds >= downloadDurationMs) {
                break;
              }
              if (!firstByteSeen) {
                firstByteSeen = true;
                measureSw.start();
              }

              totalReceivedBytes += chunk.length;
              final elapsedMs = measureSw.elapsedMilliseconds;

              final deltaSampleMs = elapsedMs - lastSampleMs;
              if (deltaSampleMs >= sampleIntervalMs) {
                final deltaBytes = totalReceivedBytes - lastSampleBytes;
                if (deltaBytes > 0) {
                  final sampleMbps = (deltaBytes * 8.0 / (1000 * 1000)) /
                      (deltaSampleMs / 1000.0);
                  samples.add(sampleMbps);
                  recentWindows.add((bytes: deltaBytes, ms: deltaSampleMs));
                  if (recentWindows.length > 3) {
                    recentWindows.removeAt(0);
                  }
                }
                lastSampleBytes = totalReceivedBytes;
                lastSampleMs = elapsedMs;
              }

              if (elapsedMs - lastReportMs >= reportIntervalMs &&
                  recentWindows.isNotEmpty) {
                lastReportMs = elapsedMs;
                int winBytes = 0;
                int winMs = 0;
                for (final w in recentWindows) {
                  winBytes += w.bytes;
                  winMs += w.ms;
                }
                final currentMbps = winMs > 0
                    ? (winBytes * 8.0 / (1000 * 1000)) / (winMs / 1000.0)
                    : 0.0;
                final prog = (0.15 +
                        (elapsedMs / downloadDurationMs).clamp(0.0, 1.0) * 0.38)
                    .clamp(0.15, 0.53);
                onProgress(SpeedTestProgress(
                  phase: SpeedTestPhase.download,
                  isRunning: true,
                  currentMbps: currentMbps,
                  downloadMbps: currentMbps,
                  progress: prog,
                  statusText: '↓ ${currentMbps.toStringAsFixed(1)} Мбит/с',
                  downLatencyMs: finalDownLatency > 0 ? finalDownLatency : null,
                  downJitterMs: downJitter > 0 ? downJitter : null,
                  upLatencyMs: finalUpLatency > 0 ? finalUpLatency : null,
                  upJitterMs: upJitter > 0 ? upJitter : null,
                ));
              }

              if (elapsedMs >= downloadDurationMs) {
                break;
              }
            }
          }

          await Future.wait(
            List.generate(plan.streams, (_) => runStream()),
          ).timeout(const Duration(milliseconds: downloadDurationMs + 5000));

          measureSw.stop();
          if (totalReceivedBytes > 0) {
            final trailingMs = measureSw.elapsedMilliseconds - lastSampleMs;
            final trailingBytes = totalReceivedBytes - lastSampleBytes;
            if (trailingMs >= 150 && trailingBytes > 0) {
              samples.add((trailingBytes * 8.0 / (1000 * 1000)) /
                  (trailingMs / 1000.0));
            }
            final activeSec = measureSw.elapsedMilliseconds / 1000.0;
            finalDownMbps = _computeDominantSpeedMbps(
              samples,
              totalBytes: totalReceivedBytes,
              activeSec: activeSec,
              warmUpFraction: 0.20,
            );
            if (finalDownMbps > 0.0) {
              break;
            }
          }
        } catch (e) {
          if (_isCancelled || _activeSessionId != sessionId) break;
          if (totalReceivedBytes > 0 && samples.isNotEmpty) {
            measureSw.stop();
            final activeSec = measureSw.elapsedMilliseconds / 1000.0;
            finalDownMbps = _computeDominantSpeedMbps(
              samples,
              totalBytes: totalReceivedBytes,
              activeSec: activeSec,
              warmUpFraction: 0.20,
            );
            if (finalDownMbps > 0.0) {
              break;
            }
          }
          VpnService.logStructured(
            'Ошибка скачивания при замере скорости',
            level: LogLevel.warn,
            tag: 'SpeedTest',
            category: LogCategory.telemetry,
            fields: {'url': plan.url, 'error': e.toString()},
          );
        } finally {
          _closeClient(phaseClient);
          phaseClient = null;
        }
      }

      if (_isCancelled || _activeSessionId != sessionId) {
        _reportCancelled(onProgress);
        return null;
      }

      // Фаза 3: Замер скорости загрузки (Uplink)
      onProgress(SpeedTestProgress(
        phase: SpeedTestPhase.upload,
        isRunning: true,
        currentMbps: 0.0,
        downloadMbps: finalDownMbps,
        progress: 0.55,
        statusText: 'Тестирование загрузки...',
        downLatencyMs: finalDownLatency > 0 ? finalDownLatency : null,
        downJitterMs: downJitter > 0 ? downJitter : null,
        upLatencyMs: finalUpLatency > 0 ? finalUpLatency : null,
        upJitterMs: upJitter > 0 ? upJitter : null,
      ));

      double finalUpMbps = 0.0;
      final uploadUrls = [
        'https://speed.cloudflare.com/__up',
      ];

      const uploadDurationMs = 6000;
      const initialBurstBytes = 131072; // 128 KB старт, адаптация до 4 MB
      const minBurstBytes = 131072;
      const maxBurstBytes = 4194304;
      final uploadBuffer = _buildUploadBuffer(maxBurstBytes);

      for (final uploadUrl in uploadUrls) {
        if (_isCancelled || _activeSessionId != sessionId) break;

        phaseClient = _createHttpClient();
        _activeClient = phaseClient;

        int totalUploadedBytes = 0;
        double totalWireSec = 0.0;
        final samples = <double>[];
        final recentSamples = <double>[];

        try {
          final uploadUri = Uri.parse(uploadUrl);

          // Прогрев Keep-Alive соединения и замер фактического RTT ответа на POST
          double liveRttSec =
              (finalUpLatency > 0 ? finalUpLatency : 50) / 1000.0;
          try {
            final probeReq = await phaseClient
                .postUrl(uploadUri)
                .timeout(const Duration(seconds: 8));
            if (_isCancelled || _activeSessionId != sessionId) break;
            _applyCommonHeaders(probeReq);
            probeReq.contentLength = 0;

            final rttSw = Stopwatch()..start();
            final probeRes =
                await probeReq.close().timeout(const Duration(seconds: 5));
            await probeRes.drain().timeout(const Duration(seconds: 3));
            rttSw.stop();
            if (probeRes.statusCode == 200 || probeRes.statusCode == 204) {
              final probeRttSec = rttSw.elapsedMicroseconds / 1000000.0;
              liveRttSec = finalUpLatency > 0
                  ? min(probeRttSec, (finalUpLatency * 1.15) / 1000.0)
                  : probeRttSec;
            }
          } catch (_) {
            if (_isCancelled || _activeSessionId != sessionId) break;
          }

          final phaseSw = Stopwatch()..start();
          int burstBytes = initialBurstBytes;

          while (phaseSw.elapsedMilliseconds < uploadDurationMs) {
            if (_isCancelled || _activeSessionId != sessionId) break;

            final req = await phaseClient
                .postUrl(uploadUri)
                .timeout(const Duration(seconds: 8));
            if (_isCancelled || _activeSessionId != sessionId) break;
            _applyCommonHeaders(req, isBinaryUpload: true);
            req.contentLength = burstBytes;

            // Замеряем строго передачу текущей порции до подтверждения сервером (HTTP 200)
            final burstSw = Stopwatch()..start();
            req.add(Uint8List.sublistView(uploadBuffer, 0, burstBytes));
            final res = await req.close().timeout(const Duration(seconds: 10));
            await res.drain().timeout(const Duration(seconds: 4));
            burstSw.stop();

            if (_isCancelled || _activeSessionId != sessionId) break;
            if (res.statusCode != 200 && res.statusCode != 204) {
              throw HttpException('Статус сервера: ${res.statusCode}');
            }

            final burstSec = burstSw.elapsedMicroseconds / 1000000.0;
            final rttAdjust = min(liveRttSec, burstSec * 0.35);
            final wireSec = max(0.02, burstSec - rttAdjust);
            final burstMbps = (burstBytes * 8.0 / (1000 * 1000)) / wireSec;

            totalUploadedBytes += burstBytes;
            totalWireSec += wireSec;
            samples.add(burstMbps);
            recentSamples.add(burstMbps);
            if (recentSamples.length > 3) {
              recentSamples.removeAt(0);
            }

            final currentMbps =
                recentSamples.reduce((a, b) => a + b) / recentSamples.length;
            final prog = (0.55 +
                    (phaseSw.elapsedMilliseconds / uploadDurationMs)
                            .clamp(0.0, 1.0) *
                        0.40)
                .clamp(0.55, 0.95);

            onProgress(SpeedTestProgress(
              phase: SpeedTestPhase.upload,
              isRunning: true,
              currentMbps: currentMbps,
              downloadMbps: finalDownMbps,
              uploadMbps: currentMbps,
              progress: prog,
              statusText: '↑ ${currentMbps.toStringAsFixed(1)} Мбит/с',
              downLatencyMs: finalDownLatency > 0 ? finalDownLatency : null,
              downJitterMs: downJitter > 0 ? downJitter : null,
              upLatencyMs: finalUpLatency > 0 ? finalUpLatency : null,
              upJitterMs: upJitter > 0 ? upJitter : null,
            ));

            if (burstSec < 0.35 && burstBytes < maxBurstBytes) {
              burstBytes = min(maxBurstBytes, burstBytes * 2);
            } else if (burstSec > 1.60 && burstBytes > minBurstBytes) {
              burstBytes = max(minBurstBytes, burstBytes ~/ 2);
            }
          }

          if (totalUploadedBytes > 0) {
            finalUpMbps = _computeDominantSpeedMbps(
              samples,
              totalBytes: totalUploadedBytes,
              activeSec: totalWireSec,
              warmUpFraction: 0.15,
            );
            if (finalUpMbps > 0.0) {
              break;
            }
          }
        } catch (e) {
          if (_isCancelled || _activeSessionId != sessionId) break;
          if (totalUploadedBytes > 0 && samples.isNotEmpty) {
            finalUpMbps = _computeDominantSpeedMbps(
              samples,
              totalBytes: totalUploadedBytes,
              activeSec: totalWireSec,
              warmUpFraction: 0.15,
            );
            if (finalUpMbps > 0.0) {
              break;
            }
          }
          VpnService.logStructured(
            'Ошибка загрузки (upload) при замере скорости',
            level: LogLevel.warn,
            tag: 'SpeedTest',
            category: LogCategory.telemetry,
            fields: {'url': uploadUrl, 'error': e.toString()},
          );
          finalUpMbps = 0.0;
        } finally {
          _closeClient(phaseClient);
          phaseClient = null;
        }
      }

      if (_isCancelled || _activeSessionId != sessionId) {
        _reportCancelled(onProgress);
        return null;
      }

      if (finalDownMbps <= 0.0 && finalUpMbps <= 0.0) {
        onProgress(SpeedTestProgress(
          phase: SpeedTestPhase.failed,
          isRunning: false,
          statusText: 'Сбой проверки соединения',
          downLatencyMs: finalDownLatency > 0 ? finalDownLatency : null,
          downJitterMs: downJitter > 0 ? downJitter : null,
          upLatencyMs: finalUpLatency > 0 ? finalUpLatency : null,
          upJitterMs: upJitter > 0 ? upJitter : null,
        ));
        return null;
      }

      final resObj = SpeedTestResult(
        downloadSpeedMbps: finalDownMbps,
        uploadSpeedMbps: finalUpMbps,
        downLatencyMs: finalDownLatency,
        downJitterMs: downJitter,
        upLatencyMs: finalUpLatency,
        upJitterMs: upJitter,
        timestamp: DateTime.now(),
      );
      lastResult = resObj;

      onProgress(SpeedTestProgress(
        phase: SpeedTestPhase.completed,
        isRunning: false,
        currentMbps: finalDownMbps,
        downloadMbps: finalDownMbps,
        uploadMbps: finalUpMbps,
        progress: 1.0,
        statusText: finalUpMbps > 0
            ? '↓ ${finalDownMbps.toStringAsFixed(1)}  ↑ ${finalUpMbps.toStringAsFixed(1)} Мбит/с'
            : '${finalDownMbps.toStringAsFixed(1)} Мбит/с',
        downLatencyMs: finalDownLatency > 0 ? finalDownLatency : null,
        downJitterMs: downJitter > 0 ? downJitter : null,
        upLatencyMs: finalUpLatency > 0 ? finalUpLatency : null,
        upJitterMs: upJitter > 0 ? upJitter : null,
      ));

      return resObj;
    } catch (e) {
      if (_isCancelled || _activeSessionId != sessionId) {
        _reportCancelled(onProgress);
        return null;
      }
      VpnService.logStructured(
        'Критическая ошибка замера скорости',
        level: LogLevel.error,
        tag: 'SpeedTest',
        category: LogCategory.telemetry,
        fields: {'error': e.toString()},
      );
      return null;
    } finally {
      _closeClient(phaseClient);
    }
  }
}
