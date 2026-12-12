import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';
import '../../core/constants/app_colors.dart';
import '../../core/constants/app_constants.dart';
import '../../core/models/vpn_state.dart';
import '../../core/services/storage_service.dart';
import '../../core/services/update_service.dart';
import '../../core/services/vpn_service.dart';
import '../widgets/cyber_card.dart';
import 'import_screen.dart';
import 'logs_screen.dart';

class SettingsScreen extends StatefulWidget {
  const SettingsScreen({super.key});

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  String _routingMode = AppConstants.routeModeSmart;
  String _desktopMode = AppConstants.desktopModeTun;
  bool _adBlock = true;
  bool _autoConnect = false;
  bool _autoUpdate = true;
  bool _isApplyingTunnelSettings = false;
  UpdateState _updateState = UpdateService.state;
  StreamSubscription<UpdateState>? _updateSub;

  @override
  void initState() {
    super.initState();
    _routingMode = StorageService.getRoutingMode();
    _desktopMode = StorageService.getDesktopMode();
    _adBlock = StorageService.getAdBlock();
    _autoConnect = StorageService.getAutoConnect();
    _autoUpdate = StorageService.getAutoUpdate();
    _updateState = UpdateService.state;
    _updateSub = UpdateService.stateStream.listen((state) {
      if (mounted) {
        setState(() => _updateState = state);
      }
    });
  }

  @override
  void dispose() {
    _updateSub?.cancel();
    super.dispose();
  }

  Future<void> _reapplyTunnelIfRunning() async {
    if (!VpnService.status.isConnected || _isApplyingTunnelSettings) return;
    final cachedConfig = StorageService.getCachedConfig();
    if (cachedConfig == null || cachedConfig.isEmpty) return;

    _isApplyingTunnelSettings = true;
    final requestedDesktopMode = _desktopMode;
    try {
      await VpnService.stopTunnel();
      await Future.delayed(const Duration(milliseconds: 500));
      await VpnService.startTunnel(cachedConfig, routingMode: _routingMode);
      final actualDesktopMode = StorageService.getDesktopMode();
      if (mounted) {
        if (actualDesktopMode != _desktopMode) {
          setState(() => _desktopMode = actualDesktopMode);
        }
        final fellBackToProxy =
            requestedDesktopMode == AppConstants.desktopModeTun &&
            actualDesktopMode == AppConstants.desktopModeProxy;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              fellBackToProxy
                  ? 'Права администратора не получены, активен режим системного прокси'
                  : 'Настройки применены, туннель перезапущен',
            ),
            duration: Duration(seconds: fellBackToProxy ? 3 : 2),
          ),
        );
      }
    } finally {
      _isApplyingTunnelSettings = false;
    }
  }

  Future<void> _setRoutingMode(String mode) async {
    if (_routingMode == mode) return;
    setState(() => _routingMode = mode);
    await StorageService.setRoutingMode(mode);
    await _reapplyTunnelIfRunning();
  }

  Future<void> _toggleAdBlock(bool val) async {
    if (_adBlock == val) return;
    setState(() => _adBlock = val);
    await StorageService.setAdBlock(val);
    await _reapplyTunnelIfRunning();
  }

  Future<void> _setDesktopMode(String mode) async {
    if (_desktopMode == mode || _isApplyingTunnelSettings) return;
    setState(() => _desktopMode = mode);
    await StorageService.setDesktopMode(mode);
    await _reapplyTunnelIfRunning();
  }

  Future<void> _toggleAutoConnect(bool val) async {
    setState(() => _autoConnect = val);
    await StorageService.setAutoConnect(val);
  }

  Future<void> _toggleAutoUpdate(bool val) async {
    setState(() => _autoUpdate = val);
    await StorageService.setAutoUpdate(val);
    if (val && !_updateState.isBusy) {
      UpdateService.checkForUpdates();
    }
  }

  String _formatUpdateMb(int bytes) {
    return (bytes / (1024 * 1024)).toStringAsFixed(1);
  }

  Widget _buildUpdateActionButton() {
    final status = _updateState.status;
    final release = _updateState.availableRelease;

    if (status == UpdateStatus.checking ||
        status == UpdateStatus.downloading ||
        status == UpdateStatus.installing) {
      return OutlinedButton.icon(
        onPressed: null,
        icon: const SizedBox(
          width: 14,
          height: 14,
          child: CircularProgressIndicator(
            strokeWidth: 2,
            color: AppColors.cyberCyan,
          ),
        ),
        label: Text(
          status == UpdateStatus.checking
              ? 'ПРОВЕРКА ОБНОВЛЕНИЙ...'
              : (status == UpdateStatus.downloading
                  ? 'ЗАГРУЗКА ${(_updateState.progress * 100).round()}%...'
                  : 'УСТАНОВКА ОБНОВЛЕНИЯ...'),
          style: const TextStyle(
            fontSize: 11,
            fontWeight: FontWeight.bold,
            fontFamily: 'monospace',
          ),
        ),
        style: OutlinedButton.styleFrom(
          foregroundColor: AppColors.cyberCyan,
          disabledForegroundColor: AppColors.cyberCyan.withOpacity(0.8),
          side: BorderSide(color: AppColors.cyberCyan.withOpacity(0.45)),
          padding: const EdgeInsets.symmetric(vertical: 12),
          shape: const RoundedRectangleBorder(borderRadius: BorderRadius.zero),
        ),
      );
    }

    if (status == UpdateStatus.permissionRequired) {
      return OutlinedButton.icon(
        onPressed: () => UpdateService.openInstallPermissionSettings(),
        icon: const Icon(Icons.security_update_good_rounded, size: 16, color: AppColors.warning),
        label: const Text(
          'РАЗРЕШИТЬ УСТАНОВКУ ОБНОВЛЕНИЙ',
          style: TextStyle(fontSize: 11, fontWeight: FontWeight.bold, fontFamily: 'monospace'),
        ),
        style: OutlinedButton.styleFrom(
          foregroundColor: AppColors.warning,
          side: const BorderSide(color: AppColors.warning),
          padding: const EdgeInsets.symmetric(vertical: 12),
          shape: const RoundedRectangleBorder(borderRadius: BorderRadius.zero),
        ),
      );
    }

    if (status == UpdateStatus.readyToInstall && release != null) {
      return OutlinedButton.icon(
        onPressed: () => UpdateService.installDownloadedUpdate(),
        icon: const Icon(Icons.system_update_rounded, size: 16, color: AppColors.neonEmerald),
        label: Text(
          'УСТАНОВИТЬ ${release.displayVersion}',
          style: const TextStyle(fontSize: 11, fontWeight: FontWeight.bold, fontFamily: 'monospace'),
        ),
        style: OutlinedButton.styleFrom(
          foregroundColor: AppColors.neonEmerald,
          side: const BorderSide(color: AppColors.neonEmerald),
          padding: const EdgeInsets.symmetric(vertical: 12),
          shape: const RoundedRectangleBorder(borderRadius: BorderRadius.zero),
        ),
      );
    }

    if (status == UpdateStatus.available && release != null) {
      return OutlinedButton.icon(
        onPressed: () => UpdateService.downloadAndInstall(autoInstall: true),
        icon: const Icon(Icons.download_rounded, size: 16, color: AppColors.neonEmerald),
        label: Text(
          Platform.isIOS
              ? 'ОТКРЫТЬ РЕЛИЗ ${release.displayVersion}'
              : 'ОБНОВИТЬ ДО ${release.displayVersion}',
          style: const TextStyle(fontSize: 11, fontWeight: FontWeight.bold, fontFamily: 'monospace'),
        ),
        style: OutlinedButton.styleFrom(
          foregroundColor: AppColors.neonEmerald,
          side: const BorderSide(color: AppColors.neonEmerald),
          padding: const EdgeInsets.symmetric(vertical: 12),
          shape: const RoundedRectangleBorder(borderRadius: BorderRadius.zero),
        ),
      );
    }

    return OutlinedButton.icon(
      onPressed: () => UpdateService.checkForUpdates(manual: true),
      icon: const Icon(Icons.refresh_rounded, size: 16, color: AppColors.cyberCyan),
      label: const Text(
        'ПРОВЕРИТЬ ОБНОВЛЕНИЯ',
        style: TextStyle(fontSize: 11, fontWeight: FontWeight.bold, fontFamily: 'monospace'),
      ),
      style: OutlinedButton.styleFrom(
        foregroundColor: AppColors.cyberCyan,
        side: const BorderSide(color: AppColors.border),
        padding: const EdgeInsets.symmetric(vertical: 12),
        shape: const RoundedRectangleBorder(borderRadius: BorderRadius.zero),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.background,
      appBar: AppBar(
        backgroundColor: AppColors.voidDark,
        elevation: 0,
        title: const Text(
          'НАСТРОЙКИ СЕТИ',
          style: TextStyle(
            color: AppColors.textPrimary,
            fontSize: 14,
            fontWeight: FontWeight.bold,
            fontFamily: 'monospace',
            letterSpacing: 0.8,
          ),
        ),
        bottom: const PreferredSize(
          preferredSize: Size.fromHeight(1),
          child: Divider(height: 1, color: AppColors.border),
        ),
      ),
      body: ListView(
        padding: const EdgeInsets.all(16.0),
        children: [
          // Routing Section
          const Text(
            'РЕЖИМ МАРШРУТИЗАЦИИ',
            style: TextStyle(
              color: AppColors.cyberCyan,
              fontSize: 11,
              fontWeight: FontWeight.bold,
              fontFamily: 'monospace',
              letterSpacing: 0.6,
            ),
          ),
          const SizedBox(height: 8),

          CyberCard(
            padding: const EdgeInsets.all(12),
            child: Column(
              children: [
                RadioListTile<String>(
                  value: AppConstants.routeModeSmart,
                  groupValue: _routingMode,
                  onChanged: (v) => v != null ? _setRoutingMode(v) : null,
                  activeColor: AppColors.cyberCyan,
                  title: const Text(
                    'Умный режим (Рекомендуется)',
                    style: TextStyle(
                      color: AppColors.textPrimary,
                      fontSize: 13,
                      fontWeight: FontWeight.bold,
                      fontFamily: 'monospace',
                    ),
                  ),
                  subtitle: const Text(
                    'Российские ресурсы (.ru, банки, Госуслуги) идут напрямую без задержки. Зарубежные сервисы и AI идут через шлюз.',
                    style: TextStyle(color: AppColors.textMuted, fontSize: 11, fontFamily: 'monospace'),
                  ),
                ),
                const Divider(height: 1, color: AppColors.border),
                RadioListTile<String>(
                  value: AppConstants.routeModeAll,
                  groupValue: _routingMode,
                  onChanged: (v) => v != null ? _setRoutingMode(v) : null,
                  activeColor: AppColors.cyberCyan,
                  title: const Text(
                    'Полный туннель',
                    style: TextStyle(
                      color: AppColors.textPrimary,
                      fontSize: 13,
                      fontWeight: FontWeight.bold,
                      fontFamily: 'monospace',
                    ),
                  ),
                  subtitle: const Text(
                    '100% трафика устройства направляется через зашифрованный шлюз в дата-центре.',
                    style: TextStyle(color: AppColors.textMuted, fontSize: 11, fontFamily: 'monospace'),
                  ),
                ),
              ],
            ),
          ),

          const SizedBox(height: 20),

          const Text(
            'ФИЛЬТРАЦИЯ ТРАФИКА',
            style: TextStyle(
              color: AppColors.cyberCyan,
              fontSize: 11,
              fontWeight: FontWeight.bold,
              fontFamily: 'monospace',
              letterSpacing: 0.6,
            ),
          ),
          const SizedBox(height: 8),

          CyberCard(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            child: SwitchListTile(
              value: _adBlock,
              onChanged: _toggleAdBlock,
              activeColor: AppColors.cyberCyan,
              title: const Text(
                'Блокировка рекламы и трекеров',
                style: TextStyle(
                  color: AppColors.textPrimary,
                  fontSize: 13,
                  fontWeight: FontWeight.bold,
                  fontFamily: 'monospace',
                ),
              ),
              subtitle: const Text(
                'Отсекает рекламные и аналитические домены на DNS-уровне (OISD), ускоряя загрузку сайтов. Отключите при проблемах со ссылками.',
                style: TextStyle(color: AppColors.textMuted, fontSize: 11, fontFamily: 'monospace'),
              ),
            ),
          ),

          const SizedBox(height: 20),

          // Desktop Network Mode Section (macOS & Windows)
          if (Platform.isMacOS || Platform.isWindows) ...[
            Text(
              Platform.isMacOS ? 'РЕЖИМ СЕТИ MACOS' : 'РЕЖИМ СЕТИ WINDOWS',
              style: const TextStyle(
                color: AppColors.cyberCyan,
                fontSize: 11,
                fontWeight: FontWeight.bold,
                fontFamily: 'monospace',
                letterSpacing: 0.6,
              ),
            ),
            const SizedBox(height: 8),

            CyberCard(
              padding: const EdgeInsets.all(12),
              child: Column(
                children: [
                  RadioListTile<String>(
                    value: AppConstants.desktopModeTun,
                    groupValue: _desktopMode,
                    onChanged: (v) => v != null ? _setDesktopMode(v) : null,
                    activeColor: AppColors.cyberCyan,
                    title: const Text(
                      'VPN (TUN) — Вся система (как в Hiddify)',
                      style: TextStyle(
                        color: AppColors.textPrimary,
                        fontSize: 13,
                        fontWeight: FontWeight.bold,
                        fontFamily: 'monospace',
                      ),
                    ),
                    subtitle: Text(
                      Platform.isMacOS
                          ? '100% сетевого трафика (все программы, терминал, мессенджеры, игры, DNS) направляется через защищенный VPN-адаптер. При первом подключении запрашивает подтверждение паролем администратора.'
                          : '100% сетевого трафика (все программы, терминал, мессенджеры, игры, DNS) направляется через защищенный Wintun VPN-адаптер. Запрашивает права администратора (UAC).',
                      style: const TextStyle(color: AppColors.textMuted, fontSize: 11, fontFamily: 'monospace'),
                    ),
                  ),
                  const Divider(height: 1, color: AppColors.border),
                  RadioListTile<String>(
                    value: AppConstants.desktopModeProxy,
                    groupValue: _desktopMode,
                    onChanged: (v) => v != null ? _setDesktopMode(v) : null,
                    activeColor: AppColors.cyberCyan,
                    title: const Text(
                      'Системный прокси — Только браузер',
                      style: TextStyle(
                        color: AppColors.textPrimary,
                        fontSize: 13,
                        fontWeight: FontWeight.bold,
                        fontFamily: 'monospace',
                      ),
                    ),
                    subtitle: const Text(
                      'Перенаправляет только браузеры и приложения, использующие системные настройки HTTP/SOCKS прокси. Не требует прав администратора.',
                      style: TextStyle(color: AppColors.textMuted, fontSize: 11, fontFamily: 'monospace'),
                    ),
                  ),
                ],
              ),
            ),

            const SizedBox(height: 20),
          ],

          // Startup & Service Options
          const Text(
            'ПОВЕДЕНИЕ ПРИЛОЖЕНИЯ',
            style: TextStyle(
              color: AppColors.cyberCyan,
              fontSize: 11,
              fontWeight: FontWeight.bold,
              fontFamily: 'monospace',
              letterSpacing: 0.6,
            ),
          ),
          const SizedBox(height: 8),

          CyberCard(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            child: Column(
              children: [
                SwitchListTile(
                  value: _autoConnect,
                  onChanged: _toggleAutoConnect,
                  activeColor: AppColors.cyberCyan,
                  title: const Text(
                    'Автоподключение',
                    style: TextStyle(
                      color: AppColors.textPrimary,
                      fontSize: 13,
                      fontWeight: FontWeight.bold,
                      fontFamily: 'monospace',
                    ),
                  ),
                  subtitle: const Text(
                    'Автоматически запускать шлюз при открытии приложения',
                    style: TextStyle(color: AppColors.textMuted, fontSize: 11, fontFamily: 'monospace'),
                  ),
                ),
                const Divider(height: 1, color: AppColors.border),
                SwitchListTile(
                  value: _autoUpdate,
                  onChanged: _toggleAutoUpdate,
                  activeColor: AppColors.cyberCyan,
                  title: const Text(
                    'Автообновление',
                    style: TextStyle(
                      color: AppColors.textPrimary,
                      fontSize: 13,
                      fontWeight: FontWeight.bold,
                      fontFamily: 'monospace',
                    ),
                  ),
                  subtitle: const Text(
                    'Автоматически скачивать и устанавливать новые версии с GitHub при появлении релиза',
                    style: TextStyle(color: AppColors.textMuted, fontSize: 11, fontFamily: 'monospace'),
                  ),
                ),
              ],
            ),
          ),

          const SizedBox(height: 20),

          // Updates Section
          const Text(
            'ОБНОВЛЕНИЕ ПРИЛОЖЕНИЯ',
            style: TextStyle(
              color: AppColors.cyberCyan,
              fontSize: 11,
              fontWeight: FontWeight.bold,
              fontFamily: 'monospace',
              letterSpacing: 0.6,
            ),
          ),
          const SizedBox(height: 8),

          CyberCard(
            padding: const EdgeInsets.all(14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Text(
                      'Текущая версия: ${AppConstants.displayVersion}',
                      style: const TextStyle(
                        color: AppColors.textPrimary,
                        fontSize: 12,
                        fontWeight: FontWeight.bold,
                        fontFamily: 'monospace',
                      ),
                    ),
                    if (_updateState.availableRelease != null)
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                        decoration: BoxDecoration(
                          color: AppColors.neonEmerald.withOpacity(0.14),
                          border: Border.all(color: AppColors.neonEmerald.withOpacity(0.6)),
                        ),
                        child: Text(
                          _updateState.availableRelease!.displayVersion,
                          style: const TextStyle(
                            color: AppColors.neonEmerald,
                            fontSize: 10,
                            fontWeight: FontWeight.bold,
                            fontFamily: 'monospace',
                          ),
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: 6),
                Text(
                  _updateState.errorMessage ??
                      _updateState.message ??
                      (_autoUpdate
                          ? 'Автоматическая проверка обновлений GitHub включена'
                          : 'Автообновление отключено — проверка только вручную'),
                  style: TextStyle(
                    color: _updateState.status == UpdateStatus.error
                        ? AppColors.error
                        : (_updateState.status == UpdateStatus.permissionRequired
                            ? AppColors.warning
                            : AppColors.textMuted),
                    fontSize: 11,
                    fontFamily: 'monospace',
                  ),
                ),
                if (_updateState.status == UpdateStatus.downloading) ...[
                  const SizedBox(height: 10),
                  LinearProgressIndicator(
                    value: _updateState.totalBytes > 0 ? _updateState.progress : null,
                    backgroundColor: AppColors.voidBlack,
                    valueColor: const AlwaysStoppedAnimation<Color>(AppColors.cyberCyan),
                    minHeight: 4,
                  ),
                  if (_updateState.totalBytes > 0) ...[
                    const SizedBox(height: 4),
                    Text(
                      '${_formatUpdateMb(_updateState.downloadedBytes)} / ${_formatUpdateMb(_updateState.totalBytes)} MB',
                      textAlign: TextAlign.right,
                      style: const TextStyle(
                        color: AppColors.textSecondary,
                        fontSize: 10,
                        fontFamily: 'monospace',
                      ),
                    ),
                  ],
                ],
                const SizedBox(height: 12),
                _buildUpdateActionButton(),
              ],
            ),
          ),

          const SizedBox(height: 20),

          // Diagnostics & Logs Section
          const Text(
            'ДИАГНОСТИКА И ЛОГИ СЕТИ',
            style: TextStyle(
              color: AppColors.cyberCyan,
              fontSize: 11,
              fontWeight: FontWeight.bold,
              fontFamily: 'monospace',
              letterSpacing: 0.6,
            ),
          ),
          const SizedBox(height: 8),

          CyberCard(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
            child: ListTile(
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.terminal_rounded, color: AppColors.cyberCyan, size: 24),
              title: Text(
                Platform.isAndroid
                    ? 'Терминал логов ядра и Android'
                    : (Platform.isMacOS
                        ? 'Терминал логов ядра и macOS'
                        : (Platform.isWindows
                            ? 'Терминал логов ядра и Windows'
                            : 'Терминал логов ядра и системы')),
                style: const TextStyle(
                  color: AppColors.textPrimary,
                  fontSize: 13,
                  fontWeight: FontWeight.bold,
                  fontFamily: 'monospace',
                ),
              ),
              subtitle: Text(
                Platform.isAndroid || Platform.isIOS
                    ? 'Просмотр журнала работы sing-box (libbox), сетевых интерфейсов, DNS и ошибок соединения.'
                    : 'Просмотр журнала работы sing-box, сетевых интерфейсов, DNS и ошибок соединения.',
                style: const TextStyle(color: AppColors.textMuted, fontSize: 11, fontFamily: 'monospace'),
              ),
              trailing: const Icon(Icons.arrow_forward_ios_rounded, color: AppColors.cyberCyan, size: 14),
              onTap: () {
                Navigator.of(context).push(
                  MaterialPageRoute(builder: (context) => const LogsScreen()),
                );
              },
            ),
          ),

          const SizedBox(height: 20),

          // Profile Management
          const Text(
            'УПРАВЛЕНИЕ ПОДПИСКОЙ',
            style: TextStyle(
              color: AppColors.cyberCyan,
              fontSize: 11,
              fontWeight: FontWeight.bold,
              fontFamily: 'monospace',
              letterSpacing: 0.6,
            ),
          ),
          const SizedBox(height: 8),

          CyberCard(
            padding: const EdgeInsets.all(14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                OutlinedButton.icon(
                  onPressed: () {
                    Navigator.of(context).push(
                      MaterialPageRoute(builder: (context) => const ImportScreen()),
                    );
                  },
                  icon: const Icon(Icons.key_rounded, size: 16, color: AppColors.cyberCyan),
                  label: const Text(
                    'СМЕНИТЬ ТОКЕН ПОДПИСКИ',
                    style: TextStyle(fontSize: 11, fontWeight: FontWeight.bold, fontFamily: 'monospace'),
                  ),
                  style: OutlinedButton.styleFrom(
                    foregroundColor: AppColors.cyberCyan,
                    side: const BorderSide(color: AppColors.border),
                    padding: const EdgeInsets.symmetric(vertical: 12),
                    shape: const RoundedRectangleBorder(borderRadius: BorderRadius.zero),
                  ),
                ),
                const SizedBox(height: 10),
                OutlinedButton.icon(
                  onPressed: () async {
                    final confirm = await showDialog<bool>(
                      context: context,
                      builder: (ctx) => AlertDialog(
                        backgroundColor: AppColors.surface,
                        title: const Text('Сбросить профиль?', style: TextStyle(color: Colors.white, fontFamily: 'monospace')),
                        content: const Text('Все сохраненные данные подписки будут очищены.', style: TextStyle(color: AppColors.textSecondary, fontFamily: 'monospace')),
                        actions: [
                          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('ОТМЕНА', style: TextStyle(color: AppColors.textMuted))),
                          TextButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('СБРОСИТЬ', style: TextStyle(color: AppColors.error))),
                        ],
                      ),
                    );
                    if (confirm == true) {
                      await StorageService.clearAll();
                      if (context.mounted) Navigator.pop(context);
                    }
                  },
                  icon: const Icon(Icons.delete_outline_rounded, size: 16, color: AppColors.error),
                  label: const Text(
                    'ОЧИСТИТЬ ДАННЫЕ И ВЫЙТИ',
                    style: TextStyle(fontSize: 11, fontWeight: FontWeight.bold, fontFamily: 'monospace'),
                  ),
                  style: OutlinedButton.styleFrom(
                    foregroundColor: AppColors.error,
                    side: const BorderSide(color: AppColors.error),
                    padding: const EdgeInsets.symmetric(vertical: 12),
                    shape: const RoundedRectangleBorder(borderRadius: BorderRadius.zero),
                  ),
                ),
              ],
            ),
          ),

          const SizedBox(height: 20),

          // About & Support
          CyberCard(
            padding: const EdgeInsets.all(14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'linkpc Client ${AppConstants.displayVersion}',
                  style: const TextStyle(color: AppColors.textPrimary, fontWeight: FontWeight.bold, fontFamily: 'monospace'),
                ),
                const SizedBox(height: 4),
                Text(
                  Platform.isAndroid || Platform.isIOS
                      ? 'Ядро: sing-box (libbox core) • VLESS + XHTTP'
                      : 'Ядро: sing-box • VLESS + XHTTP',
                  style: const TextStyle(color: AppColors.textMuted, fontSize: 11, fontFamily: 'monospace'),
                ),
                const SizedBox(height: 12),
                InkWell(
                  onTap: () async {
                    final uri = Uri.parse(AppConstants.supportTelegram);
                    if (await canLaunchUrl(uri)) launchUrl(uri);
                  },
                  child: const Row(
                    children: [
                      Icon(Icons.support_agent_rounded, size: 16, color: AppColors.cyberCyan),
                      SizedBox(width: 8),
                      Text(
                        'Поддержка в Telegram: @InfinitySupport',
                        style: TextStyle(color: AppColors.cyberCyan, fontSize: 11.5, fontFamily: 'monospace'),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
