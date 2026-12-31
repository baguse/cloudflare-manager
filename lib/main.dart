import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:window_manager/window_manager.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'api_key_gen.dart';
import 'port_scanner.dart';
import 'settings_screen.dart';
import 'dns_editor_screen.dart';
import 'webhook_screen.dart';
import 'rate_alert_screen.dart';
import 'backup_restore_screen.dart';
import 'webhook_service.dart';
import 'rate_alert_service.dart';
import 'daemon/events.dart';
import 'daemon/daemon.dart' as daemon_mod;
import 'cloudflared_service.dart';
import 'cloudflare_service.dart';
import 'tunnel_operations.dart';
import 'tunnel_health.dart';
import 'latency_sparkline.dart';
import 'tunnel_heatmap.dart';
import 'tunnel_watcher.dart';
import 'http_inspector.dart';
import 'har_exporter.dart';
import 'tray_service.dart';
import 'tunnel_service_manager.dart';
import 'daemon/ipc_client.dart';
import 'app_storage.dart';
import 'machine_identity.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:brotli/brotli.dart';

const _debugPrint = !bool.fromEnvironment('dart.vm.product');

void _log(String msg) {
  if (_debugPrint) print(msg);
}

void main(List<String> args) async {
  // Filter out macOS Finder process serial number arguments (-psn_0_...)
  final cleanArgs = args.where((a) => !a.startsWith('-psn_')).toList();
  final startHidden = cleanArgs.contains('--hidden');

  // Headless daemon start
  if (cleanArgs.contains('daemon') && cleanArgs.contains('start')) {
    await _runDaemonOnly();
    return;
  }

  // CLI-only commands — no GUI
  final cliCommands = [
    'status',
    'start',
    'stop',
    'restart',
    'api-key',
    'install-service',
    'uninstall-service',
    'daemon',
    'tunnel',
    'service',
    '--version',
    '-v',
    'help',
    '--help',
  ];

  if (cleanArgs.isNotEmpty && !cleanArgs.contains('--hidden')) {
    final cmd = cleanArgs.first;
    if (cliCommands.contains(cmd)) {
      await _handleCli(cleanArgs);
      return;
    }
  }

  // GUI mode — needs Flutter engine
  WidgetsFlutterBinding.ensureInitialized();

  final window = WindowManager.instance.getCurrent();
  if (window != null) {
    window.title = 'Cloudflare Manager';
    window.setSize(const Size(1280, 720).toNative(), false);
    window.minimumSize = const Size(900, 600).toNative();
    window.center();
    if (startHidden) {
      window.hide();
    } else {
      window.show();
      window.focus();
    }
  }

  runApp(const CloudflareManagerApp());
}

Future<void> _runDaemonOnly() async {
  final home = Platform.environment['HOME'] ?? '/tmp';
  final configPath = '$home/.cloudflared/app-tunnels.json';

  final daemon = daemon_mod.CloudflareDaemon(
    configPath: configPath,
    onEvent: (event) {},
  );

  ProcessSignal.sigterm.watch().listen((_) {
    print('\n[cli] Received SIGTERM, shutting down...');
    daemon.stop().then((_) => exit(0));
  });

  ProcessSignal.sigint.watch().listen((_) {
    print('\n[cli] Received SIGINT, shutting down...');
    daemon.stop().then((_) => exit(0));
  });

  await daemon.start();
  print('[cli] Daemon running. Press Ctrl+C to stop.');

  // start() returns once bound; block until shutdown to keep the isolate alive.
  await daemon.waitForShutdown();
}

Future<void> _handleCli(List<String> args) async {
  final home = Platform.environment['HOME'] ?? '/tmp';
  final cmd = args.first;

  switch (cmd) {
    case 'status':
      await _cliStatus();
      break;

    case 'start':
      await _runDaemonOnly();
      break;

    case 'stop':
      await _cliStop();
      break;

    case 'restart':
      await _cliStop();
      await Future.delayed(const Duration(seconds: 1));
      await _runDaemonOnly();
      break;

    case 'daemon':
      final sub = args.length > 1 ? args[1] : '';
      if (sub == 'start') {
        await _runDaemonOnly();
      } else if (sub == 'stop') {
        await _cliStop();
      } else if (sub == 'status') {
        await _cliStatus();
      } else {
        print('Usage: cloudflare-manager daemon <start|stop|status>');
      }
      break;

    case 'tunnel':
      final sub = args.length > 1 ? args[1] : 'list';
      if (sub == 'logs') {
        final tunnelId = args.length > 2 ? args[2] : null;
        if (tunnelId == null) {
          print('Usage: cloudflare-manager tunnel logs <tunnel-id>');
          break;
        }
        final client = DaemonClient();
        if (await client.connect()) {
          final result = await client.getTunnelLogs(tunnelId);
          client.disconnect();
          if (result['ok'] == true) {
            final logs = result['logs'] as List? ?? [];
            for (final l in logs) print(l);
          } else {
            print('Error: ${result['error']}');
          }
        } else {
          print('Daemon: not running');
        }
      } else {
        final client = DaemonClient();
        if (await client.connect()) {
          final result = await client.getTunnelList();
          client.disconnect();
          if (result['ok'] == true) {
            final tunnels = result['tunnels'] as List? ?? [];
            if (tunnels.isEmpty) {
              print('No tunnels managed by daemon.');
            } else {
              print('Managed tunnels:');
              for (final t in tunnels) {
                print('  ${t['tunnelId']}: ${t['state']} (${t['hostname']}:${t['port']})');
              }
            }
          }
        } else {
          print('Daemon: not running');
        }
      }
      break;

    case 'api-key':
      final keyFile = File('$home/.cloudflared/api-key');
      if (args.length > 1 && args[1] == 'regen') {
        final newKey = generateApiKey();
        await keyFile.parent.create(recursive: true);
        await keyFile.writeAsString(newKey);
        print('API key regenerated: $newKey');
      } else if (await keyFile.exists()) {
        print((await keyFile.readAsString()).trim());
      } else {
        print('No API key. Start the daemon first.');
      }
      break;

    case 'install-service':
      await _cliInstallService(home);
      break;

    case 'uninstall-service':
      await _cliUninstallService(home);
      break;

    case 'service':
      final sub = args.length > 1 ? args[1] : '';
      if (sub == 'install') {
        await _cliInstallService(home);
      } else if (sub == 'uninstall') {
        await _cliUninstallService(home);
      } else if (sub == 'status') {
        await _cliServiceStatus(home);
      } else {
        print('Usage: cloudflare-manager service <install|uninstall|status>');
      }
      break;

    case '--version':
    case '-v':
      print('cloudflare-manager v1.0.0');
      break;

    case 'help':
    case '--help':
      _printHelp();
      return;

    default:
      print('Unknown command: $cmd');
      _printHelp();
      return;
  }
  exit(0);
}

Future<void> _cliStatus() async {
  final client = DaemonClient();
  if (await client.connect()) {
    final result = await client.send('status');
    if (result['ok'] == true) {
      final tunnels = result['tunnels'] as List? ?? [];
      print('Daemon: running, ${tunnels.length} tunnel(s)');
      for (final t in tunnels) {
        print('  ${t['tunnelId']}: ${t['state']} (${t['hostname']}:${t['port']})');
      }
    }
    client.disconnect();
  } else {
    print('Daemon: not running');
  }
}

Future<void> _cliStop() async {
  final client = DaemonClient();
  if (await client.connect()) {
    final result = await client.shutdown();
    client.disconnect();
    if (result['ok'] == true) {
      print('Daemon stopped.');
    } else {
      print('Failed to stop daemon: ${result['error']}');
    }
  } else {
    print('Daemon: not running');
  }
}

Future<void> _cliInstallService(String home) async {
  final exe = Platform.resolvedExecutable;
  if (Platform.isMacOS) {
    final dir = Directory('$home/Library/LaunchAgents');
    if (!await dir.exists()) await dir.create(recursive: true);
    final file = File('${dir.path}/com.cloudflare.manager.daemon.plist');
    await file.writeAsString('''<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.cloudflare.manager.daemon</string>
    <key>ProgramArguments</key>
    <array>
        <string>$exe</string>
        <string>daemon</string>
        <string>start</string>
    </array>
    <key>EnvironmentVariables</key>
    <dict>
        <key>HOME</key>
        <string>$home</string>
        <key>PATH</key>
        <string>/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin:$home/.cloudflared</string>
    </dict>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <true/>
    <key>StandardOutPath</key>
    <string>/tmp/cloudflare-manager-daemon.log</string>
    <key>StandardErrorPath</key>
    <string>/tmp/cloudflare-manager-daemon.err</string>
</dict>
</plist>
''');
    final uidResult = await Process.run('id', ['-u']);
    final uid = uidResult.stdout.toString().trim().isNotEmpty ? uidResult.stdout.toString().trim() : '501';
    final domain = 'gui/$uid';

    await Process.run('launchctl', ['bootout', '$domain/com.cloudflare.manager.daemon']);
    await Process.run('launchctl', ['unload', '-w', file.path]);
    final bootResult = await Process.run('launchctl', ['bootstrap', domain, file.path]);
    if (bootResult.exitCode != 0) {
      await Process.run('launchctl', ['load', '-w', file.path]);
    }
    print('User service installed and started (launchd).');
  } else if (Platform.isLinux) {
    final serviceDir = '$home/.config/systemd/user';
    await Directory(serviceDir).create(recursive: true);
    final file = File('$serviceDir/cloudflare-manager.service');
    await file.writeAsString('''
[Unit]
Description=Cloudflare Tunnel Manager
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=$exe daemon start
Restart=always
RestartSec=5
Environment=HOME=$home
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=default.target
''');
    await Process.run('systemctl', ['--user', 'daemon-reload']);
    await Process.run('systemctl', ['--user', 'enable', 'cloudflare-manager']);
    await Process.run('systemctl', ['--user', 'start', 'cloudflare-manager']);
    print('User service enabled and started (systemd).');
  } else {
    print('Unsupported platform for service installation.');
  }
}

Future<void> _cliUninstallService(String home) async {
  if (Platform.isMacOS) {
    final uidResult = await Process.run('id', ['-u']);
    final uid = uidResult.stdout.toString().trim().isNotEmpty ? uidResult.stdout.toString().trim() : '501';
    final domain = 'gui/$uid';

    await Process.run('launchctl', ['bootout', '$domain/com.cloudflare.manager.daemon']);
    final file = File('$home/Library/LaunchAgents/com.cloudflare.manager.daemon.plist');
    if (await file.exists()) {
      await Process.run('launchctl', ['unload', '-w', file.path]);
      await file.delete();
    }
    print('User service removed.');
  } else if (Platform.isLinux) {
    await Process.run('systemctl', ['--user', 'stop', 'cloudflare-manager']);
    await Process.run('systemctl', ['--user', 'disable', 'cloudflare-manager']);
    final file = File('$home/.config/systemd/user/cloudflare-manager.service');
    if (await file.exists()) await file.delete();
    await Process.run('systemctl', ['--user', 'daemon-reload']);
    print('User service removed.');
  } else {
    print('Unsupported platform for service uninstallation.');
  }
}

Future<void> _cliServiceStatus(String home) async {
  if (Platform.isMacOS) {
    final file = File('$home/Library/LaunchAgents/com.cloudflare.manager.daemon.plist');
    if (!await file.exists()) {
      print('Service: not installed');
      return;
    }
    final uidResult = await Process.run('id', ['-u']);
    final uid = uidResult.stdout.toString().trim().isNotEmpty ? uidResult.stdout.toString().trim() : '501';
    final domain = 'gui/$uid';

    final result = await Process.run('launchctl', ['print', '$domain/com.cloudflare.manager.daemon']);
    final running = result.exitCode == 0;
    print('Service: ${running ? "running (loaded)" : "installed (not running)"}');
  } else if (Platform.isLinux) {
    final result = await Process.run('systemctl', ['--user', 'is-active', 'cloudflare-manager']);
    final status = result.stdout.toString().trim();
    print('Service: $status');
  } else {
    print('Unsupported platform for service status.');
  }
}

void _printHelp() {
  print('Cloudflare Tunnel Manager');
  print('');
  print('Usage: cloudflare-manager [command]');
  print('');
  print('Commands:');
  print('  status             Show daemon status and tunnel count');
  print('  start              Start headless daemon');
  print('  stop               Stop running daemon');
  print('  restart            Restart daemon');
  print('  api-key [regen]    Show or regenerate HTTP API key');
  print('  install-service    Install auto-start service (launchd on macOS, systemd on Linux)');
  print('  uninstall-service  Remove auto-start service');
  print('  daemon <cmd>       Manage daemon (start|stop|status)');
  print('  tunnel <cmd>       Manage tunnels (list|logs)');
  print('  service <cmd>      Manage service (install|uninstall|status)');
  print('  --version, -v      Show version');
  print('');
  print('No args launches the GUI.');
  exit(0);
}


class _RefreshTunnelsIntent extends Intent {
  const _RefreshTunnelsIntent();
}
class _RefreshPortsIntent extends Intent {
  const _RefreshPortsIntent();
}
class _CloseDialogIntent extends Intent {
  const _CloseDialogIntent();
}

class CloudflareManagerApp extends StatefulWidget {
  const CloudflareManagerApp({super.key});

  @override
  State<CloudflareManagerApp> createState() => _CloudflareManagerAppState();
}

class _CloudflareManagerAppState extends State<CloudflareManagerApp> {
  bool _isDarkMode = true;

  @override
  void initState() {
    super.initState();
    AppStorage.instance.read(key: 'theme_mode').then((v) {
      if (mounted) setState(() => _isDarkMode = v != 'light');
    });
  }

  void _toggleTheme() {
    setState(() => _isDarkMode = !_isDarkMode);
    AppStorage.instance.write(key: 'theme_mode', value: _isDarkMode ? 'dark' : 'light');
  }

  @override
  Widget build(BuildContext context) {
    return CallbackShortcuts(
      bindings: <ShortcutActivator, VoidCallback>{
        const SingleActivator(LogicalKeyboardKey.keyR, control: true): () =>
            Actions.maybeInvoke(context, const _RefreshTunnelsIntent()),
        const SingleActivator(LogicalKeyboardKey.keyR, meta: true): () =>
            Actions.maybeInvoke(context, const _RefreshTunnelsIntent()),
        const SingleActivator(LogicalKeyboardKey.f5): () =>
            Actions.maybeInvoke(context, const _RefreshTunnelsIntent()),
        const SingleActivator(LogicalKeyboardKey.keyR, control: true, shift: true): () =>
            Actions.maybeInvoke(context, const _RefreshPortsIntent()),
        const SingleActivator(LogicalKeyboardKey.keyR, meta: true, shift: true): () =>
            Actions.maybeInvoke(context, const _RefreshPortsIntent()),
        const SingleActivator(LogicalKeyboardKey.escape): () =>
            Actions.maybeInvoke(context, const _CloseDialogIntent()),
      },
      child: Actions(
        actions: <Type, Action<Intent>>{
          _RefreshTunnelsIntent: CallbackAction<_RefreshTunnelsIntent>(
            onInvoke: (_) {
              var state = context.findAncestorStateOfType<State<DashboardScreen>>();
              if (state != null && state.mounted) {
                (state as dynamic)._fetchRemoteTunnels();
              }
              return null;
            },
          ),
          _RefreshPortsIntent: CallbackAction<_RefreshPortsIntent>(
            onInvoke: (_) {
              var state = context.findAncestorStateOfType<State<DashboardScreen>>();
              if (state != null && state.mounted) {
                (state as dynamic)._fetchPorts();
              }
              return null;
            },
          ),
          _CloseDialogIntent: CallbackAction<_CloseDialogIntent>(
            onInvoke: (_) {
              final nav = Navigator.of(context);
              if (nav.canPop()) nav.pop();
              return null;
            },
          ),
        },
        child: MaterialApp(
          title: 'Cloudflare Tunnel Manager',
          debugShowCheckedModeBanner: false,
          themeMode: _isDarkMode ? ThemeMode.dark : ThemeMode.light,
          darkTheme: ThemeData(
            brightness: Brightness.dark,
            scaffoldBackgroundColor: const Color(0xFF0F172A),
            colorScheme: const ColorScheme.dark(
              primary: Color(0xFFF6821F), // Cloudflare Orange
              surface: Color(0xFF1E293B),
              background: Color(0xFF0F172A),
            ),
            appBarTheme: const AppBarTheme(
              backgroundColor: Colors.transparent,
              elevation: 0,
            ),
            useMaterial3: true,
          ),
          theme: ThemeData(
            brightness: Brightness.light,
            scaffoldBackgroundColor: const Color(0xFFF5F5F5),
            colorScheme: const ColorScheme.light(
              primary: Color(0xFFE07000),
              surface: Color(0xFFFFFFFF),
            ),
            appBarTheme: const AppBarTheme(
              backgroundColor: Colors.transparent,
              elevation: 0,
              foregroundColor: Colors.black87,
            ),
            cardTheme: const CardThemeData(
              color: Colors.white,
              elevation: 4,
            ),
            useMaterial3: true,
          ),
          home: DashboardScreen(toggleTheme: _toggleTheme, isDarkMode: _isDarkMode),
        ),
      ),
    );
  }
}

Color _cardBg(BuildContext context) =>
    Theme.of(context).brightness == Brightness.dark
        ? const Color(0xFF1E293B) : Colors.white;

Color _panelBg(BuildContext context) =>
    Theme.of(context).brightness == Brightness.dark
        ? const Color(0xFF0F172A) : const Color(0xFFF5F5F5);

Color _borderColor(BuildContext context) =>
    Theme.of(context).brightness == Brightness.dark
        ? const Color(0xFF334155) : const Color(0xFFE0E0E0);

Color _textPrimary(BuildContext context) =>
    Theme.of(context).brightness == Brightness.dark
        ? Colors.white : Colors.black87;

enum _AppPage { dashboard, dnsEditor, webhooks, rateAlerts, backupRestore, settings }

class DashboardScreen extends StatefulWidget {
  final VoidCallback? toggleTheme;
  final bool isDarkMode;

  const DashboardScreen({super.key, this.toggleTheme, this.isDarkMode = true});

  @override
  State<DashboardScreen> createState() => _DashboardScreenState();
}

class _DashboardScreenState extends State<DashboardScreen> {
  _AppPage _currentPage = _AppPage.dashboard;
  List<OpenPort> _openPorts = [];
  List<ActiveTunnel> _activeTunnels = [];
  List<Map<String, dynamic>> _remoteTunnels = [];
  final Set<String> _busyTunnelIds = {};
  Map<String, Map<String, String>> _tunnelConfigs = {}; // tunnelId -> {hostname, service}
  Map<String, OpenPort> _tunnelLocalProcess = {};
  Map<int, OpenPort> _pidToLocalProcess = {};
  Map<int, int> _pidToTunnelPort = {};
  Map<int, String> _pidToTunnelLabel = {};
  List<TunnelInfo> _runningTunnels = [];
  Map<String, TunnelHealth> _tunnelHealth = {};
  final Map<String, List<int>> _tunnelHealthHistory = {};
  final Map<String, Map<String, int>> _tunnelActivity = {};
  bool _isCheckingHealth = false;
  HttpInspector? _inspector;
  StreamSubscription<CapturedRequest>? _inspectorSub;
  final TunnelWatcher _watcher = TunnelWatcher();
  StreamSubscription<WatcherEvent>? _watcherSub;
  StreamSubscription<void>? _showWindowSub;
  bool _isLoadingPorts = true;
  bool _isLoadingRemoteTunnels = false;
  bool _isFetchingTunnels = false;
  int _hiddenRefreshTick = 0;
  bool _isCloudflaredInstalled = false;
  Timer? _refreshTimer;
  Timer? _connectivityTimer;
  Set<int> _previousPorts = {};
  Set<int> _offeredPorts = {};
  int? _autoBindMinPort;
  int? _autoBindMaxPort;
  bool _isDaemonRunning = false;
  bool _isDaemonInstalled = false;
  bool _isDaemonLoading = false;
  final DaemonClient _daemonClient = DaemonClient();
  final _appStorage = AppStorage.instance;

  Future<Map<String, dynamic>> _ipcDaemon(String cmd, {Map<String, dynamic>? args}) async {
    final client = DaemonClient();
    if (!await client.connect()) return {'ok': false, 'error': 'Daemon not reachable'};
    final result = await client.send(cmd, args: args);
    client.disconnect();
    return result;
  }

  final _portsSearchController = TextEditingController();
  final _tunnelsSearchController = TextEditingController();
  final _inspectorSearchController = TextEditingController();
  String _portsSearchQuery = '';
  String _tunnelsSearchQuery = '';
  String _inspectorSearchQuery = '';
  String? _selectedTunnelTag;
  String _selectedMachineFilter = 'all';

  @override
  void initState() {
    super.initState();
    TrayService.instance.init();
    _showWindowSub = TrayService.instance.onShowWindow.listen((_) {
      _fetchPorts();
      _fetchRemoteTunnels(silent: true);
      _checkDaemonStatus();
      _checkTunnelConnectivity(silent: true);
    });
    _checkCloudflared();
    _checkDaemonStatus();
    _fetchPorts();
    _restoreInspector();
    _bootstrap();
    _loadPortRange();
    RateAlertService.instance.loadAlerts().then((_) => RateAlertService.instance.startChecker());
    _refreshTimer = Timer.periodic(const Duration(seconds: 10), (timer) {
      final visible = WindowManager.instance.getCurrent()?.isVisible ?? true;
      if (!visible) {
        // When hidden in tray, only do lightweight port scan every 30s for auto-bind notifications
        _hiddenRefreshTick++;
        if (_hiddenRefreshTick % 3 == 0) {
          _fetchPorts();
        }
        return;
      }
      _fetchPorts();
      _fetchRemoteTunnels(silent: true);
      _checkDaemonStatus();
    });
    _connectivityTimer = Timer.periodic(const Duration(seconds: 30), (timer) {
      final visible = WindowManager.instance.getCurrent()?.isVisible ?? true;
      if (!visible) return;
      _checkTunnelConnectivity(silent: true);
    });

    _portsSearchController.addListener(() {
      setState(() => _portsSearchQuery = _portsSearchController.text.toLowerCase());
    });
    _tunnelsSearchController.addListener(() {
      setState(() => _tunnelsSearchQuery = _tunnelsSearchController.text.toLowerCase());
    });
    _inspectorSearchController.addListener(() {
      setState(() => _inspectorSearchQuery = _inspectorSearchController.text.toLowerCase());
    });
  }

  Future<void> _bootstrap() async {
    await MachineIdentity.loadCurrent();
    await _fetchRemoteTunnels();
    await _restoreWatchedTunnels();
    createAutoBackup();
    _watcherSub = _watcher.events.listen(_onWatcherEvent);
    _watcher.start();
  }

  Future<void> _checkCloudflared() async {
    final isInstalled = await CloudflaredService.isInstalled();
    if (mounted) setState(() => _isCloudflaredInstalled = isInstalled);
  }

  Future<void> _checkDaemonStatus() async {
    final running = await TunnelServiceManager.instance.isServiceRunning();
    final installed = await TunnelServiceManager.instance.isServiceInstalled();
    if (mounted) {
      setState(() {
        _isDaemonRunning = running;
        _isDaemonInstalled = installed;
      });
    }
  }

  Future<void> _startDaemon() async {
    if (_isDaemonLoading) return;
    if (!_isCloudflaredInstalled) {
      _showToast('cloudflared is not installed!', isError: true);
      return;
    }
    setState(() => _isDaemonLoading = true);
    
    _log('[app] _startDaemon: starting via service manager...');
    final installed = await TunnelServiceManager.instance.isServiceInstalled();
    if (!installed) {
      final error = await TunnelServiceManager.instance.installService();
      if (error != null) {
        _log('[app] _startDaemon: install failed: $error');
        _showToast('Failed to install service: $error', isError: true);
        await _checkDaemonStatus();
        setState(() => _isDaemonLoading = false);
        return;
      }
      _log('[app] _startDaemon: install succeeded');
      _showToast('Service installed and started', isInfo: true);
    } else {
      final error = await TunnelServiceManager.instance.startDaemon();
      if (error != null) {
        _log('[app] _startDaemon: startDaemon error: $error');
        _showToast('Failed to start daemon: $error', isError: true);
      } else {
        _log('[app] _startDaemon: startDaemon ok');
        _showToast('Daemon started', isInfo: true);
      }
    }
    _log('[app] _startDaemon: waiting for daemon socket...');
    for (var i = 0; i < 10; i++) {
      await Future.delayed(const Duration(seconds: 1));
      await _checkDaemonStatus();
      _log('[app] _startDaemon: check $i _isDaemonRunning=$_isDaemonRunning');
      if (_isDaemonRunning) break;
    }
    _log('[app] _startDaemon: done, _isDaemonRunning=$_isDaemonRunning');
    setState(() => _isDaemonLoading = false);
  }

  Future<void> _stopDaemon() async {
    if (_isDaemonLoading) return;
    setState(() => _isDaemonLoading = true);

    if (_isDaemonInstalled) {
      final error = await TunnelServiceManager.instance.stopDaemon();
      if (error != null) {
        _showToast('Failed to stop daemon: $error', isError: true);
        await _checkDaemonStatus();
        setState(() => _isDaemonLoading = false);
        return;
      }
    }

    try {
      final client = DaemonClient();
      await client.shutdown();
    } catch (_) {}

    for (var i = 0; i < 5; i++) {
      await Future.delayed(const Duration(seconds: 1));
      await _checkDaemonStatus();
      if (!_isDaemonRunning) break;
    }
    if (_isDaemonRunning) {
      _showToast('Daemon may still be running', isInfo: true);
    } else {
      _showToast('Daemon stopped', isInfo: true);
    }
    setState(() => _isDaemonLoading = false);
  }

  Future<void> _performServiceToggle(String tunnelId, bool enabled) async {
    await CloudflaredService.saveServiceEnabled(tunnelId, enabled);
    if (mounted) setState(() {});
    _showToast(enabled ? 'Tunnel will auto-start on boot' : 'Auto-start disabled', isInfo: true);
  }

  @override
  void dispose() {
    _showWindowSub?.cancel();
    _refreshTimer?.cancel();
    _connectivityTimer?.cancel();
    RateAlertService.instance.dispose();
    _watcherSub?.cancel();
    _watcher.dispose();
    _inspectorSub?.cancel();
    _inspector?.stop();
    _portsSearchController.dispose();
    _tunnelsSearchController.dispose();
    _inspectorSearchController.dispose();
    super.dispose();
  }

  Future<void> _fetchPorts() async {
    final ports = await PortScanner.getOpenPorts();
    if (!mounted) return;

    final currentPorts = ports.map((p) => p.port).toSet();
    if (_previousPorts.isNotEmpty) {
      final newPorts = currentPorts.difference(_previousPorts);
      for (final port in newPorts) {
        final openPort = ports.where((p) => p.port == port).firstOrNull;
        _offerBind(port, openPort);
      }
    }
    _previousPorts = currentPorts;
    _offeredPorts.removeWhere((p) => !currentPorts.contains(p));

    setState(() {
      _openPorts = ports;
      _isLoadingPorts = false;
    });
  }

  Future<void> _fetchRemoteTunnels({bool silent = false}) async {
    if (_isFetchingTunnels) return;
    _isFetchingTunnels = true;
    if (!silent) {
      setState(() => _isLoadingRemoteTunnels = true);
    }

    try {
      final ports = _openPorts.isNotEmpty && silent
          ? _openPorts
          : await PortScanner.getOpenPorts();
      final portByNumber = {for (final p in ports) p.port: p};

    final runningTunnels = await CloudflaredService.getRunningTunnels();
    final resolvedPorts = await CloudflaredService.resolveLocalPorts(runningTunnels);

    final Map<String, OpenPort> tunnelLocalProcess = {};
    final Map<int, OpenPort> pidToLocalProcess = {};
    final Map<int, int> pidToTunnelPort = {};
    for (final t in runningTunnels) {
      final port = resolvedPorts[t.pid];
      if (port != null) pidToTunnelPort[t.pid] = port;
      final open = port != null ? portByNumber[port] : null;
      if (t.tunnelId != null) {
        // Always mark locally-running tunnels even if lsof hides root-owned ports (e.g. sshd on :22)
        if (open != null) {
          tunnelLocalProcess[t.tunnelId!] = open;
        } else if (port != null) {
          tunnelLocalProcess[t.tunnelId!] = OpenPort(port: port, processName: '');
        }
      } else if (open != null) {
        pidToLocalProcess[t.pid] = open;
      }
    }

    // Also include running tunnels reported by the local daemon via IPC
    try {
      final daemonRes = await _ipcDaemon('tunnel_list');
      if (daemonRes['ok'] == true) {
        final daemonTunnels = (daemonRes['tunnels'] as List?)?.cast<Map<String, dynamic>>() ?? [];
        for (final dt in daemonTunnels) {
          final id = dt['tunnelId'] as String?;
          final state = dt['state'] as String?;
          final dtPort = dt['port'] as int?;
          final dtPid = dt['pid'] as int?;
          if (id != null && state == 'running') {
            tunnelLocalProcess.putIfAbsent(
              id,
              () => (dtPort != null ? portByNumber[dtPort] : null) ??
                  OpenPort(port: dtPort ?? 0, processName: '', pid: dtPid),
            );
            if (dtPid != null && !runningTunnels.any((rt) => rt.pid == dtPid)) {
              runningTunnels.add(TunnelInfo(pid: dtPid, tunnelId: id, localPort: dtPort));
            }
          }
        }
      }
    } catch (_) {}

      final tunnels = await CloudflareService.listTunnels();

      final Map<String, Map<String, String>> configs = {};
      final idsToFetch = <String>[];
      for (final t in tunnels) {
        final id = t['id'] as String;
        final existing = _tunnelConfigs[id];
        if (silent && existing != null && (existing['hostname']?.isNotEmpty == true || existing['service']?.isNotEmpty == true)) {
          configs[id] = {
            if (existing['hostname'] != null) 'hostname': existing['hostname']!,
            if (existing['service'] != null) 'service': existing['service']!,
          };
        } else {
          idsToFetch.add(id);
        }
      }

      if (idsToFetch.isNotEmpty) {
        final fetchedConfigs = await Future.wait(
          idsToFetch.map((id) async => MapEntry(id, await CloudflareService.getTunnelConfig(id))),
        );
        for (final entry in fetchedConfigs) {
          final config = entry.value;
          if (config != null) {
            try {
              final ingress = config['config']?['ingress'] as List?;
              if (ingress != null && ingress.isNotEmpty) {
                final first = ingress.first as Map<String, dynamic>;
                configs[entry.key] = {
                  'hostname': first['hostname'] ?? '',
                  'service': first['service'] ?? '',
                };
              }
            } catch (_) {}
          }
        }
      }

    final pidToLabel = <int, String>{};
    for (final t in runningTunnels) {
      if (t.tunnelId != null) {
        final cfg = configs[t.tunnelId!];
        final host = cfg?['hostname'];
        if (host != null && host.isNotEmpty) {
          pidToLabel[t.pid] = host;
        }
      }
    }

    final allNotes = await CloudflaredService.readAllTunnelNotes();
    for (final entry in allNotes.entries) {
      final id = entry.key;
      configs[id] ??= <String, String>{};
      if (entry.value.notes != null) configs[id]!['notes'] = entry.value.notes!;
      if (entry.value.tags != null) configs[id]!['tags'] = entry.value.tags!;
    }

    for (final id in configs.keys) {
      final enabled = await CloudflaredService.readServiceEnabled(id);
      if (enabled) configs[id]!['serviceEnabled'] = 'true';
    }

      if (mounted) {
        setState(() {
          _openPorts = ports;
          _isLoadingPorts = false;
          _remoteTunnels = tunnels;
          _tunnelConfigs = configs;
          _tunnelLocalProcess = tunnelLocalProcess;
          _pidToLocalProcess = pidToLocalProcess;
          _pidToTunnelPort = pidToTunnelPort;
          _pidToTunnelLabel = pidToLabel;
          _runningTunnels = runningTunnels;
          _isLoadingRemoteTunnels = false;
        });
      }
      await _syncWatchedTunnels();
      _checkTunnelConnectivity(silent: silent);
    } finally {
      _isFetchingTunnels = false;
      if (!silent && _isLoadingRemoteTunnels && mounted) {
        setState(() => _isLoadingRemoteTunnels = false);
      }
    }
  }

  List<String> _collectHealthCheckUrls() {
    final urls = <String>{};
    for (final a in _activeTunnels) {
      if (a.url.isNotEmpty) urls.add(a.url);
    }
    for (var t in _remoteTunnels) {
      final id = t['id'] as String?;
      if (id == null) continue;
      final cfg = _tunnelConfigs[id];
      final host = cfg?['hostname'];
      if (host != null && host.isNotEmpty) urls.add('https://$host');
    }
    return urls.toList();
  }

  Future<void> _checkTunnelConnectivity({bool silent = false}) async {
    if (_isCheckingHealth) return;
    final urls = _collectHealthCheckUrls();
    if (urls.isEmpty) return;
    if (!silent) {
      setState(() => _isCheckingHealth = true);
    }
    final results = await TunnelHealthChecker.checkAll(urls);
    if (mounted) {
      setState(() {
        _tunnelHealth = results;
        for (final entry in results.entries) {
          final sample = entry.value.isReachable ? entry.value.latencyMs : -1;
          final history = _tunnelHealthHistory.putIfAbsent(entry.key, () => <int>[]);
          history.add(sample);
          if (history.length > 30) {
            history.removeRange(0, history.length - 30);
          }
          if (entry.value.isReachable) {
            final today = DateTime.now().toIso8601String().substring(0, 10);
            final dayMap = _tunnelActivity.putIfAbsent(entry.key, () => <String, int>{});
            dayMap[today] = (dayMap[today] ?? 0) + 1;
            _pruneOldActivity(dayMap);
          }
        }
        _isCheckingHealth = false;
      });
    }
  }

  List<int> _getHealthHistory(String url) {
    final history = _tunnelHealthHistory[url];
    if (history != null && history.isNotEmpty) return history;
    final current = _tunnelHealth[url];
    if (current != null) {
      final sample = current.isReachable ? current.latencyMs : -1;
      return <int>[sample];
    }
    return <int>[];
  }

  void _pruneOldActivity(Map<String, int> dayMap) {
    final cutoff = DateTime.now().subtract(const Duration(days: 30)).toIso8601String().substring(0, 10);
    dayMap.removeWhere((date, _) => date.compareTo(cutoff) < 0);
  }

  void _toggleWatcher() {
    setState(() {
      _watcher.setEnabled(!_watcher.isEnabled);
    });
    _showToast(
      _watcher.isEnabled ? 'Watcher enabled' : 'Watcher disabled',
      isInfo: true,
    );
  }

  Future<void> _syncWatchedTunnels() async {
    final appMap = await CloudflaredService.readAppTunnelPortMapFull();
    for (final id in _watcher.watched.keys.toList()) {
      if (!appMap.containsKey(id)) _watcher.unwatch(id);
    }
  }

  Future<void> _restoreWatchedTunnels() async {
    final appMap = await CloudflaredService.readAppTunnelPortMapFull();
    final runningTunnels = await CloudflaredService.getRunningTunnels();
    for (final entry in appMap.entries) {
      final tunnelId = entry.key;
      final port = entry.value.port;

      if (!await CloudflaredService.credentialsFileExists(tunnelId)) continue;

      final serviceEnabled = await CloudflaredService.readServiceEnabled(tunnelId);
      if (serviceEnabled) continue;

      final storedHostname = entry.value.hostname;
      final cfgHostname = _tunnelConfigs[tunnelId]?['hostname'];
      final hostname = cfgHostname ?? storedHostname;
      if (hostname == null || hostname.isEmpty) continue;

      final existsRemotely = _remoteTunnels.any((t) => t['id'] == tunnelId);
      if (!existsRemotely) continue;

      final match = runningTunnels.where((t) => t.tunnelId == tunnelId).toList();
      if (match.isEmpty) continue;
      final pid = match.first.pid;
      _watcher.watch(
        tunnelId: tunnelId,
        port: port,
        hostname: hostname,
        currentPid: pid,
      );
    }
  }

  void _onWatcherEvent(WatcherEvent event) {
    if (!mounted) return;
    final newProcess = event.newProcess;
    if (newProcess != null) {
      final id = event.tunnelId;
      final tunnel = _activeTunnels.cast<ActiveTunnel?>().firstWhere(
        (t) => t?.tunnelId == id,
        orElse: () => null,
      );
      if (tunnel != null) {
        tunnel.replaceProcess(newProcess);
      }
    }
    if (event.status == TunnelWatcherStatus.reconnecting) {
      _showToast('Tunnel reconnecting…', isInfo: true);
    } else if (event.status == TunnelWatcherStatus.crashLoop) {
      _showToast('Tunnel crash loop — check configuration', isError: true);
    } else if (event.status == TunnelWatcherStatus.lostNoToken) {
      _showToast('Tunnel died — no stored token to respawn', isError: true);
    } else if (event.newProcess != null) {
      _showToast('Tunnel reconnected', isInfo: true);
    }
    setState(() {});
  }

  void _fireWebhook(DaemonEventType type, {String? tunnelId, String? hostname, int? port}) {
    WebhookService.instance.triggerWebhooks(DaemonEvent(
      type: type,
      tunnelId: tunnelId,
      hostname: hostname,
      port: port,
    )).catchError((e) {
      _showToast('Webhook error: $e', isError: true);
    });
  }

  Future<void> _startTunnel(int port) async {
    if (!_isCloudflaredInstalled) {
      _showToast('cloudflared is not installed!', isError: true);
      return;
    }
    if (!_isDaemonRunning) {
      _showToast('Daemon is not running. Start it from the sidebar.', isError: true);
      return;
    }

    final result = await showDialog<Map<String, dynamic>>(
      context: context,
      builder: (context) => BindDomainDialog(localPort: port),
    );

    if (result == null) return;

    final String subdomain = (result['subdomain'] as String? ?? '').trim();
    final Map<String, dynamic> zone = result['zone'];
    final String protocol = result['protocol'] as String? ?? (port == 22 || port == 2222 ? 'ssh' : 'http');
    final bool serviceEnabled = result['serviceEnabled'] == true;
    final bool isApex = subdomain.isEmpty || subdomain == '@';
    final String fullDomain = isApex ? zone['name'] : '$subdomain.${zone['name']}';

    String? tunnelId;
    try {
      bool overwrite = false;
      if (isApex) {
        _showToast('Checking root domain ${zone['name']}...', isInfo: true);
        final check = await CloudflareService.checkHostnameDns(zone['id'], zone['name']);
        if (check['hasConflict'] == true) {
          final conflicts = (check['conflicts'] as List)
              .map((c) => '${c['type']}: ${c['content']}')
              .join(', ');
          if (!mounted) return;
          final confirm = await showDialog<bool>(
            context: context,
            builder: (ctx) => AlertDialog(
              backgroundColor: _cardBg(ctx),
              title: const Text('Root Domain Conflict', style: TextStyle(fontWeight: FontWeight.bold)),
              content: Text(
                'Root domain "${zone['name']}" already has existing DNS record(s):\n\n$conflicts\n\nBinding this tunnel will replace the conflicting record(s). Do you want to proceed?',
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(ctx, false),
                  child: const Text('Cancel', style: TextStyle(color: Colors.grey)),
                ),
                ElevatedButton(
                  onPressed: () => Navigator.pop(ctx, true),
                  style: ElevatedButton.styleFrom(
                    backgroundColor: const Color(0xFFF6821F),
                    foregroundColor: Colors.white,
                  ),
                  child: const Text('Replace & Bind'),
                ),
              ],
            ),
          );
          if (confirm != true) return;
          overwrite = true;
        }
      }

      _showToast('Creating tunnel...', isInfo: true);

      final result = await TunnelOperations.quickBind(
        token: await AppStorage.instance.read(key: CloudflareService.tokenKey) ?? '',
        accountId: await AppStorage.instance.read(key: CloudflareService.accountIdKey) ?? '',
        subdomain: subdomain,
        zoneId: zone['id'],
        zoneName: zone['name'],
        port: port,
        protocol: protocol,
        serviceEnabled: serviceEnabled,
        overwrite: overwrite,
        ipc: _ipcDaemon,
      );

      if (result['ok'] != true) throw Exception(result['error'] ?? 'Unknown error');

      final id = result['tunnelId'] as String;
      tunnelId = id;
      final tunnelToken = await CloudflaredService.readAppTunnelToken(id);
      int? daemonPid;
      try {
        final status = await _ipcDaemon('status');
        final tunnels = (status['tunnels'] as List?)?.cast<Map<String,dynamic>>() ?? [];
        final mt = tunnels.where((t) => t['tunnelId'] == id).firstOrNull;
        daemonPid = mt?['pid'] as int?;
      } catch (_) {}

      _watcher.watch(
        tunnelId: id,
        port: port,
        hostname: fullDomain,
        token: tunnelToken,
        currentPid: daemonPid,
      );

      final machine = MachineIdentity.current;
      final safeSub = MachineIdentity.sanitizeSegment(subdomain, maxLength: 32);
      final baseName = isApex ? 'tunnel-root-$port' : 'tunnel-${safeSub.isEmpty ? 'sub' : safeSub}-$port';
      final activeTunnel = ActiveTunnel(
        tunnelId: id,
        name: MachineIdentity.applyMachineSuffix(baseName, machine),
        localPort: port,
        url: protocol == 'ssh' ? 'ssh://$fullDomain' : 'https://$fullDomain',
        pid: daemonPid,
        logs: ValueNotifier<List<String>>([]),
      );

      setState(() => _activeTunnels.add(activeTunnel));

      _showToast('Tunnel $fullDomain is active!');
      _fetchRemoteTunnels();
      Future.delayed(const Duration(seconds: 3), _checkTunnelConnectivity);
    } catch (e) {
      if (tunnelId != null) {
        TunnelOperations.deleteTunnel(tunnelId: tunnelId!, ipc: _ipcDaemon).catchError((_) => <String, dynamic>{'ok': false});
      }
      _showToast('Error: $e', isError: true);
    }
  }

  Future<void> _stopTunnel(ActiveTunnel tunnel) async {
    final id = tunnel.tunnelId;
    if (id != null && _busyTunnelIds.contains(id)) return;
    if (id != null) {
      _busyTunnelIds.add(id);
      _watcher.unwatch(id);
    }

    bool killed = false;
    if (id != null) {
      try {
        final result = await TunnelOperations.unbind(tunnelId: id, ipc: _ipcDaemon);
        killed = result['ok'] == true;
      } catch (_) {}
    }
    if (!killed) {
      if (tunnel.pid != null) {
        final running = _runningTunnels.where((t) => t.tunnelId == id).toList();
        final livePid = running.isNotEmpty ? running.first.pid : tunnel.pid!;
        await CloudflaredService.forceKillPid(livePid);
      } else if (tunnel.process != null) {
        tunnel.process!.kill();
      }
      if (id != null) {
        await CloudflaredService.killTunnelById(id);
      }
    }

    if (id != null) {
      _tunnelLocalProcess.remove(id);
      _runningTunnels.removeWhere((t) => t.tunnelId == id);
    }
    setState(() => _activeTunnels.remove(tunnel));
    if (id != null && !killed) {
      final cfg = _tunnelConfigs[id];
      _fireWebhook(DaemonEventType.tunnelStopped,
        tunnelId: id,
        hostname: cfg?['hostname'],
        port: tunnel.localPort,
      );
    }
    _showToast('Tunnel stopped', isInfo: true);
    if (id != null) {
      _busyTunnelIds.remove(id);
      setState(() {});
    }
  }

  Future<bool> _confirmDelete({String? title, String? message}) async {
    final result = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        backgroundColor: _cardBg(context),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        title: Row(
          children: [
            const Icon(Icons.warning_amber_rounded, color: Colors.redAccent),
            const SizedBox(width: 8),
            Text(title ?? 'Delete tunnel?', style: const TextStyle(fontWeight: FontWeight.bold)),
          ],
        ),
        content: Text(
          message ?? 'This will stop the local cloudflared process and remove the tunnel and its DNS record from Cloudflare. This action cannot be undone.',
          style: const TextStyle(color: Colors.white70),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel', style: TextStyle(color: Colors.grey)),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Delete', style: TextStyle(color: Colors.redAccent, fontWeight: FontWeight.bold)),
          ),
        ],
      ),
    );
    return result ?? false;
  }

  Future<void> _startInspector(OpenPort localService) async {
    if (_inspector != null) {
      _showToast('Inspector is already running on port ${_inspector!.listenPort}', isInfo: true);
      return;
    }
    final result = await showDialog<Map<String, int>>(
      context: context,
      builder: (context) => InspectorConfigDialog(service: localService),
    );
    if (result == null) return;
    final listenPort = result['listen']!;
    final targetPort = result['target']!;
    if (listenPort == localService.port) {
      _showToast('Inspector port must differ from the service port', isError: true);
      return;
    }
    try {
      final inspector = HttpInspector(listenPort: listenPort, targetPort: targetPort);
      await inspector.start();
      final sub = inspector.onRequest.listen((_) {
        if (mounted) setState(() {});
      });
      if (mounted) {
        setState(() {
          _inspector = inspector;
          _inspectorSub = sub;
        });
      }
      await CloudflaredService.saveInspectorConfig(listenPort, targetPort);
      _showToast('Inspector listening on :$listenPort → :$targetPort', isInfo: true);
    } catch (e) {
      _showToast('Failed to start inspector: $e', isError: true);
    }
  }

  Future<void> _stopInspector() async {
    await _inspectorSub?.cancel();
    _inspectorSub = null;
    await _inspector?.stop();
    await CloudflaredService.clearInspectorConfig();
    if (mounted) setState(() => _inspector = null);
    _showToast('Inspector stopped', isInfo: true);
  }

  void _clearInspectorLogs() {
    _inspector?.clear();
    if (mounted) setState(() {});
  }

  Future<void> _saveHar() async {
    final inspector = _inspector;
    if (inspector == null || inspector.requests.isEmpty) {
      _showToast('No requests to export', isInfo: true);
      return;
    }
    try {
      final har = HarExporter.build(
        inspector.requests,
        inspectorUrl: 'http://localhost:${inspector.listenPort}',
      );
      final encoder = const JsonEncoder.withIndent('  ');
      final json = encoder.convert(har);

      final home = Platform.environment['HOME'] ?? Platform.environment['USERPROFILE'];
      final dir = home != null ? Directory('$home/Downloads') : Directory.systemTemp;
      if (!await dir.exists()) {
        await dir.create(recursive: true);
      }
      final stamp = DateTime.now().toIso8601String().replaceAll(':', '-').split('.').first;
      final file = File('${dir.path}/cloudflare-inspector-$stamp.har');
      await file.writeAsString(json);

      if (mounted) {
        _showToast('Saved ${inspector.requests.length} requests to ${file.path}', isInfo: true);
        Clipboard.setData(ClipboardData(text: file.path));
        await Future.delayed(const Duration(milliseconds: 200));
        _showToast('Path copied to clipboard', isInfo: true);
      }
    } catch (e) {
      _showToast('Failed to save HAR: $e', isError: true);
    }
  }

  Future<void> _bindExistingTunnel(String tunnelId) async {
    if (!_isCloudflaredInstalled) {
      _showToast('cloudflared is not installed!', isError: true);
      return;
    }
    final token = await CloudflaredService.readAppTunnelToken(tunnelId);
    final hasCreds = await CloudflaredService.credentialsFileExists(tunnelId);
    if (token == null && !hasCreds) {
      _showToast('No stored credentials for this tunnel. Create it from the app first.', isError: true);
      return;
    }
    final cfg = _tunnelConfigs[tunnelId];
    final hostname = cfg?['hostname'];
    if (hostname == null || hostname.isEmpty) {
      _showToast('Tunnel has no hostname configured.', isError: true);
      return;
    }
    final res = await showDialog<dynamic>(
      context: context,
      builder: (context) => BindPortDialog(
        tunnelConfigs: _tunnelConfigs,
        tunnelId: tunnelId,
        openPorts: _openPorts,
      ),
    );
    if (res == null) return;
    final int port = res is int ? res : (res['port'] as int);
    final String protocol = res is Map ? (res['protocol'] as String? ?? 'http') : 'http';

    try {
      _showToast('Reconfiguring tunnel...', isInfo: true);

      int? startPid;
      if (_isDaemonRunning) {
        _showToast('Starting via daemon...', isInfo: true);

        final bindResult = await TunnelOperations.rebind(
          tunnelId: tunnelId,
          port: port,
          hostname: hostname,
          protocol: protocol,
          ipc: _ipcDaemon,
        );
        if (bindResult['ok'] != true) throw Exception(bindResult['error'] ?? 'Daemon failed to bind tunnel');
        startPid = bindResult['pid'] as int?;
      } else {
        _showToast('Daemon not running, starting directly...', isInfo: true);
        final process = await CloudflaredService.startTunnelById(tunnelId);
        if (process == null) throw Exception('No credentials file found');
        startPid = process.pid;
        _runningTunnels.add(TunnelInfo(pid: process.pid, tunnelId: tunnelId));
        _tunnelLocalProcess[tunnelId] = OpenPort(port: port, processName: 'cloudflared');
        _fireWebhook(DaemonEventType.tunnelStarted, tunnelId: tunnelId, hostname: hostname, port: port);
      }

      _watcher.watch(
        tunnelId: tunnelId,
        port: port,
        hostname: hostname,
        currentPid: startPid,
      );

      final activeTunnel = ActiveTunnel(
        tunnelId: tunnelId,
        name: 'tunnel-$hostname',
        localPort: port,
        url: protocol == 'ssh' ? 'ssh://$hostname' : 'https://$hostname',
        pid: startPid,
        logs: ValueNotifier<List<String>>([]),
      );

      setState(() => _activeTunnels.add(activeTunnel));

      _showToast('Tunnel https://$hostname → :$port is active!');
      _fetchRemoteTunnels();
      Future.delayed(const Duration(seconds: 3), _checkTunnelConnectivity);
    } catch (e) {
      _showToast('Bind failed: $e', isError: true);
    }
  }

  Future<void> _restoreInspector() async {
    final cfg = await CloudflaredService.readInspectorConfig();
    if (cfg == null) return;
    try {
      final inspector = HttpInspector(listenPort: cfg.listen, targetPort: cfg.target);
      await inspector.start();
      final sub = inspector.onRequest.listen((_) {
        if (mounted) setState(() {});
      });
      if (mounted) {
        setState(() {
          _inspector = inspector;
          _inspectorSub = sub;
        });
        _showToast('Inspector restored on :${cfg.listen} → :${cfg.target}', isInfo: true);
      }
    } catch (e) {
      await CloudflaredService.clearInspectorConfig();
    }
  }

  Future<void> _deleteTunnel({ActiveTunnel? tunnel, String? tunnelId, int? pid}) async {
    final id = tunnelId ?? tunnel?.tunnelId;
    if (id != null && _busyTunnelIds.contains(id)) return;
    if (id != null) {
      _busyTunnelIds.add(id);
      setState(() {});
    }
    if (id == null) return;
    if (!await _confirmDelete()) { _busyTunnelIds.remove(id); setState(() {}); return; }
    _watcher.unwatch(id);
    _showToast('Deleting tunnel...', isInfo: true);

    final result = await TunnelOperations.deleteTunnel(tunnelId: id, ipc: _ipcDaemon);
    if (result['ok'] == true) {
      // Only clean up local state if remote delete succeeded
      if (tunnel != null) {
        tunnel.process?.kill();
        if (tunnel.tunnelId != null) {
          _tunnelLocalProcess.remove(tunnel.tunnelId!);
          _runningTunnels.removeWhere((t) => t.tunnelId == tunnel.tunnelId);
        }
        setState(() => _activeTunnels.remove(tunnel));
      } else if (pid != null) {
        try {
          await CloudflaredService.forceKillPid(pid);
          _runningTunnels.removeWhere((t) => t.pid == pid);
        } catch (_) {}
      }
      _showToast('Tunnel and DNS record deleted.');
    } else {
      _showToast('Failed to delete tunnel from Cloudflare.', isError: true);
    }
    _fetchRemoteTunnels();
    _busyTunnelIds.remove(id);
    setState(() {});
  }

  Future<void> _deleteRemoteTunnel(String tunnelId) async {
    if (_busyTunnelIds.contains(tunnelId)) return;
    _busyTunnelIds.add(tunnelId); setState(() {});
    if (!await _confirmDelete(
      title: 'Delete tunnel from Cloudflare?',
      message: 'This will remove the tunnel and its DNS record from Cloudflare. Any running local cloudflared process for this tunnel will be orphaned.',
    )) { _busyTunnelIds.remove(tunnelId); setState(() {}); return; }
    _showToast('Deleting remote tunnel...', isInfo: true);
    final result = await TunnelOperations.deleteTunnel(
      tunnelId: tunnelId,
      ipc: (cmd, {args}) async => {'ok': true},
    );
    _showToast(result['ok'] == true ? 'Tunnel and DNS record deleted.' : 'Failed to delete tunnel.', isError: result['ok'] != true);
    _busyTunnelIds.remove(tunnelId); setState(() {});
  }

  Future<void> _killOrphanedDaemons() async {
    try {
      if (Platform.isLinux || Platform.isMacOS) {
        await Process.run('killall', ['cloudflared']);
        _showToast('Orphaned cloudflared processes killed.', isInfo: true);
        _fetchPorts();
      }
    } catch (e) {
      _showToast('Failed to kill processes: $e', isError: true);
    }
  }

  Future<void> _loadPortRange() async {
    final min = await _appStorage.read(key: 'auto_bind_min_port');
    final max = await _appStorage.read(key: 'auto_bind_max_port');
    if (min != null) _autoBindMinPort = int.tryParse(min);
    if (max != null) _autoBindMaxPort = int.tryParse(max);
    if (mounted) setState(() {});
  }

  bool _isPortAllowed(int port) {
    if (_autoBindMinPort != null && port < _autoBindMinPort!) return false;
    if (_autoBindMaxPort != null && port > _autoBindMaxPort!) return false;
    return true;
  }

  void _offerBind(int port, OpenPort? openPort) {
    if (!mounted) return;
    if (!_isDaemonRunning) return;
    if (_tunnelLabelForPort(port) != null) return;
    if (!_isPortAllowed(port)) return;
    if (_offeredPorts.contains(port)) return;
    _offeredPorts.add(port);
    final label = openPort?.processName ?? 'port $port';
    final messenger = ScaffoldMessenger.of(context);
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(
      SnackBar(
        content: Row(
          children: [
            Expanded(
              child: Text(
                'Detected new service: $label on :$port',
                style: const TextStyle(fontSize: 13),
              ),
            ),
            if (_isDaemonRunning)
            TextButton(
              onPressed: () => _startTunnel(port),
              style: TextButton.styleFrom(
                foregroundColor: Colors.white,
                padding: const EdgeInsets.symmetric(horizontal: 10),
                minimumSize: Size.zero,
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              child: const Text('BIND', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13)),
            ),
          ],
        ),
        backgroundColor: const Color(0xFFF6821F),
        behavior: SnackBarBehavior.floating,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
        duration: const Duration(seconds: 5),
        action: SnackBarAction(
          label: '✕',
          textColor: Colors.white70,
          onPressed: () => messenger.hideCurrentSnackBar(),
        ),
      ),
    );
  }

  void _showToast(String message, {bool isError = false, bool isInfo = false}) {
    if (!mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    messenger.removeCurrentSnackBar();
    messenger.showSnackBar(
      SnackBar(
        content: Text(message),
        backgroundColor: isError ? Colors.redAccent : (isInfo ? Colors.blueGrey : Colors.green),
        behavior: SnackBarBehavior.floating,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
        duration: isError ? const Duration(seconds: 5) : const Duration(seconds: 3),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: LayoutBuilder(
        builder: (context, constraints) {
          final isWide = constraints.maxWidth >= 1200;
          return Row(
            children: [
              _buildSidebar(isWide: isWide),
              Expanded(child: _currentPage == _AppPage.dashboard
                  ? _buildMainContent(isWide: isWide)
                  : _buildPageContent()),
            ],
          );
        },
      ),
    );
  }

  Widget _buildSidebar({required bool isWide}) {
    return Material(
      color: _cardBg(context),
      child: SizedBox(
        width: isWide ? 250 : 60,
        height: double.infinity,
        child: isWide ? _buildWideSidebar() : _buildNarrowSidebar(),
      ),
    );
  }

  Widget _buildWideSidebar() {
    return SingleChildScrollView(
      child: Column(
        children: [
        const SizedBox(height: 40),
        const Icon(Icons.cloud_circle, size: 64, color: Color(0xFFF6821F)),
        const SizedBox(height: 16),
        const Text('Cloudflare\nManager', textAlign: TextAlign.center, style: TextStyle(fontSize: 22, fontWeight: FontWeight.bold, height: 1.2)),
        const SizedBox(height: 40),
        ListTile(
          leading: Icon(Icons.dashboard, color: _currentPage == _AppPage.dashboard ? const Color(0xFFF6821F) : Colors.grey),
          title: Text('Dashboard', style: TextStyle(color: _currentPage == _AppPage.dashboard ? _textPrimary(context) : Colors.grey, fontWeight: _currentPage == _AppPage.dashboard ? FontWeight.bold : FontWeight.normal)),
          selected: _currentPage == _AppPage.dashboard,
          tileColor: _cardBg(context),
          selectedTileColor: _panelBg(context),
          onTap: () => setState(() => _currentPage = _AppPage.dashboard),
        ),
        ListTile(
          selected: _currentPage == _AppPage.dnsEditor,
          tileColor: _cardBg(context),
          selectedTileColor: _panelBg(context),
          leading: Icon(Icons.dns, color: _currentPage == _AppPage.dnsEditor ? const Color(0xFFF6821F) : Colors.grey),
          title: Text('DNS Editor', style: TextStyle(color: _currentPage == _AppPage.dnsEditor ? _textPrimary(context) : Colors.grey)),
          onTap: () => setState(() => _currentPage = _AppPage.dnsEditor),
        ),
        ListTile(
          selected: _currentPage == _AppPage.webhooks,
          tileColor: _cardBg(context),
          selectedTileColor: _panelBg(context),
          leading: Icon(Icons.webhook, color: _currentPage == _AppPage.webhooks ? const Color(0xFFF6821F) : Colors.grey),
          title: Text('Webhooks', style: TextStyle(color: _currentPage == _AppPage.webhooks ? _textPrimary(context) : Colors.grey)),
          onTap: () => setState(() => _currentPage = _AppPage.webhooks),
        ),
        ListTile(
          selected: _currentPage == _AppPage.rateAlerts,
          tileColor: _cardBg(context),
          selectedTileColor: _panelBg(context),
          leading: Icon(Icons.speed, color: _currentPage == _AppPage.rateAlerts ? const Color(0xFFF6821F) : Colors.grey),
          title: Text('Rate Alerts', style: TextStyle(color: _currentPage == _AppPage.rateAlerts ? _textPrimary(context) : Colors.grey)),
          onTap: () => setState(() => _currentPage = _AppPage.rateAlerts),
        ),
        ListTile(
          selected: _currentPage == _AppPage.backupRestore,
          tileColor: _cardBg(context),
          selectedTileColor: _panelBg(context),
          leading: Icon(Icons.backup, color: _currentPage == _AppPage.backupRestore ? const Color(0xFFF6821F) : Colors.grey),
          title: Text('Backup & Restore', style: TextStyle(color: _currentPage == _AppPage.backupRestore ? _textPrimary(context) : Colors.grey)),
          onTap: () => setState(() => _currentPage = _AppPage.backupRestore),
        ),
        ListTile(
          selected: _currentPage == _AppPage.settings,
          tileColor: _cardBg(context),
          selectedTileColor: _panelBg(context),
          leading: Icon(Icons.settings, color: _currentPage == _AppPage.settings ? const Color(0xFFF6821F) : Colors.grey),
          title: Text('Settings', style: TextStyle(color: _currentPage == _AppPage.settings ? _textPrimary(context) : Colors.grey)),
          onTap: () { setState(() => _currentPage = _AppPage.settings); _loadPortRange(); },
        ),
        ListTile(
          leading: Icon(
            _watcher.isEnabled ? Icons.visibility : Icons.visibility_off,
            color: _watcher.isEnabled ? const Color(0xFFF6821F) : Colors.grey,
          ),
          title: Text(
            'Watcher: ${_watcher.isEnabled ? "ON" : "OFF"} (${_watcher.watched.length})',
            style: TextStyle(color: _watcher.isEnabled ? const Color(0xFFF6821F) : Colors.grey),
          ),
          onTap: _toggleWatcher,
        ),
        ListTile(
          leading: const Icon(Icons.bug_report, color: Colors.redAccent),
          title: const Text('Kill Daemons', style: TextStyle(color: Colors.redAccent)),
          onTap: _killOrphanedDaemons,
        ),
        ListTile(
          leading: Icon(Icons.dns, color: _isDaemonRunning ? Colors.green : (_isDaemonInstalled ? Colors.orange : Colors.grey)),
          title: Text(
            _isDaemonRunning
                ? 'Daemon: Running'
                : (_isDaemonInstalled ? 'Daemon: Stopped' : 'Daemon: Not installed'),
            style: TextStyle(
              color: _isDaemonRunning
                  ? Colors.green
                  : (_isDaemonInstalled ? Colors.orange : Colors.grey),
            ),
          ),
          subtitle: const Text(
            'User-level service',
            style: TextStyle(fontSize: 10, color: Colors.grey),
          ),
          trailing: _isDaemonLoading
              ? const SizedBox(
                  width: 20,
                  height: 20,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : IconButton(
                  icon: Icon(_isDaemonRunning ? Icons.stop : Icons.play_arrow, size: 20),
                  color: _isDaemonRunning ? Colors.redAccent : (_isCloudflaredInstalled ? Colors.green : Colors.grey),
                  onPressed: _isDaemonRunning
                      ? _stopDaemon
                      : (_isCloudflaredInstalled ? _startDaemon : null),
                ),
          onTap: _isDaemonLoading
              ? null
              : _isDaemonRunning
                  ? _stopDaemon
                  : (_isCloudflaredInstalled ? _startDaemon : null),
        ),
        if (!_isCloudflaredInstalled)
          Padding(
            padding: const EdgeInsets.all(16.0),
            child: Row(
              children: [
                const Icon(Icons.error, color: Colors.redAccent, size: 20),
                const SizedBox(width: 8),
                const Text('cloudflared not found', style: TextStyle(fontSize: 12, color: Colors.redAccent)),
              ],
            ),
          ),
      ],
      ),
    );
  }

  Widget _buildNarrowSidebar() {
    return SingleChildScrollView(
      child: Column(
      children: [
        const SizedBox(height: 16),
        const Icon(Icons.cloud_circle, size: 32, color: Color(0xFFF6821F)),
        const SizedBox(height: 24),
        _sidebarIcon(Icons.dashboard, 'Dashboard', active: _currentPage == _AppPage.dashboard, onTap: () => setState(() => _currentPage = _AppPage.dashboard)),
        const SizedBox(height: 8),
        _sidebarIcon(Icons.dns, 'DNS Editor', onTap: () => setState(() => _currentPage = _AppPage.dnsEditor)),
        const SizedBox(height: 8),
        _sidebarIcon(Icons.webhook, 'Webhooks', onTap: () => setState(() => _currentPage = _AppPage.webhooks)),
        const SizedBox(height: 8),
        _sidebarIcon(Icons.speed, 'Rate Alerts', onTap: () => setState(() => _currentPage = _AppPage.rateAlerts)),
        const SizedBox(height: 8),
        _sidebarIcon(Icons.backup, 'Backup & Restore', onTap: () => setState(() => _currentPage = _AppPage.backupRestore)),
        const SizedBox(height: 8),
        _sidebarIcon(Icons.settings, 'Settings', onTap: () { setState(() => _currentPage = _AppPage.settings); _loadPortRange(); }),
        const SizedBox(height: 8),
        _sidebarIcon(
          _watcher.isEnabled ? Icons.visibility : Icons.visibility_off,
          'Watcher',
          active: _watcher.isEnabled,
          onTap: _toggleWatcher,
        ),
        const SizedBox(height: 8),
        _sidebarIcon(Icons.bug_report, 'Kill Daemons', onTap: _killOrphanedDaemons, active: true, activeColor: Colors.redAccent),
        const Spacer(),
        Padding(
          padding: const EdgeInsets.only(bottom: 16),
          child: Icon(
            _isCloudflaredInstalled ? Icons.check_circle : Icons.error,
            color: _isCloudflaredInstalled ? Colors.green : Colors.redAccent,
            size: 18,
          ),
        ),
      ],
      ),
    );
  }

  Widget _sidebarIcon(IconData icon, String tooltip, {bool active = false, Color activeColor = const Color(0xFFF6821F), VoidCallback? onTap}) {
    return Tooltip(
      message: tooltip,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(8),
        child: Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: active ? _panelBg(context) : null,
            borderRadius: BorderRadius.circular(8),
          ),
          child: Icon(icon, size: 20, color: active ? activeColor : Colors.grey),
        ),
      ),
    );
  }

  Widget _buildPageContent() {
    String title;
    Widget child;
    switch (_currentPage) {
      case _AppPage.dnsEditor:
        title = 'DNS Editor';
        child = const DnsEditorScreen();
        break;
      case _AppPage.webhooks:
        title = 'Webhooks';
        child = const WebhookScreen();
        break;
      case _AppPage.rateAlerts:
        title = 'Rate Alerts';
        child = const RateAlertScreen();
        break;
      case _AppPage.backupRestore:
        title = 'Backup & Restore';
        child = const BackupRestoreScreen();
        break;
      case _AppPage.settings:
        title = 'Settings';
        child = SettingsScreen(onPortRangeChanged: _loadPortRange);
        break;
      case _AppPage.dashboard:
        return const SizedBox.shrink();
    }

    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(24, 12, 16, 8),
          child: Row(
            children: [
              Text(title, style: const TextStyle(fontSize: 20, fontWeight: FontWeight.bold)),
              const Spacer(),
              IconButton(
                icon: Icon(widget.isDarkMode ? Icons.dark_mode : Icons.light_mode, color: const Color(0xFFF6821F)),
                tooltip: 'Toggle Theme',
                onPressed: widget.toggleTheme,
              ),
            ],
          ),
        ),
        Expanded(child: child),
      ],
    );
  }

  Widget _buildMainContent({required bool isWide}) {
    return Padding(
      padding: EdgeInsets.all(isWide ? 32.0 : 16.0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Text('Overview', style: TextStyle(fontSize: isWide ? 28 : 22, fontWeight: FontWeight.bold)),
              const Spacer(),
              IconButton(
                icon: Icon(widget.isDarkMode ? Icons.dark_mode : Icons.light_mode, color: const Color(0xFFF6821F)),
                tooltip: 'Toggle Theme',
                onPressed: widget.toggleTheme,
              ),
            ],
          ),
          const SizedBox(height: 24),
          Expanded(
            child: isWide ? _buildWidePanels() : _buildNarrowPanels(),
          ),
          if (isWide && _inspector != null) ...[
            const SizedBox(height: 16),
            SizedBox(
              height: 280,
              child: _buildInspectorPanel(),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildWidePanels() {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(flex: 5, child: _buildLocalServicesPanel()),
        const SizedBox(width: 24),
        Expanded(flex: 7, child: _buildTunnelsPanel()),
      ],
    );
  }

  Widget _buildNarrowPanels() {
    return LayoutBuilder(
      builder: (context, constraints) {
        final panelHeight = (_inspector != null)
            ? constraints.maxHeight * 0.42
            : constraints.maxHeight * 0.48;
        return SingleChildScrollView(
          child: Column(
            children: [
              SizedBox(height: panelHeight, child: _buildLocalServicesPanel()),
              const SizedBox(height: 12),
              SizedBox(height: panelHeight, child: _buildTunnelsPanel()),
              if (_inspector != null) ...[
                const SizedBox(height: 12),
                SizedBox(
                  height: constraints.maxHeight * 0.30,
                  child: _buildInspectorPanel(),
                ),
              ],
            ],
          ),
        );
      },
    );
  }

  Widget _buildLocalServicesPanel() {
    final filteredPorts = _openPorts.where((p) =>
        _isPortAllowed(p.port) &&
        (p.port.toString().contains(_portsSearchQuery) ||
        p.processName.toLowerCase().contains(_portsSearchQuery))
    ).toList();

    return _buildCardPanel(
      title: 'Local Services',
      icon: Icons.computer,
      searchController: _portsSearchController,
      child: Column(
        children: [
          if (_isLoadingPorts)
            LinearProgressIndicator(
              minHeight: 2,
              backgroundColor: _panelBg(context),
              color: Color(0xFFF6821F),
            ),
          Expanded(
            child: filteredPorts.isEmpty
                ? Center(
                    child: Text(
                      _openPorts.isEmpty ? 'No listening ports.' : (_autoBindMinPort != null || _autoBindMaxPort != null ? 'No ports in range.' : 'No matches found.'),
                      style: const TextStyle(color: Colors.grey),
                    ),
                  )
                : ListView.separated(
                    itemCount: filteredPorts.length,
                    separatorBuilder: (context, index) => Divider(color: _borderColor(context), height: 1),
                    itemBuilder: (context, index) => _buildPortItem(filteredPorts[index]),
                  ),
          ),
        ],
      ),
    );
  }

  Widget _buildTunnelsPanel() {
    final tunnelWidgets = _buildTunnelItems();
    return _buildCardPanel(
      title: 'Active Tunnels',
      icon: Icons.public,
      searchController: _tunnelsSearchController,
      action: _isLoadingRemoteTunnels
          ? const Padding(
              padding: EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              child: SizedBox(
                width: 16,
                height: 16,
                child: CircularProgressIndicator(
                  strokeWidth: 2,
                  color: Color(0xFFF6821F),
                ),
              ),
            )
          : IconButton(
              icon: const Icon(Icons.refresh, size: 20, color: Colors.grey),
              onPressed: _fetchRemoteTunnels,
              tooltip: 'Refresh Tunnels (Ctrl+R)',
            ),
      child: Column(
        children: [
          if (_isLoadingRemoteTunnels)
            LinearProgressIndicator(
              minHeight: 2,
              backgroundColor: _panelBg(context),
              color: Color(0xFFF6821F),
            ),
          _buildTunnelMachineFilter(),
          _buildTunnelTagFilter(),
          Expanded(
            child: tunnelWidgets.isEmpty
                ? Center(
                    child: Text(
                      _remoteTunnels.isEmpty && _activeTunnels.isEmpty
                          ? 'No active tunnels.'
                          : 'No matches found.',
                      style: const TextStyle(color: Colors.grey),
                    ),
                  )
                : ListView(children: tunnelWidgets),
          ),
        ],
      ),
    );
  }

  Widget _buildCardPanel({required String title, required IconData icon, required Widget child, Widget? action, TextEditingController? searchController}) {
    return Card(
      color: _cardBg(context),
      elevation: 8,
      shadowColor: Colors.black45,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.all(20.0),
            child: Row(
              children: [
                Icon(icon, color: const Color(0xFFF6821F)),
                const SizedBox(width: 12),
                Text(title, style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
                const SizedBox(width: 16),
                if (searchController != null)
                  Expanded(
                    child: SizedBox(
                      height: 36,
                      child: TextField(
                        controller: searchController,
                        decoration: InputDecoration(
                          hintText: 'Search...',
                          hintStyle: const TextStyle(color: Colors.grey, fontSize: 13),
                          prefixIcon: const Icon(Icons.search, size: 18, color: Colors.grey),
                          contentPadding: const EdgeInsets.symmetric(horizontal: 12),
                          filled: true,
                          fillColor: _panelBg(context),
                          border: OutlineInputBorder(borderRadius: BorderRadius.circular(8), borderSide: BorderSide.none),
                        ),
                        style: const TextStyle(fontSize: 13),
                      ),
                    ),
                  )
                else
                  const Spacer(),
                if (action != null) ...[
                  const SizedBox(width: 12),
                  action,
                ]
              ],
            ),
          ),
          Divider(height: 1, color: _borderColor(context)),
          Expanded(child: child),
        ],
      ),
    );
  }

  Widget _buildPortItem(OpenPort portInfo) {
    final tunnelLabel = _tunnelLabelForPort(portInfo.port);
    final isTunneled = tunnelLabel != null;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 20.0, vertical: 12.0),
      child: Row(
        children: [
          Container(
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(color: _borderColor(context), borderRadius: BorderRadius.circular(8)),
            child: const Icon(Icons.lan, size: 18, color: Colors.white70),
          ),
          const SizedBox(width: 16),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Wrap(
                  crossAxisAlignment: WrapCrossAlignment.center,
                  spacing: 8,
                  runSpacing: 4,
                  children: [
                    Text('Port ${portInfo.port}', style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 16)),
                    if (portInfo.pid != null)
                      Text('pid ${portInfo.pid}', style: const TextStyle(fontSize: 10, color: Colors.grey)),
                    if (isTunneled)
                      ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 240),
                        child: Tooltip(
                          message: tunnelLabel,
                          child: Container(
                            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                            decoration: BoxDecoration(
                              color: Colors.green.withOpacity(0.15),
                              borderRadius: BorderRadius.circular(4),
                              border: Border.all(color: Colors.green.withOpacity(0.4)),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                const Icon(Icons.link, size: 10, color: Colors.greenAccent),
                                const SizedBox(width: 4),
                                Flexible(
                                  child: Text(
                                    'TUNNELED → $tunnelLabel',
                                    style: const TextStyle(fontSize: 9, color: Colors.greenAccent, fontWeight: FontWeight.bold),
                                    overflow: TextOverflow.ellipsis,
                                    maxLines: 1,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: 4),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                  decoration: BoxDecoration(color: _panelBg(context), borderRadius: BorderRadius.circular(4)),
                  child: Text(portInfo.processName, style: const TextStyle(fontSize: 10, color: Colors.grey)),
                ),
              ],
            ),
          ),
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              IconButton(
                tooltip: 'Start HTTP Inspector',
                icon: Icon(
                  _inspector != null ? Icons.visibility : Icons.visibility_outlined,
                  size: 20,
                  color: _inspector != null ? const Color(0xFFF6821F) : Colors.grey,
                ),
                onPressed: isTunneled ? null : () => _startInspector(portInfo),
              ),
              const SizedBox(width: 4),
              ElevatedButton(
                onPressed: (isTunneled || !_isDaemonRunning) ? null : () => _startTunnel(portInfo.port),
                style: ElevatedButton.styleFrom(
                  backgroundColor: const Color(0xFFF6821F),
                  foregroundColor: Colors.white,
                  disabledBackgroundColor: _borderColor(context),
                  disabledForegroundColor: Colors.grey,
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                ),
                child: Text(isTunneled ? 'Linked' : (!_isDaemonRunning ? 'No Daemon' : 'Bind')),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildInspectorPanel() {
    final inspector = _inspector!;
    final requests = inspector.requests;
    final filtered = _inspectorSearchQuery.isEmpty
        ? requests
        : requests.where((r) {
            final q = _inspectorSearchQuery;
            if (r.path.toLowerCase().contains(q)) return true;
            if (r.method.toLowerCase().contains(q)) return true;
            if (r.statusCode != null && r.statusCode.toString().contains(q)) return true;
            if (r.error != null && r.error!.toLowerCase().contains(q)) return true;
            final ct = _contentType(r.responseHeaders);
            if (ct != null && ct.toLowerCase().contains(q)) return true;
            return false;
          }).toList();
    return Card(
      color: _cardBg(context),
      elevation: 8,
      shadowColor: Colors.black45,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          LayoutBuilder(
            builder: (context, constraints) {
              final isPanelWide = constraints.maxWidth > 750;
              return Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Padding(
                    padding: EdgeInsets.fromLTRB(20, 12, 20, isPanelWide ? 12 : 4),
                    child: Wrap(
                      crossAxisAlignment: WrapCrossAlignment.center,
                      spacing: 8,
                      runSpacing: 6,
                      children: [
                        Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const Icon(Icons.visibility, color: Color(0xFFF6821F), size: 20),
                            const SizedBox(width: 12),
                            const Text('Request Inspector', style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
                          ],
                        ),
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                          decoration: BoxDecoration(
                            color: _panelBg(context),
                            borderRadius: BorderRadius.circular(4),
                          ),
                          child: Text(
                            'localhost:${inspector.listenPort} → localhost:${inspector.targetPort}',
                            style: const TextStyle(fontSize: 11, color: Colors.white70, fontFamily: 'monospace'),
                          ),
                        ),
                        SizedBox(
                          width: 140,
                          height: 28,
                          child: TextField(
                            controller: _inspectorSearchController,
                            style: const TextStyle(fontSize: 11, fontFamily: 'monospace', color: Colors.white70),
                            decoration: InputDecoration(
                              hintText: 'Filter...',
                              hintStyle: const TextStyle(fontSize: 11, color: Colors.grey, fontFamily: 'monospace'),
                              prefixIcon: const Icon(Icons.search, size: 14, color: Colors.grey),
                              contentPadding: const EdgeInsets.symmetric(horizontal: 8),
                              filled: true,
                              fillColor: _panelBg(context),
                              border: OutlineInputBorder(borderRadius: BorderRadius.circular(4), borderSide: BorderSide.none),
                              isDense: true,
                            ),
                          ),
                        ),
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                          decoration: BoxDecoration(
                            color: Colors.green.withOpacity(0.15),
                            borderRadius: BorderRadius.circular(4),
                            border: Border.all(color: Colors.green.withOpacity(0.4)),
                          ),
                          child: Text(
                            _inspectorSearchQuery.isEmpty
                                ? '${requests.length} REQ'
                                : '${filtered.length}/${requests.length}',
                            style: const TextStyle(fontSize: 10, color: Colors.greenAccent, fontWeight: FontWeight.bold),
                          ),
                        ),
                        if (isPanelWide) _buildInspectorActions(inspector, requests),
                      ],
                    ),
                  ),
                  if (!isPanelWide)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(20, 0, 20, 12),
                      child: _buildInspectorActions(inspector, requests),
                    ),
                ],
              );
            },
          ),
          Divider(height: 1, color: _borderColor(context)),
          Expanded(
            child: requests.isEmpty
                ? const Center(
                    child: Text(
                      'No requests captured yet. Hit localhost:PORT in your browser or curl it.',
                      style: TextStyle(color: Colors.grey, fontSize: 12),
                    ),
                  )
                : filtered.isEmpty
                    ? const Center(
                        child: Text('No matching entries.', style: TextStyle(color: Colors.grey, fontSize: 12)),
                      )
                    : ListView.separated(
                        itemCount: filtered.length,
                        separatorBuilder: (_, __) => Divider(color: _borderColor(context), height: 1),
                        itemBuilder: (context, i) => _buildCapturedRequestRow(filtered[filtered.length - 1 - i]),
                  ),
          ),
        ],
      ),
    );
  }

  Widget _buildInspectorActions(HttpInspector inspector, List<CapturedRequest> requests) {
    return Wrap(
      crossAxisAlignment: WrapCrossAlignment.center,
      spacing: 4,
      children: [
        TextButton.icon(
          onPressed: () {
            Clipboard.setData(ClipboardData(text: 'http://localhost:${inspector.listenPort}'));
            _showToast('Inspector URL copied', isInfo: true);
          },
          icon: const Icon(Icons.copy, size: 14, color: Colors.grey),
          label: const Text('Copy', style: TextStyle(color: Colors.grey, fontSize: 12)),
        ),
        TextButton.icon(
          onPressed: requests.isEmpty ? null : _clearInspectorLogs,
          icon: const Icon(Icons.cleaning_services, size: 16, color: Colors.grey),
          label: const Text('Clear', style: TextStyle(color: Colors.grey, fontSize: 12)),
        ),
        TextButton.icon(
          onPressed: requests.isEmpty ? null : _saveHar,
          icon: const Icon(Icons.download, size: 16, color: Color(0xFFF6821F)),
          label: const Text('Save as HAR', style: TextStyle(color: Color(0xFFF6821F), fontSize: 12)),
        ),
        TextButton.icon(
          onPressed: _stopInspector,
          icon: const Icon(Icons.stop_circle, size: 16, color: Colors.redAccent),
          label: const Text('Stop', style: TextStyle(color: Colors.redAccent, fontSize: 12)),
        ),
      ],
    );
  }

  Widget _buildCapturedRequestRow(CapturedRequest r) {
    final time = '${r.timestamp.hour.toString().padLeft(2, '0')}:${r.timestamp.minute.toString().padLeft(2, '0')}:${r.timestamp.second.toString().padLeft(2, '0')}';
    final isWs = r.wsFrames != null;
    final Color statusColor;
    if (!r.completed && !isWs) {
      statusColor = Colors.grey;
    } else if (r.error != null) {
      statusColor = Colors.redAccent;
    } else if (isWs && !r.completed) {
      statusColor = Colors.greenAccent;
    } else if (r.wsCloseCode != null && r.wsCloseCode! > 1001) {
      statusColor = Colors.redAccent;
    } else if (isWs) {
      statusColor = Colors.greenAccent;
    } else if (r.statusCode != null && r.statusCode! >= 500) {
      statusColor = Colors.redAccent;
    } else if (r.statusCode != null && r.statusCode! >= 400) {
      statusColor = Colors.orangeAccent;
    } else if (r.statusCode != null && r.statusCode! >= 300) {
      statusColor = Colors.lightBlueAccent;
    } else {
      statusColor = Colors.greenAccent;
    }
    final contentType = isWs ? null : _contentType(r.responseHeaders);
    final methodColor = isWs ? const Color(0xFF42A5F5) : const Color(0xFFF6821F);
    return InkWell(
      onTap: () => _showRequestDetailDialog(r),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 8),
        child: Row(
          children: [
            SizedBox(
              width: 70,
              child: Text(time, style: const TextStyle(fontSize: 11, color: Colors.grey, fontFamily: 'monospace')),
            ),
            SizedBox(
              width: 50,
              child: Text(
                isWs
                  ? (r.completed
                      ? '${r.wsCloseCode ?? 101}'
                      : '101')
                  : (r.completed ? '${r.statusCode ?? (r.error != null ? 'ERR' : '…')}' : '…'),
                style: TextStyle(fontSize: 12, color: statusColor, fontWeight: FontWeight.bold, fontFamily: 'monospace'),
              ),
            ),
            const SizedBox(width: 8),
            SizedBox(
              width: 50,
              child: Text(
                r.method,
                style: TextStyle(fontSize: 11, color: methodColor, fontWeight: FontWeight.bold, fontFamily: 'monospace'),
              ),
            ),
            Expanded(
              child: Text(
                r.path,
                style: const TextStyle(fontSize: 12, color: Colors.white70, fontFamily: 'monospace'),
                overflow: TextOverflow.ellipsis,
              ),
            ),
            if (contentType != null) ...[
              const SizedBox(width: 8),
              ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 120),
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                  decoration: BoxDecoration(
                    color: _panelBg(context),
                    borderRadius: BorderRadius.circular(4),
                    border: Border.all(color: _borderColor(context)),
                  ),
                  child: Text(
                    contentType,
                    style: const TextStyle(fontSize: 9, color: Colors.white60, fontFamily: 'monospace'),
                    overflow: TextOverflow.ellipsis,
                    maxLines: 1,
                  ),
                ),
              ),
            ],
            const SizedBox(width: 8),
            SizedBox(
              width: 60,
              child: Text(
                isWs && !r.completed
                    ? 'live'
                    : (r.completed ? '${r.latencyMs ?? 0} ms' : '...'),
                textAlign: TextAlign.right,
                style: TextStyle(fontSize: 11, color: r.latencyMs != null && r.latencyMs! > 500 ? Colors.orangeAccent : Colors.grey, fontFamily: 'monospace'),
              ),
            ),
            const SizedBox(width: 4),
            const Icon(Icons.chevron_right, size: 16, color: Colors.grey),
          ],
        ),
      ),
    );
  }

  String? _contentType(Map<String, List<String>>? headers) {
    if (headers == null) return null;
    String? raw;
    for (final entry in headers.entries) {
      if (entry.key.toLowerCase() == 'content-type' && entry.value.isNotEmpty) {
        raw = entry.value.first;
        break;
      }
    }
    if (raw == null) return null;
    final mime = raw.split(';').first.trim();
    if (mime.isEmpty) return null;
    return mime;
  }

  String? _contentEncodingFromHeaders(Map<String, List<String>>? headers) {
    if (headers == null) return null;
    for (final entry in headers.entries) {
      if (entry.key.toLowerCase() == 'content-encoding' && entry.value.isNotEmpty) {
        return entry.value.first;
      }
    }
    return null;
  }

  String? _contentTypeFromHeaders(Map<String, List<String>>? headers) {
    if (headers == null) return null;
    for (final entry in headers.entries) {
      if (entry.key.toLowerCase() == 'content-type' && entry.value.isNotEmpty) {
        return entry.value.first.split(';').first.trim();
      }
    }
    return null;
  }

  void _showRequestDetailDialog(CapturedRequest r) {
    if (r.wsFrames != null) {
      _showWsDetailDialog(r);
      return;
    }
    showDialog(
      context: context,
      builder: (context) => Dialog(
        backgroundColor: _panelBg(context),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        child: Container(
          width: 700,
          height: 500,
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Text('${r.method} ', style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold, color: Color(0xFFF6821F), fontFamily: 'monospace')),
                  Expanded(
                    child: Text(
                      r.path,
                      style: const TextStyle(fontSize: 14, color: Colors.white, fontFamily: 'monospace'),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  if (r.statusCode != null)
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                      decoration: BoxDecoration(
                        color: (r.statusCode! >= 400 ? Colors.redAccent : Colors.greenAccent).withOpacity(0.2),
                        borderRadius: BorderRadius.circular(4),
                      ),
                      child: Text('${r.statusCode}', style: const TextStyle(fontSize: 11, color: Colors.white, fontWeight: FontWeight.bold)),
                    ),
                  IconButton(icon: const Icon(Icons.close), onPressed: () => Navigator.pop(context)),
                ],
              ),
              Divider(color: _borderColor(context)),
              Expanded(
                child: SingleChildScrollView(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      _buildDetailSection('Request headers', r.requestHeaders),
                      if (r.requestBody != null) ...[
                        const SizedBox(height: 12),
                        _buildBodyDetail('Request body', r.requestBody!),
                      ],
                      if (r.responseHeaders != null) ...[
                        const SizedBox(height: 12),
                        _buildDetailSection('Response headers', r.responseHeaders!),
                      ],
                      if (r.responseBody != null) ...[
                        const SizedBox(height: 12),
                        _buildBodyDetail(
                          'Response body',
                          r.responseBody!,
                          contentEncoding: _contentEncodingFromHeaders(r.responseHeaders),
                          contentType: _contentTypeFromHeaders(r.responseHeaders),
                        ),
                      ],
                      if (r.error != null) ...[
                        const SizedBox(height: 12),
                        _buildSimpleDetail('Error', r.error!),
                      ],
                      const SizedBox(height: 12),
                      Text(
                        'Latency: ${r.latencyMs ?? '—'} ms  ·  ${r.timestamp.toIso8601String()}',
                        style: const TextStyle(color: Colors.grey, fontSize: 11, fontFamily: 'monospace'),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _showWsDetailDialog(CapturedRequest r) {
    showDialog(
      context: context,
      builder: (context) => Dialog(
        backgroundColor: _panelBg(context),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        child: Container(
          width: 700,
          height: 500,
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  const Text('GET ', style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold, color: Color(0xFF42A5F5), fontFamily: 'monospace')),
                  Expanded(
                    child: Text(
                      r.path,
                      style: const TextStyle(fontSize: 14, color: Colors.white, fontFamily: 'monospace'),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                    decoration: BoxDecoration(
                      color: r.completed && r.wsCloseCode != null && r.wsCloseCode! > 1001
                          ? Colors.redAccent.withOpacity(0.2)
                          : Colors.greenAccent.withOpacity(0.2),
                      borderRadius: BorderRadius.circular(4),
                    ),
                    child: Text(
                      r.completed ? '${r.wsCloseCode ?? 1005}' : '101',
                      style: const TextStyle(fontSize: 11, color: Colors.white, fontWeight: FontWeight.bold),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                    decoration: BoxDecoration(
                      color: const Color(0xFF42A5F5).withOpacity(0.15),
                      borderRadius: BorderRadius.circular(4),
                    ),
                    child: const Text('WS', style: TextStyle(fontSize: 10, color: Color(0xFF42A5F5), fontWeight: FontWeight.bold)),
                  ),
                  IconButton(icon: const Icon(Icons.close), onPressed: () => Navigator.pop(context)),
                ],
              ),
              Divider(color: _borderColor(context)),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    _buildDetailSection('Request headers', r.requestHeaders),
                    const SizedBox(height: 12),
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                      decoration: BoxDecoration(
                        color: _cardBg(context),
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: Row(
                        children: [
                          const Icon(Icons.swap_horiz, size: 14, color: Color(0xFF42A5F5)),
                          const SizedBox(width: 8),
                          const Text('WebSocket Frames', style: TextStyle(fontSize: 12, color: Color(0xFFF6821F), fontWeight: FontWeight.bold)),
                          const Spacer(),
                          Text('${r.wsFrames!.length} frames', style: const TextStyle(fontSize: 10, color: Colors.grey)),
                        ],
                      ),
                    ),
                    const SizedBox(height: 8),
                    Expanded(
                      child: r.wsFrames!.isEmpty
                          ? const Center(child: Text('No frames captured yet', style: TextStyle(color: Colors.grey, fontSize: 12)))
                          : ListView.separated(
                              itemCount: r.wsFrames!.length,
                              separatorBuilder: (_, __) => Divider(color: _borderColor(context), height: 1),
                              itemBuilder: (context, i) => _buildWsFrameRow(r.wsFrames![i]),
                            ),
                    ),
                    if (r.error != null) ...[
                      const SizedBox(height: 8),
                      _buildSimpleDetail('Error', r.error!),
                    ],
                    if (r.completed) ...[
                      const SizedBox(height: 8),
                      Text(
                        'Connection closed  ·  ${r.wsCloseReason ?? 'no reason'}  ·  ${r.latencyMs ?? 0} ms  ·  ${r.timestamp.toIso8601String()}',
                        style: const TextStyle(color: Colors.grey, fontSize: 11, fontFamily: 'monospace'),
                      ),
                    ] else ...[
                      const SizedBox(height: 8),
                      const Row(
                        children: [
                          Icon(Icons.circle, size: 6, color: Colors.greenAccent),
                          SizedBox(width: 6),
                          Text('Connected', style: TextStyle(color: Colors.greenAccent, fontSize: 11)),
                        ],
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildWsFrameRow(CapturedWsFrame f) {
    final ts = '${f.timestamp.hour.toString().padLeft(2, '0')}:${f.timestamp.minute.toString().padLeft(2, '0')}:${f.timestamp.second.toString().padLeft(2, '0')}';
    final isUp = f.direction.contains('\u2191');
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(ts, style: const TextStyle(fontSize: 10, color: Colors.grey, fontFamily: 'monospace')),
          const SizedBox(width: 8),
          Text(isUp ? '\u2191' : '\u2193', style: TextStyle(fontSize: 12, color: isUp ? Colors.orangeAccent : Colors.cyanAccent, fontWeight: FontWeight.bold)),
          const SizedBox(width: 8),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
            decoration: BoxDecoration(
              color: f.isText ? Colors.green.withOpacity(0.15) : Colors.grey.withOpacity(0.15),
              borderRadius: BorderRadius.circular(3),
            ),
            child: Text(
              f.isText ? 'TEXT' : 'BIN',
              style: TextStyle(fontSize: 9, color: f.isText ? Colors.greenAccent : Colors.grey, fontWeight: FontWeight.bold),
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: f.isText && f.text != null
                ? Text(
                    f.text!.length > 200 ? '${f.text!.substring(0, 200)}…' : f.text!,
                    style: const TextStyle(fontSize: 11, color: Colors.white70, fontFamily: 'monospace'),
                  )
                : Text(
                    '[binary ${f.size} bytes]',
                    style: const TextStyle(fontSize: 11, color: Colors.grey, fontFamily: 'monospace', fontStyle: FontStyle.italic),
                  ),
          ),
        ],
      ),
    );
  }

  Widget _buildSimpleDetail(String title, String value) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(title, style: const TextStyle(fontSize: 12, color: Color(0xFFF6821F), fontWeight: FontWeight.bold)),
        const SizedBox(height: 4),
        Container(
          width: double.infinity,
          padding: const EdgeInsets.all(8),
          decoration: BoxDecoration(
            color: _cardBg(context),
            borderRadius: BorderRadius.circular(6),
          ),
          child: Text(value, style: const TextStyle(fontSize: 11, color: Colors.white70, fontFamily: 'monospace')),
        ),
      ],
    );
  }

  Widget _buildBodyDetail(String title, CapturedBody body, {String? contentEncoding, String? contentType}) {
    final enc = contentEncoding?.toLowerCase().trim();
    final mime = contentType?.toLowerCase().trim();
    final isImage = mime != null && mime.startsWith('image/');

    String? displayText;
    if (enc == 'gzip' || enc == 'deflate' || enc == 'x-gzip') {
      try {
        final codec = (enc == 'deflate') ? ZLibCodec() : GZipCodec();
        final decompressed = codec.decoder.convert(body.bytes);
        displayText = utf8.decode(decompressed, allowMalformed: true);
      } catch (e) {
        displayText = '[decompress failed: $e]';
      }
    } else if (enc == 'br') {
      try {
        final decompressed = brotliDecode(body.bytes);
        displayText = utf8.decode(decompressed, allowMalformed: true);
      } catch (e) {
        displayText = '[decompress failed: $e]';
      }
    } else if (!isImage) {
      displayText = body.text;
    }

    final isJson = displayText != null && (displayText.trimLeft().startsWith('{') || displayText.trimLeft().startsWith('['));
    final pretty = isJson ? _tryPrettyJson(displayText) : null;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Text(title, style: const TextStyle(fontSize: 12, color: Color(0xFFF6821F), fontWeight: FontWeight.bold)),
            const SizedBox(width: 8),
            Text(
              body.truncated
                  ? '${body.totalBytes} bytes (truncated, showing first ${body.bytes.length})'
                  : '${body.totalBytes} bytes',
              style: const TextStyle(fontSize: 10, color: Colors.grey),
            ),
            if (mime != null) ...[
              const SizedBox(width: 8),
              Text(mime, style: const TextStyle(fontSize: 10, color: Colors.grey, fontFamily: 'monospace')),
            ],
          ],
        ),
        const SizedBox(height: 4),
        if (isImage) ...[
          Container(
            constraints: const BoxConstraints(maxHeight: 320),
            width: double.infinity,
            padding: const EdgeInsets.all(8),
            decoration: BoxDecoration(
              color: _cardBg(context),
              borderRadius: BorderRadius.circular(6),
            ),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(4),
              child: Image.memory(
                Uint8List.fromList(body.bytes),
                fit: BoxFit.contain,
                errorBuilder: (context, error, stack) => Text(
                  'Image failed to render: $error',
                  style: const TextStyle(color: Colors.redAccent, fontSize: 11),
                ),
              ),
            ),
          ),
          if (displayText != null) ...[
            const SizedBox(height: 8),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: _panelBg(context),
                borderRadius: BorderRadius.circular(6),
              ),
              child: Text(
                'Raw bytes (first 200): ${body.bytes.take(200).map((b) => b.toRadixString(16).padLeft(2, '0')).join(' ')}',
                style: const TextStyle(fontSize: 10, color: Colors.grey, fontFamily: 'monospace'),
              ),
            ),
          ],
        ] else ...[
          ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 300),
            child: Container(
              width: double.infinity,
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: _cardBg(context),
                borderRadius: BorderRadius.circular(6),
              ),
              child: SingleChildScrollView(
                scrollDirection: Axis.vertical,
                child: SelectableText(
                  pretty ?? displayText ?? body.text,
                  style: const TextStyle(fontSize: 11, color: Colors.white70, fontFamily: 'monospace', height: 1.4),
                ),
              ),
            ),
          ),
        ],
      ],
    );
  }

  String? _tryPrettyJson(String text) {
    try {
      final decoded = json.decode(text);
      return const JsonEncoder.withIndent('  ').convert(decoded);
    } catch (_) {
      return null;
    }
  }

  Widget _buildDetailSection(String title, Map<String, List<String>> headers) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(title, style: const TextStyle(fontSize: 12, color: Color(0xFFF6821F), fontWeight: FontWeight.bold)),
        const SizedBox(height: 4),
        Container(
          width: double.infinity,
          padding: const EdgeInsets.all(8),
          decoration: BoxDecoration(
            color: _cardBg(context),
            borderRadius: BorderRadius.circular(6),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: headers.entries.expand((entry) {
              return entry.value.map((v) => Padding(
                padding: const EdgeInsets.symmetric(vertical: 1),
                child: RichText(
                  text: TextSpan(
                    style: const TextStyle(fontSize: 11, fontFamily: 'monospace', color: Colors.white70),
                    children: [
                      TextSpan(text: '${entry.key}: ', style: const TextStyle(color: Color(0xFFF6821F))),
                      TextSpan(text: v),
                    ],
                  ),
                ),
              ));
            }).toList(),
          ),
        ),
      ],
    );
  }

  String? _tunnelLabelForPort(int port) {
    for (final a in _activeTunnels) {
      if (a.localPort == port) {
        return a.url.isNotEmpty ? a.url : a.name ?? 'tunnel';
      }
    }
    for (final entry in _tunnelLocalProcess.entries) {
      if (entry.value.port == port) {
        final cfg = _tunnelConfigs[entry.key];
        final host = cfg?['hostname'];
        if (host != null && host.isNotEmpty) return host;
        return 'tunnel ${entry.key.substring(0, 8)}';
      }
    }
    for (final entry in _pidToLocalProcess.entries) {
      if (entry.value.port == port) {
        final label = _pidToTunnelLabel[entry.key];
        if (label != null) return label;
        return 'external tunnel';
      }
    }
    return null;
  }

  bool _matchesMachineFilter({
    required bool isThisMachine,
    required String? effectiveOs,
    required bool hasParsedMachine,
    required bool isRunningLocally,
  }) {
    switch (_selectedMachineFilter) {
      case 'this':
        return isThisMachine;
      case 'linux':
        return effectiveOs == 'linux';
      case 'macos':
        return effectiveOs == 'macos';
      case 'unassigned':
        return !hasParsedMachine && !isRunningLocally;
      default:
        return true;
    }
  }

  List<Widget> _buildTunnelItems() {
    final List<Widget> items = [];
    final renderedPids = <int>{};
    final renderedTunnelIds = <String>{};

    for (var t in _remoteTunnels) {
      final String tunnelId = t['id'];
      renderedTunnelIds.add(tunnelId);
      final String name = t['name'];
      final String status = t['status'] ?? 'unknown';
      final connections = t['connections'] as List? ?? [];
      final bool hasActiveConnections = connections.isNotEmpty || status == 'healthy';
      final localProcess = _tunnelLocalProcess[tunnelId];

      final local = _activeTunnels.cast<ActiveTunnel?>().firstWhere((a) => a?.tunnelId == tunnelId, orElse: () => null);
      final url = local?.url ?? '';
      final config = _tunnelConfigs[tunnelId];
      final hostname = config?['hostname'] ?? '';
      final service = config?['service'] ?? '';
      final localLabel = local != null
          ? _composeSubtitle(service: '', status: '', localTunnel: local)
          : (localProcess != null ? _composeSubtitle(service: '', status: '', external: localProcess) : '');
      final parsedMachine = MachineIdentity.parseFromTunnelName(name);
      final isRunningLocally = local != null || localProcess != null;
      final isThisMachine = isRunningLocally || MachineIdentity.current.matchesParsed(parsedMachine);
      final effectiveOs = parsedMachine?.os ?? (isRunningLocally ? Platform.operatingSystem.toLowerCase() : null);
      final machineSearchText = '${parsedMachine?.displayLabel ?? ''} ${isThisMachine ? 'this machine' : ''}';

      if (_tunnelsSearchQuery.isNotEmpty) {
        if (!name.toLowerCase().contains(_tunnelsSearchQuery)
            && !url.toLowerCase().contains(_tunnelsSearchQuery)
            && !hostname.toLowerCase().contains(_tunnelsSearchQuery)
            && !localLabel.toLowerCase().contains(_tunnelsSearchQuery)
            && !machineSearchText.toLowerCase().contains(_tunnelsSearchQuery)) {
          continue;
        }
      }

      if (!_matchesMachineFilter(
        isThisMachine: isThisMachine,
        effectiveOs: effectiveOs,
        hasParsedMachine: parsedMachine != null,
        isRunningLocally: isRunningLocally,
      )) {
        continue;
      }

      if (_selectedTunnelTag != null && _selectedTunnelTag!.isNotEmpty) {
        final tags = config?['tags'] ?? '';
        if (!tags.split(',').map((t) => t.trim()).contains(_selectedTunnelTag)) {
          continue;
        }
      }

      if (local != null) {
        renderedTunnelIds.add(tunnelId);
        items.add(_buildTunnelRow(
          tunnelId: tunnelId,
          title: local.url.isNotEmpty ? local.url : (hostname.isNotEmpty ? 'https://$hostname' : name),
          subtitle: _composeSubtitle(
            service: service,
            status: status,
            localTunnel: local,
          ),
          isLocal: true,
          isConnected: true,
          tunnel: local,
          watcherStatus: _watcher.watched[tunnelId]?.status,
          tunnelName: name,
          parsedMachine: parsedMachine,
          isThisMachine: isThisMachine,
        ));
      } else if (localProcess != null) {
        renderedTunnelIds.add(tunnelId);
        final detectedPid = _runningTunnels
            .where((t) => t.tunnelId == tunnelId)
            .map((t) => t.pid)
            .firstWhere((_) => true, orElse: () => localProcess.pid ?? -1);
        final displayUrl = hostname.isNotEmpty
            ? (service.startsWith('ssh://')
                ? 'ssh://$hostname'
                : service.startsWith('rdp://')
                    ? 'rdp://$hostname'
                    : service.startsWith('tcp://')
                        ? 'tcp://$hostname'
                        : 'https://$hostname')
            : '';
        items.add(_buildTunnelRow(
          tunnelId: tunnelId,
          title: displayUrl.isNotEmpty ? displayUrl : name,
          subtitle: _composeSubtitle(
            service: service,
            status: 'Running locally',
            external: localProcess,
          ),
          isLocal: true,
          isConnected: true,
          pid: detectedPid > 0 ? detectedPid : null,
          url: displayUrl.isNotEmpty ? displayUrl : null,
          tunnelName: name,
          parsedMachine: parsedMachine,
          isThisMachine: isThisMachine,
        ));
      } else {
        renderedTunnelIds.add(tunnelId);
        if (hasActiveConnections) {
          final firstConn = connections.isNotEmpty && connections.first is Map ? connections.first as Map : null;
          final originIp = firstConn?['origin_ip']?.toString();
          final colo = firstConn?['colo_name']?.toString();
          final connMeta = [
            if (originIp != null && originIp.isNotEmpty) originIp,
            if (colo != null && colo.isNotEmpty) colo,
          ].join(' · ');
          final connLabel = connMeta.isNotEmpty
              ? 'Connected (${connections.length} conns · $connMeta)'
              : 'Connected (${connections.length} conns)';
          items.add(_buildTunnelRow(
            tunnelId: tunnelId,
            title: hostname.isNotEmpty ? 'https://$hostname' : name,
            subtitle: service.isNotEmpty ? '$service  •  $connLabel' : connLabel,
            isLocal: false,
            isConnected: true,
            tunnelName: name,
            parsedMachine: parsedMachine,
            isThisMachine: isThisMachine,
          ));
        } else {
          items.add(_buildTunnelRow(
            tunnelId: tunnelId,
            title: hostname.isNotEmpty ? hostname : name,
            subtitle: service.isNotEmpty ? '$service  •  Inactive' : 'Inactive',
            isLocal: false,
            isConnected: false,
            onBind: (hostname.isNotEmpty && _isDaemonRunning) ? () => _bindExistingTunnel(tunnelId) : null,
            tunnelName: name,
            parsedMachine: parsedMachine,
            isThisMachine: isThisMachine,
          ));
        }
      }
    }

    for (var a in _activeTunnels.where((a) => a.tunnelId == null)) {
      if (_tunnelsSearchQuery.isNotEmpty) {
        if (!a.url.toLowerCase().contains(_tunnelsSearchQuery) && !a.localPort.toString().contains(_tunnelsSearchQuery)) {
          continue;
        }
      }
      if (_selectedTunnelTag != null && _selectedTunnelTag!.isNotEmpty) continue;
      final currentOs = Platform.operatingSystem.toLowerCase();
      if (!_matchesMachineFilter(
        isThisMachine: true,
        effectiveOs: currentOs,
        hasParsedMachine: false,
        isRunningLocally: true,
      )) {
        continue;
      }

      renderedPids.add(a.pid ?? a.process?.pid ?? -1);
      items.add(_buildTunnelRow(
        tunnelId: null,
        title: a.url,
        subtitle: _composeSubtitle(
          service: '',
          status: 'Quick Tunnel',
          localTunnel: a,
        ),
        isLocal: true,
        tunnel: a,
        isThisMachine: true,
      ));
    }

    for (final t in _runningTunnels) {
      if (renderedPids.contains(t.pid)) continue;
      if (t.tunnelId != null && renderedTunnelIds.contains(t.tunnelId)) continue;

      final port = _pidToTunnelPort[t.pid];
      if (port == null) continue;

      final currentOs = Platform.operatingSystem.toLowerCase();
      if (!_matchesMachineFilter(
        isThisMachine: true,
        effectiveOs: currentOs,
        hasParsedMachine: false,
        isRunningLocally: true,
      )) {
        continue;
      }

      if (_tunnelsSearchQuery.isNotEmpty) {
        final pidStr = t.pid.toString();
        final portStr = port.toString();
        if (!pidStr.contains(_tunnelsSearchQuery) && !portStr.contains(_tunnelsSearchQuery)) {
          continue;
        }
      }
      if (_selectedTunnelTag != null && _selectedTunnelTag!.isNotEmpty) {
        final tid = t.tunnelId;
        if (tid == null) continue;
        final ttags = _tunnelConfigs[tid]?['tags'] ?? '';
        if (!ttags.split(',').map((t) => t.trim()).contains(_selectedTunnelTag)) {
          continue;
        }
      }

      renderedPids.add(t.pid);
      if (t.tunnelId != null) renderedTunnelIds.add(t.tunnelId!);

      final proc = _pidToLocalProcess[t.pid];
      final label = _pidToTunnelLabel[t.pid];
      if (label == null) {
        items.add(_buildOrphanProcessRow(t, port, proc));
      } else {
        items.add(_buildTunnelRow(
          tunnelId: t.tunnelId,
          title: label,
          subtitle: _composeSubtitle(
            service: '',
            status: t.isQuickTunnel ? 'Quick Tunnel (external)' : 'Running externally',
            external: proc,
            fallbackPort: port,
          ),
          isLocal: true,
          isConnected: true,
          pid: t.pid,
          isThisMachine: true,
        ));
      }
    }

    return items;
  }

  Widget _buildTunnelMachineFilter() {
    const options = <({String key, String label, IconData icon})>[
      (key: 'all', label: 'All Machines', icon: Icons.devices),
      (key: 'this', label: 'This Machine', icon: Icons.computer),
      (key: 'linux', label: 'Linux', icon: Icons.terminal),
      (key: 'macos', label: 'macOS', icon: Icons.laptop_mac),
      (key: 'unassigned', label: 'Unassigned', icon: Icons.help_outline),
    ];

    return SizedBox(
      height: 36,
      child: ListView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
        children: options.map((opt) {
          final isSelected = _selectedMachineFilter == opt.key;
          return Padding(
            padding: const EdgeInsets.only(right: 6),
            child: FilterChip(
              avatar: Icon(
                opt.icon,
                size: 13,
                color: isSelected ? Colors.white : Colors.grey,
              ),
              label: Text(opt.label, style: const TextStyle(fontSize: 11)),
              selected: isSelected,
              onSelected: (_) => setState(() => _selectedMachineFilter = opt.key),
              selectedColor: const Color(0xFFF6821F),
              showCheckmark: false,
              labelStyle: TextStyle(
                fontSize: 11,
                color: isSelected ? Colors.white : Colors.grey,
              ),
              backgroundColor: _cardBg(context),
              side: BorderSide.none,
              padding: const EdgeInsets.symmetric(horizontal: 4),
              visualDensity: VisualDensity.compact,
            ),
          );
        }).toList(),
      ),
    );
  }

  Widget _buildTunnelTagFilter() {
    final allTags = <String>{};
    for (final id in _tunnelConfigs.keys) {
      final tags = _tunnelConfigs[id]?['tags'] ?? '';
      for (final t in tags.split(',').map((t) => t.trim())) {
        if (t.isNotEmpty) allTags.add(t);
      }
    }
    if (allTags.isEmpty) return const SizedBox.shrink();

    final sorted = allTags.toList()..sort();
    return SizedBox(
      height: 36,
      child: ListView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
        children: [
          Padding(
            padding: const EdgeInsets.only(right: 6),
            child: FilterChip(
              label: const Text('All', style: TextStyle(fontSize: 12)),
              selected: _selectedTunnelTag == null || _selectedTunnelTag!.isEmpty,
              onSelected: (_) => setState(() => _selectedTunnelTag = null),
              selectedColor: const Color(0xFFF6821F),
              checkmarkColor: Colors.white,
              labelStyle: TextStyle(
                fontSize: 12,
                color: _selectedTunnelTag == null || _selectedTunnelTag!.isEmpty ? Colors.white : Colors.grey,
              ),
              backgroundColor: _cardBg(context),
              side: BorderSide.none,
              padding: const EdgeInsets.symmetric(horizontal: 4),
              visualDensity: VisualDensity.compact,
            ),
          ),
          ...sorted.map((tag) {
            final color = _tagColors[tag] ?? const Color(0xFF6366F1);
            final isSelected = _selectedTunnelTag == tag;
            return Padding(
              padding: const EdgeInsets.only(right: 6),
              child: FilterChip(
                label: Text(tag, style: TextStyle(fontSize: 12, color: isSelected ? Colors.white : Colors.grey[300])),
                selected: isSelected,
                onSelected: (_) => setState(() => _selectedTunnelTag = isSelected ? null : tag),
                selectedColor: color,
                checkmarkColor: Colors.white,
                backgroundColor: _cardBg(context),
                side: BorderSide.none,
                padding: const EdgeInsets.symmetric(horizontal: 4),
                visualDensity: VisualDensity.compact,
              ),
            );
          }),
        ],
      ),
    );
  }

  Widget _buildHealthDot(TunnelHealth health) {
    final Color color;
    final String label;
    if (!health.isReachable) {
      color = Colors.redAccent;
      label = health.error != null
          ? 'Down · ${health.error}'
          : 'Down${health.statusCode != null ? ' (${health.statusCode})' : ''}';
    } else if (health.isSlow) {
      color = Colors.orangeAccent;
      label = 'Slow · ${health.latencyMs} ms${health.statusCode != null ? ' · ${health.statusCode}' : ''}';
    } else {
      color = Colors.greenAccent;
      label = 'Up · ${health.latencyMs} ms${health.statusCode != null ? ' · ${health.statusCode}' : ''}';
    }
    return Tooltip(
      message: label,
      child: Container(
        width: 10,
        height: 10,
        decoration: BoxDecoration(
          color: color,
          shape: BoxShape.circle,
          boxShadow: [
            BoxShadow(color: color.withOpacity(0.5), blurRadius: 4, spreadRadius: 1),
          ],
        ),
      ),
    );
  }

  Widget _buildOrphanProcessRow(TunnelInfo t, int port, OpenPort? proc) {
    return Container(
      margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: _panelBg(context),
        border: Border.all(color: Colors.grey.withOpacity(0.5)),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        children: [
          const Icon(Icons.help_outline, color: Colors.grey, size: 28),
          const SizedBox(width: 16),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Flexible(
                      child: Text(
                        'Orphan cloudflared process',
                        style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 16, color: Colors.white70),
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                      decoration: BoxDecoration(
                        color: Colors.grey.withOpacity(0.15),
                        borderRadius: BorderRadius.circular(4),
                        border: Border.all(color: Colors.grey.withOpacity(0.4)),
                      ),
                      child: const Text('NO TUNNEL', style: TextStyle(fontSize: 9, color: Colors.grey, fontWeight: FontWeight.bold)),
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                Text(
                  'localhost:$port · pid ${t.pid} · started outside this app and not in your Cloudflare account',
                  style: const TextStyle(fontSize: 12, color: Colors.grey),
                ),
              ],
            ),
          ),
          IconButton(
            icon: const Icon(Icons.stop_circle, size: 28, color: Colors.redAccent),
            tooltip: 'Kill process',
            onPressed: () async {
              try {
                if (t.tunnelId != null) {
                  _watcher.unwatch(t.tunnelId!);
                }
                await CloudflaredService.forceKillPid(t.pid);
                if (t.tunnelId != null) {
                  await CloudflaredService.killTunnelById(t.tunnelId!);
                  final cfg = _tunnelConfigs[t.tunnelId];
                  _fireWebhook(DaemonEventType.tunnelStopped,
                    tunnelId: t.tunnelId,
                    hostname: cfg?['hostname'],
                    port: _pidToTunnelPort[t.pid],
                  );
                }
                _runningTunnels.removeWhere((r) => r.pid == t.pid);
                _showToast('Killed cloudflared (pid ${t.pid})', isInfo: true);
                _fetchRemoteTunnels();
              } catch (e) {
                _showToast('Failed to kill: $e', isError: true);
              }
            },
          ),
        ],
      ),
    );
  }

  Widget _buildWatcherChip(TunnelWatcherStatus status) {
    final String label;
    final Color color;
    switch (status) {
      case TunnelWatcherStatus.watching:
        label = 'WATCHING';
        color = Colors.greenAccent;
        break;
      case TunnelWatcherStatus.reconnecting:
        label = 'RECONNECTING';
        color = Colors.orangeAccent;
        break;
      case TunnelWatcherStatus.crashLoop:
        label = 'CRASH LOOP';
        color = Colors.redAccent;
        break;
      case TunnelWatcherStatus.lostNoToken:
        label = 'NO TOKEN';
        color = Colors.grey;
        break;
    }
    return Tooltip(
      message: 'Auto-reconnect: ${label.toLowerCase()}',
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
        decoration: BoxDecoration(
          color: color.withOpacity(0.15),
          borderRadius: BorderRadius.circular(4),
          border: Border.all(color: color.withOpacity(0.4)),
        ),
        child: Text(
          label,
          style: TextStyle(fontSize: 9, color: color, fontWeight: FontWeight.bold),
        ),
      ),
    );
  }

  String _composeSubtitle({
    required String service,
    required String status,
    ActiveTunnel? localTunnel,
    OpenPort? external,
    int? fallbackPort,
  }) {
    final parts = <String>[];
    if (service.isNotEmpty) parts.add(service);
    parts.add(status);
    final proc = localTunnel != null
        ? _openPorts.firstWhere(
            (p) => p.port == localTunnel.localPort,
            orElse: () => OpenPort(port: localTunnel.localPort, processName: ''),
          )
        : external;
    if (proc != null && proc.processName.isNotEmpty) {
      final pidSuffix = proc.pid != null ? ' · pid ${proc.pid}' : '';
      parts.add('${proc.processName} · :${proc.port}$pidSuffix');
    } else {
      final port = proc?.port ?? localTunnel?.localPort ?? fallbackPort;
      if (port != null) parts.add('localhost:$port');
    }
    return parts.join('  •  ');
  }

  Future<void> _assignTunnelToThisMachine(String tunnelId, String currentName) async {
    if (_busyTunnelIds.contains(tunnelId)) return;
    _busyTunnelIds.add(tunnelId);
    setState(() {});
    final machine = await MachineIdentity.loadCurrent();
    final newName = MachineIdentity.applyMachineSuffix(currentName, machine);
    final res = await CloudflareService.renameTunnelResult(tunnelId, newName);
    _busyTunnelIds.remove(tunnelId);
    if (res['ok'] == true) {
      _showToast('Assigned tunnel to ${machine.displayLabel}');
      await _fetchRemoteTunnels();
    } else {
      _showToast('Failed to assign machine: ${res['error'] ?? 'Unknown error'}', isError: true);
      if (mounted) setState(() {});
    }
  }

  Widget _buildMachineBadge({
    required bool isThisMachine,
    ParsedMachine? parsedMachine,
  }) {
    final String label;
    final Color color;
    final IconData icon;

    if (isThisMachine) {
      final current = MachineIdentity.current;
      label = parsedMachine != null ? 'This Machine (${current.displayLabel})' : 'This Machine';
      color = Colors.greenAccent;
      icon = Platform.isMacOS ? Icons.laptop_mac : Icons.computer;
    } else if (parsedMachine != null) {
      label = parsedMachine.displayLabel;
      color = parsedMachine.os == 'macos' ? Colors.purpleAccent : Colors.lightBlueAccent;
      icon = parsedMachine.os == 'macos' ? Icons.laptop_mac : Icons.terminal;
    } else {
      label = 'Unassigned';
      color = Colors.grey;
      icon = Icons.help_outline;
    }

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: color.withValues(alpha: 0.35)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 11, color: color),
          const SizedBox(width: 4),
          Text(
            label,
            style: TextStyle(fontSize: 10, color: color, fontWeight: FontWeight.w600),
          ),
        ],
      ),
    );
  }

  Widget _buildTunnelRow({String? tunnelId, required String title, required String subtitle, required bool isLocal, bool isConnected = false, ActiveTunnel? tunnel, int? pid, String? url, VoidCallback? onBind, TunnelWatcherStatus? watcherStatus, String? tunnelName, ParsedMachine? parsedMachine, bool isThisMachine = false}) {
    final Color borderColor = isLocal
        ? Colors.green.withOpacity(0.5)
        : isConnected
            ? Colors.blue.withOpacity(0.4)
            : _borderColor(context);
    final Color iconColor = isLocal
        ? Colors.green
        : isConnected
            ? Colors.blue
            : Colors.blueGrey;
    final IconData icon = isLocal
        ? Icons.computer
        : isConnected
            ? Icons.cloud_done
            : Icons.cloud_outlined;
    final Color subtitleColor = isLocal
        ? Colors.greenAccent
        : isConnected
            ? Colors.lightBlueAccent
            : Colors.grey;
    final copyUrl = tunnel?.url ?? url ?? title;
    final health = _tunnelHealth[copyUrl];
    final noteData = tunnelId != null ? _tunnelConfigs[tunnelId] : null;
    final notes = noteData?['notes'];
    final tags = noteData?['tags'];

    return Container(
      margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: _panelBg(context),
        border: Border.all(color: borderColor),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        children: [
          Row(
            children: [
              Icon(icon, color: iconColor, size: 28),
              const SizedBox(width: 16),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Flexible(
                          child: Text(
                            title,
                            style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 16),
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        if (health != null) ...[
                          const SizedBox(width: 8),
                          _buildHealthDot(health),
                          const SizedBox(width: 6),
                          LatencySparkline(
                            samples: _getHealthHistory(copyUrl),
                          ),
                        ] else if (_isCheckingHealth) ...[
                          const SizedBox(width: 8),
                          const SizedBox(
                            width: 10,
                            height: 10,
                            child: CircularProgressIndicator(strokeWidth: 1.5, color: Colors.grey),
                          ),
                        ],
                        if (watcherStatus != null) ...[
                          const SizedBox(width: 8),
                          _buildWatcherChip(watcherStatus),
                        ],
                        if (tunnelId != null) ...[
                          const SizedBox(width: 8),
                          _buildMachineBadge(
                            isThisMachine: isThisMachine,
                            parsedMachine: parsedMachine,
                          ),
                        ],
                      ],
                    ),
                    const SizedBox(height: 4),
                    Text(subtitle, style: TextStyle(fontSize: 12, color: subtitleColor)),
                    if (tags != null && tags.isNotEmpty) ...[
                      const SizedBox(height: 4),
                      _buildTagChips(tags),
                    ],
                    if (notes != null && notes.isNotEmpty) ...[
                      const SizedBox(height: 2),
                      Row(
                        children: [
                          const Icon(Icons.notes, size: 12, color: Colors.orangeAccent),
                          const SizedBox(width: 4),
                          Flexible(
                            child: Text(
                              notes,
                              style: const TextStyle(fontSize: 11, color: Colors.grey, fontStyle: FontStyle.italic),
                              overflow: TextOverflow.ellipsis,
                              maxLines: 1,
                            ),
                          ),
                        ],
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
            if (tunnelId != null && tunnelName != null && !MachineIdentity.current.matchesParsed(parsedMachine))
              IconButton(
                icon: const Icon(Icons.label_outline, size: 20, color: Colors.grey),
                tooltip: 'Assign to this machine (${MachineIdentity.current.displayLabel})',
                onPressed: _busyTunnelIds.contains(tunnelId)
                    ? null
                    : () => _assignTunnelToThisMachine(tunnelId, tunnelName),
              ),
            if (tunnelId != null)
              IconButton(
                icon: Icon(Icons.edit_note, size: 20, color: (notes != null && notes.isNotEmpty) ? const Color(0xFFF6821F) : Colors.grey),
                tooltip: 'Edit notes & tags',
                onPressed: () => _showNotesDialog(tunnelId),
              ),
            if (tunnelId != null)
              IconButton(
                icon: Icon(Icons.shield, size: 20, color: _tunnelConfigs[tunnelId]?['serviceEnabled'] == 'true' ? Colors.green : Colors.grey),
                tooltip: 'Auto-start on boot',
                onPressed: () => _showServiceDialog(tunnelId),
              ),
            if (isLocal && tunnel != null) ...[
            IconButton(
              icon: const Icon(Icons.copy, size: 20, color: Colors.grey),
              tooltip: 'Copy URL',
              onPressed: () {
                Clipboard.setData(ClipboardData(text: copyUrl));
                _showToast('URL copied to clipboard!', isInfo: true);
              },
            ),
            IconButton(
              icon: const Icon(Icons.qr_code, size: 20, color: Colors.grey),
              tooltip: 'Show QR Code',
              onPressed: () => _showQrDialog(copyUrl),
            ),
            IconButton(
              icon: const Icon(Icons.calendar_month, size: 18, color: Colors.grey),
              tooltip: 'Activity heatmap',
              onPressed: () => _showHeatmapDialog(copyUrl),
            ),
            IconButton(
              icon: const Icon(Icons.terminal, size: 20, color: Colors.grey),
              tooltip: 'View Logs',
              onPressed: () => _showLogsDialog(tunnel),
            ),
            IconButton(
              icon: const Icon(Icons.stop_circle, size: 28, color: Colors.redAccent),
              tooltip: 'Stop Tunnel',
              onPressed: (tunnelId != null && _busyTunnelIds.contains(tunnelId)) ? null : () => _stopTunnel(tunnel),
            ),
            IconButton(
              icon: const Icon(Icons.delete_outline, size: 24, color: Colors.redAccent),
              tooltip: 'Stop & Delete from Cloudflare',
              onPressed: (tunnelId != null && _busyTunnelIds.contains(tunnelId)) ? null : () => _deleteTunnel(tunnel: tunnel),
            ),
          ] else if (isLocal && pid != null) ...[
            IconButton(
              icon: const Icon(Icons.copy, size: 20, color: Colors.grey),
              tooltip: 'Copy URL',
              onPressed: () {
                Clipboard.setData(ClipboardData(text: copyUrl));
                _showToast('URL copied to clipboard!', isInfo: true);
              },
            ),
            IconButton(
              icon: const Icon(Icons.qr_code, size: 20, color: Colors.grey),
              tooltip: 'Show QR Code',
              onPressed: () => _showQrDialog(copyUrl),
            ),
            IconButton(
              icon: const Icon(Icons.calendar_month, size: 18, color: Colors.grey),
              tooltip: 'Activity heatmap',
              onPressed: () => _showHeatmapDialog(copyUrl),
            ),
            IconButton(
              icon: const Icon(Icons.terminal, size: 20, color: Colors.grey,
                  ),
              tooltip: 'View Logs',
              onPressed: () => _showDetachedLogsDialog(tunnelId),
            ),
            IconButton(
              icon: const Icon(Icons.stop_circle, size: 28, color: Colors.redAccent),
              tooltip: 'Kill external cloudflared process',
              onPressed: (tunnelId != null && _busyTunnelIds.contains(tunnelId)) ? null : () async {
                if (tunnelId != null && _busyTunnelIds.contains(tunnelId)) return;
                if (tunnelId != null) {
                  _busyTunnelIds.add(tunnelId);
                  _watcher.unwatch(tunnelId);
                  setState(() {});
                }
                try {
                  if (tunnelId != null) {
                    final client = DaemonClient();
                    final connected = await client.connect().timeout(const Duration(seconds: 3), onTimeout: () => false);
                    if (connected) {
                      await client.unbindTunnel(tunnelId).timeout(const Duration(seconds: 5), onTimeout: () => <String, dynamic>{'ok': false});
                      client.disconnect();
                    }
                  }
                  await CloudflaredService.forceKillPid(pid);
                  if (tunnelId != null) {
                    await CloudflaredService.killTunnelById(tunnelId);
                    _tunnelLocalProcess.remove(tunnelId);
                    final cfg = _tunnelConfigs[tunnelId];
                    _fireWebhook(DaemonEventType.tunnelStopped,
                      tunnelId: tunnelId,
                      hostname: cfg?['hostname'],
                      port: _pidToTunnelPort[pid],
                    );
                  }
                  _runningTunnels.removeWhere((r) => r.pid == pid);
                  _showToast('Killed cloudflared (pid $pid)', isInfo: true);
                  _fetchRemoteTunnels();
                } catch (e) {
                  _showToast('Failed to kill: $e', isError: true);
                }
                if (tunnelId != null) { _busyTunnelIds.remove(tunnelId); setState(() {}); }
              },
            ),
            if (tunnelId != null)
              IconButton(
                icon: const Icon(Icons.delete_outline, size: 24, color: Colors.redAccent),
                tooltip: 'Kill & Delete from Cloudflare',
                onPressed: _busyTunnelIds.contains(tunnelId) ? null : () => _deleteTunnel(tunnelId: tunnelId, pid: pid),
              ),
          ] else if (!isLocal && tunnelId != null) ...[
            IconButton(
              icon: const Icon(Icons.qr_code, size: 20, color: Colors.grey),
              tooltip: 'Show QR Code',
              onPressed: () => _showQrDialog(copyUrl),
            ),
            IconButton(
              icon: const Icon(Icons.calendar_month, size: 18, color: Colors.grey),
              tooltip: 'Activity heatmap',
              onPressed: () => _showHeatmapDialog(copyUrl),
            ),
            if (onBind != null)
              TextButton.icon(
                icon: const Icon(Icons.link, size: 16, color: Color(0xFFF6821F)),
                label: const Text('Bind', style: TextStyle(color: Color(0xFFF6821F), fontSize: 12)),
                onPressed: onBind,
              ),
            IconButton(
              icon: const Icon(Icons.delete_outline, size: 24, color: Colors.redAccent),
              tooltip: 'Delete from Cloudflare',
              onPressed: _busyTunnelIds.contains(tunnelId) ? null : () => _deleteRemoteTunnel(tunnelId),
            ),
          ]
            ],
          ),
        ],
      ),
    );
  }

  static const Map<String, Color> _tagColors = {
    'prod': Color(0xFFE53935),
    'production': Color(0xFFE53935),
    'staging': Color(0xFFFF8F00),
    'dev': Color(0xFF42A5F5),
    'development': Color(0xFF42A5F5),
    'api': Color(0xFF7C4DFF),
    'internal': Color(0xFF00ACC1),
    'testing': Color(0xFF43A047),
    'monitoring': Color(0xFFFDD835),
    'backend': Color(0xFF1E88E5),
    'frontend': Color(0xFF43A047),
    'database': Color(0xFF8E24AA),
    'auth': Color(0xFFE53935),
    'webhook': Color(0xFFFF8F00),
  };

  Color _tagColor(String tag) {
    return _tagColors[tag.toLowerCase()] ?? const Color(0xFF546E7A);
  }

  Widget _buildTagChips(String tags) {
    final parts = tags.split(',').map((t) => t.trim()).where((t) => t.isNotEmpty).toList();
    return Wrap(
      spacing: 4,
      children: parts.map((tag) {
        final display = tag.length > 12 ? '${tag.substring(0, 12)}…' : tag;
        return Tooltip(
          message: tag,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
            decoration: BoxDecoration(
              color: _tagColor(tag).withOpacity(0.15),
              borderRadius: BorderRadius.circular(4),
              border: Border.all(color: _tagColor(tag).withOpacity(0.4)),
            ),
            child: Text(display, style: TextStyle(fontSize: 9, color: _tagColor(tag), fontWeight: FontWeight.bold)),
          ),
        );
      }).toList(),
    );
  }

  static const List<String> _presetTags = [
    'prod', 'staging', 'dev', 'api', 'internal', 'testing', 'monitoring',
    'backend', 'frontend', 'database', 'auth', 'webhook',
  ];

  void _showNotesDialog(String tunnelId) {
    final cfg = _tunnelConfigs[tunnelId] ?? {};
    final notesController = TextEditingController(text: cfg['notes'] ?? '');
    final initialTags = (cfg['tags'] ?? '').split(',').map((t) => t.trim()).where((t) => t.isNotEmpty).toList();
    final selectedTags = ValueNotifier<List<String>>(List.from(initialTags));
    final tagInputController = TextEditingController();

    void _toggleTag(String tag) {
      final current = List<String>.from(selectedTags.value);
      if (current.contains(tag)) {
        current.remove(tag);
      } else {
        if (current.length >= 5) {
          _showToast('Max 5 tags allowed', isInfo: true);
          return;
        }
        current.add(tag);
      }
      selectedTags.value = current;
    }

    void _addCustomTag(String tag) {
      final trimmed = tag.trim();
      if (trimmed.isEmpty) return;
      final current = List<String>.from(selectedTags.value);
      if (!current.contains(trimmed)) {
        if (current.length >= 5) {
          _showToast('Max 5 tags allowed', isInfo: true);
          return;
        }
        current.add(trimmed);
        selectedTags.value = current;
      }
      tagInputController.clear();
    }

    showDialog(
      context: context,
      builder: (dialogCtx) => Dialog(
        backgroundColor: _panelBg(context),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        child: Container(
          width: 450,
          padding: const EdgeInsets.all(20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  const Icon(Icons.edit_note, color: Color(0xFFF6821F), size: 20),
                  const SizedBox(width: 10),
                  const Text('Tunnel Notes & Tags', style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
                  const Spacer(),
                  IconButton(
                    icon: const Icon(Icons.close, size: 18),
                    onPressed: () => Navigator.pop(dialogCtx),
                  ),
                ],
              ),
              const SizedBox(height: 16),
              const Text('Notes', style: TextStyle(fontSize: 12, color: Colors.grey)),
              const SizedBox(height: 6),
              TextField(
                controller: notesController,
                maxLines: 4,
                style: const TextStyle(fontSize: 13, fontFamily: 'monospace'),
                decoration: InputDecoration(
                  hintText: 'e.g. staging env, behind SSO, owned by @alice',
                  hintStyle: const TextStyle(fontSize: 12, color: Colors.grey),
                  filled: true,
                  fillColor: _cardBg(context),
                  border: OutlineInputBorder(borderRadius: BorderRadius.circular(8), borderSide: BorderSide.none),
                  contentPadding: const EdgeInsets.all(12),
                ),
              ),
              const SizedBox(height: 16),
              const Text('Tags', style: TextStyle(fontSize: 12, color: Colors.grey)),
              const SizedBox(height: 2),
              const Text('Max 5 tags', style: TextStyle(fontSize: 10, color: Colors.grey)),
              const SizedBox(height: 6),
              ValueListenableBuilder<List<String>>(
                valueListenable: selectedTags,
                builder: (context, tags, _) {
                  return Wrap(
                    spacing: 4,
                    runSpacing: 4,
                    children: tags.map((tag) => Container(
                      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                      decoration: BoxDecoration(
                        color: _tagColor(tag).withOpacity(0.15),
                        borderRadius: BorderRadius.circular(4),
                        border: Border.all(color: _tagColor(tag).withOpacity(0.4)),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(tag, style: TextStyle(fontSize: 10, color: _tagColor(tag), fontWeight: FontWeight.bold)),
                          const SizedBox(width: 4),
                          GestureDetector(
                            onTap: () => _toggleTag(tag),
                            child: Icon(Icons.close, size: 12, color: _tagColor(tag)),
                          ),
                        ],
                      ),
                    )).toList(),
                  );
                },
              ),
              const SizedBox(height: 8),
              const Text('Preset tags:', style: TextStyle(fontSize: 10, color: Colors.grey)),
              const SizedBox(height: 4),
              Wrap(
                spacing: 4,
                runSpacing: 4,
                children: _presetTags.map((tag) {
                  return ValueListenableBuilder<List<String>>(
                    valueListenable: selectedTags,
                    builder: (context, tags, _) {
                      final isSelected = tags.contains(tag);
                      final disabled = !isSelected && tags.length >= 5;
                      return GestureDetector(
                        onTap: disabled ? null : () => _toggleTag(tag),
                        child: Container(
                          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                          decoration: BoxDecoration(
                            color: isSelected ? _tagColor(tag).withOpacity(0.2) : _cardBg(context),
                            borderRadius: BorderRadius.circular(6),
                            border: Border.all(
                              color: isSelected ? _tagColor(tag).withOpacity(0.5) : _borderColor(context),
                            ),
                          ),
                          child: Text(
                            tag,
                            style: TextStyle(
                              fontSize: 10,
                              color: disabled ? Colors.grey : (isSelected ? _tagColor(tag) : Colors.grey),
                            ),
                          ),
                        ),
                      );
                    },
                  );
                }).toList(),
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  const Icon(Icons.add, size: 14, color: Colors.grey),
                  const SizedBox(width: 6),
                  Expanded(
                    child: ValueListenableBuilder<List<String>>(
                      valueListenable: selectedTags,
                      builder: (context, tags, _) {
                        final atMax = tags.length >= 5;
                        return Autocomplete<String>(
                          optionsBuilder: atMax
                              ? (_) => const []
                              : (textEditingValue) {
                                  final query = textEditingValue.text.trim();
                                  if (query.isEmpty) return _presetTags;
                                  return _presetTags.where((t) => t.toLowerCase().contains(query.toLowerCase()));
                                },
                          fieldViewBuilder: (context, controller, focusNode, onSubmitted) {
                            tagInputController.text = controller.text;
                            return TextField(
                              controller: controller,
                              focusNode: focusNode,
                              enabled: !atMax,
                              style: const TextStyle(fontSize: 12, fontFamily: 'monospace'),
                              decoration: InputDecoration(
                                hintText: atMax ? 'Max 5 tags reached' : 'Select or type custom…',
                                hintStyle: TextStyle(fontSize: 11, color: atMax ? Colors.redAccent.withOpacity(0.6) : Colors.grey),
                                filled: true,
                                fillColor: _cardBg(context),
                                border: OutlineInputBorder(borderRadius: BorderRadius.circular(6), borderSide: BorderSide.none),
                                contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                                isDense: true,
                              ),
                              onSubmitted: atMax ? null : (v) {
                                _addCustomTag(v);
                                controller.clear();
                              },
                            );
                          },
                          onSelected: atMax ? null : (option) {
                            _toggleTag(option);
                            tagInputController.clear();
                          },
                        );
                      },
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 20),
              SizedBox(
                width: double.infinity,
                height: 40,
                child: ElevatedButton(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: const Color(0xFFF6821F),
                    foregroundColor: Colors.white,
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                  ),
                  onPressed: () async {
                    final notes = notesController.text.trim();
                    final tags = selectedTags.value.join(',');
                    await CloudflaredService.saveTunnelNotes(
                      tunnelId,
                      notes: notes.isEmpty ? null : notes,
                      tags: tags.isEmpty ? null : tags,
                    );
                    if (mounted) {
                      setState(() {
                        _tunnelConfigs[tunnelId] ??= {};
                        _tunnelConfigs[tunnelId]!['notes'] = notes.isEmpty ? '' : notes;
                        _tunnelConfigs[tunnelId]!['tags'] = tags.isEmpty ? '' : tags;
                      });
                    }
                    Navigator.pop(dialogCtx);
                  },
                  child: const Text('Save', style: TextStyle(fontSize: 14, fontWeight: FontWeight.bold)),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _showQrDialog(String url) {
    showDialog(
      context: context,
      builder: (context) {
        return Dialog(
          backgroundColor: _cardBg(context),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
          child: Container(
            width: 340,
            padding: const EdgeInsets.all(20),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  children: [
                    const Icon(Icons.qr_code_2, color: Color(0xFFF6821F)),
                    const SizedBox(width: 8),
                    const Text(
                      'Scan to open',
                      style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
                    ),
                    const Spacer(),
                    IconButton(
                      icon: const Icon(Icons.close, size: 20),
                      onPressed: () => Navigator.pop(context),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                Container(
                  padding: const EdgeInsets.all(16),
                  decoration: BoxDecoration(
                    color: Colors.white,
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: QrImageView(
                    data: url,
                    version: QrVersions.auto,
                    size: 240,
                    backgroundColor: Colors.white,
                    eyeStyle: QrEyeStyle(
                      eyeShape: QrEyeShape.square,
                      color: _panelBg(context),
                    ),
                    dataModuleStyle: QrDataModuleStyle(
                      dataModuleShape: QrDataModuleShape.square,
                      color: _panelBg(context),
                    ),
                    errorStateBuilder: (context, err) => Container(
                      width: 240,
                      height: 240,
                      alignment: Alignment.center,
                      child: Text('QR error: $err', style: const TextStyle(color: Colors.red)),
                    ),
                  ),
                ),
                const SizedBox(height: 16),
                SelectableText(
                  url,
                  style: const TextStyle(fontSize: 12, color: Colors.white70, fontFamily: 'monospace'),
                  textAlign: TextAlign.center,
                  maxLines: 2,
                ),
                const SizedBox(height: 12),
                Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    TextButton.icon(
                      icon: const Icon(Icons.copy, size: 16, color: Colors.white70),
                      label: const Text('Copy URL', style: TextStyle(color: Colors.white70)),
                      onPressed: () {
                        Clipboard.setData(ClipboardData(text: url));
                        _showToast('URL copied to clipboard!', isInfo: true);
                      },
                    ),
                    const SizedBox(width: 8),
                    TextButton.icon(
                      icon: const Icon(Icons.open_in_new, size: 16, color: Color(0xFFF6821F)),
                      label: const Text('Open', style: TextStyle(color: Color(0xFFF6821F))),
                      onPressed: () async {
                        final uri = Uri.parse(url);
                        var launched = false;
                        try {
                          launched = await launchUrl(uri, mode: LaunchMode.externalApplication);
                        } catch (e) {
                          launched = false;
                        }
                        if (!launched && Platform.isLinux) {
                          try {
                            final result = await Process.run('xdg-open', [url]);
                            launched = result.exitCode == 0;
                          } catch (e) {
                            launched = false;
                          }
                        }
                        if (!launched) {
                          _showToast('Could not open browser. Install xdg-utils.', isError: true);
                        }
                      },
                    ),
                  ],
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  void _showServiceDialog(String tunnelId) async {
    final cfg = _tunnelConfigs[tunnelId] ?? {};
    final hostname = cfg['hostname'] ?? '';

    if (!mounted) return;
    showDialog(
      context: context,
      builder: (context) {
        return StatefulBuilder(
          builder: (context, setDialogState) {
            final serviceEnabled = _tunnelConfigs[tunnelId]?['serviceEnabled'] == 'true';
            return Dialog(
              backgroundColor: _panelBg(context),
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
              child: Container(
                width: 360,
                padding: const EdgeInsets.all(20),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        const Icon(Icons.shield, color: Color(0xFFF6821F), size: 20),
                        const SizedBox(width: 10),
                        const Text('Auto-start', style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
                        const Spacer(),
                        IconButton(
                          icon: const Icon(Icons.close, size: 18),
                          onPressed: () => Navigator.pop(context),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    Text(hostname, style: const TextStyle(fontSize: 12, color: Colors.grey)),
                    const SizedBox(height: 16),
                    SwitchListTile(
                      title: const Text('Auto-start on boot', style: TextStyle(fontSize: 14)),
                      subtitle: Text(
                        _isDaemonRunning
                            ? 'Daemon is running — this tunnel will auto-start on boot'
                            : _isDaemonInstalled
                                ? 'Daemon installed — this tunnel will auto-start when the daemon runs'
                                : 'Daemon not installed — start the daemon first via the sidebar',
                        style: TextStyle(fontSize: 11, color: _isDaemonRunning || _isDaemonInstalled ? Colors.grey : Colors.redAccent),
                      ),
                      value: serviceEnabled,
                      activeThumbColor: const Color(0xFFF6821F),
                      onChanged: (_isDaemonRunning || _isDaemonInstalled) ? (v) {
                        _tunnelConfigs[tunnelId] ??= {};
                        _tunnelConfigs[tunnelId]!['serviceEnabled'] = v.toString();
                        setDialogState(() {});
                        if (mounted) setState(() {});
                        _performServiceToggle(tunnelId, v);
                      } : null,
                    ),
                    const SizedBox(height: 8),
                    const Text(
                      'Requires the background daemon to be installed (see Settings). Without it, this flag has no effect.',
                      style: TextStyle(fontSize: 11, color: Colors.grey),
                    ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );
  }

  void _showHeatmapDialog(String url) {
    final counts = _tunnelActivity[url] ?? const {};
    final max = counts.isEmpty ? 0 : counts.values.reduce((a, b) => a > b ? a : b);
    showDialog(
      context: context,
      builder: (context) => Dialog(
        backgroundColor: _panelBg(context),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        child: Container(
          width: 360,
          padding: const EdgeInsets.all(20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  const Icon(Icons.calendar_month, color: Color(0xFFF6821F), size: 20),
                  const SizedBox(width: 10),
                  const Text('Activity Heatmap', style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
                  const Spacer(),
                  IconButton(
                    icon: const Icon(Icons.close, size: 18),
                    onPressed: () => Navigator.pop(context),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              SizedBox(
                width: double.infinity,
                child: TunnelHeatmap(dayCounts: counts, maxCount: max),
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _showLogsDialog(ActiveTunnel tunnel) {
    showDialog(
      context: context,
      builder: (context) {
        final logsNotifier = ValueNotifier<List<String>>(List.from(tunnel.logs.value));
        if (tunnel.tunnelId != null && logsNotifier.value.isEmpty) {
          _daemonClient.getTunnelLogs(tunnel.tunnelId!).then((result) {
            if (result['ok'] == true && result['logs'] is List) {
              logsNotifier.value = List<String>.from(result['logs']);
            }
          }).catchError((_) {});
        }
        return Dialog(
          backgroundColor: _panelBg(context),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
          child: Container(
            width: 600,
            height: 400,
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    const Icon(Icons.terminal, color: Colors.greenAccent),
                    const SizedBox(width: 8),
                    Text('Logs for Port ${tunnel.localPort}', style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
                    const Spacer(),
                    IconButton(icon: const Icon(Icons.close), onPressed: () => Navigator.pop(context)),
                  ],
                ),
                Divider(color: _borderColor(context)),
                Expanded(
                  child: ValueListenableBuilder<List<String>>(
                    valueListenable: logsNotifier,
                    builder: (context, logs, child) {
                      if (logs.isEmpty) return const Center(child: Text('No logs available yet.', style: const TextStyle(color: Colors.grey)));
                      return ListView.builder(
                        itemCount: logs.length,
                        itemBuilder: (context, index) {
                          return Text(logs[index], style: const TextStyle(fontFamily: 'monospace', fontSize: 12, color: Colors.white70));
                        },
                      );
                    },
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  void _showDetachedLogsDialog(String? tunnelId) {
    if (tunnelId == null) {
      _showLogsUnavailableDialog();
      return;
    }
    final logsNotifier = ValueNotifier<List<String>>([]);
    _daemonClient.getTunnelLogs(tunnelId).then((result) {
      if (result['ok'] == true && result['logs'] is List) {
        logsNotifier.value = List<String>.from(result['logs']);
      }
    }).catchError((_) {});
    showDialog(
      context: context,
      builder: (context) => Dialog(
        backgroundColor: _panelBg(context),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        child: Container(
          width: 600,
          height: 400,
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  const Icon(Icons.terminal, color: Colors.greenAccent),
                  const SizedBox(width: 8),
                  Text('Logs for $tunnelId', style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
                  const Spacer(),
                  IconButton(icon: const Icon(Icons.close), onPressed: () => Navigator.pop(context)),
                ],
              ),
              Divider(color: _borderColor(context)),
              Expanded(
                child: ValueListenableBuilder<List<String>>(
                  valueListenable: logsNotifier,
                  builder: (context, logs, child) {
                    if (logs.isEmpty) return const Center(child: Text('Fetching logs from daemon...', style: TextStyle(color: Colors.grey)));
                    return ListView.builder(
                      itemCount: logs.length,
                      itemBuilder: (context, index) {
                        return Text(logs[index], style: const TextStyle(fontFamily: 'monospace', fontSize: 12, color: Colors.white70));
                      },
                    );
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _showLogsUnavailableDialog() {
    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        backgroundColor: _cardBg(context),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        title: const Row(
          children: [
            Icon(Icons.info_outline, color: Colors.orangeAccent),
            SizedBox(width: 8),
            Text('Logs unavailable'),
          ],
        ),
        content: const Text(
          'This cloudflared process was started outside this app session, so its log stream was never captured. To see live logs, stop the tunnel and start a new one from the app.',
          style: TextStyle(color: Colors.white70),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('OK', style: TextStyle(color: Colors.orangeAccent)),
          ),
        ],
      ),
    );
  }
}

class ActiveTunnel {
  final String? tunnelId;
  final String? name;
  final int localPort;
  String url;
  Process? process;
  int? pid;
  final ValueNotifier<List<String>> logs;
  StreamSubscription? _logSub1;
  StreamSubscription? _logSub2;

  ActiveTunnel({
    this.tunnelId,
    this.name,
    required this.localPort,
    required this.url,
    this.process,
    this.pid,
    required this.logs,
  });

  void replaceProcess(Process? newProcess) {
    _logSub1?.cancel();
    _logSub2?.cancel();
    process = newProcess;
    if (newProcess != null) {
      pid = newProcess.pid;
      _logSub1 = newProcess.stdout.transform(utf8.decoder).listen((data) {
        logs.value = [...logs.value, data];
      });
      _logSub2 = newProcess.stderr.transform(utf8.decoder).listen((data) {
        logs.value = [...logs.value, data];
      });
    }
  }
}

class BindDomainDialog extends StatefulWidget {
  final int localPort;
  const BindDomainDialog({super.key, required this.localPort});

  @override
  State<BindDomainDialog> createState() => _BindDomainDialogState();
}

class InspectorConfigDialog extends StatefulWidget {
  final OpenPort service;
  const InspectorConfigDialog({super.key, required this.service});

  @override
  State<InspectorConfigDialog> createState() => _InspectorConfigDialogState();
}

class _InspectorConfigDialogState extends State<InspectorConfigDialog> {
  late final TextEditingController _listenController;
  late final TextEditingController _targetController;

  @override
  void initState() {
    super.initState();
    _listenController = TextEditingController(text: '${widget.service.port + 1}');
    _targetController = TextEditingController(text: '${widget.service.port}');
  }

  @override
  void dispose() {
    _listenController.dispose();
    _targetController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      backgroundColor: _cardBg(context),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      title: const Row(
        children: [
          Icon(Icons.visibility, color: Color(0xFFF6821F)),
          SizedBox(width: 8),
          Text('Start HTTP Inspector', style: TextStyle(fontWeight: FontWeight.bold)),
        ],
      ),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Service on :${widget.service.port} (${widget.service.processName}) will be moved to a different port. The inspector will proxy between the two.',
            style: const TextStyle(color: Colors.white70, fontSize: 12),
          ),
          const SizedBox(height: 16),
          TextField(
            controller: _listenController,
            keyboardType: TextInputType.number,
               decoration: InputDecoration(
              labelText: 'Inspector listen port',
              filled: true,
              fillColor: _panelBg(context),
              border: OutlineInputBorder(borderSide: BorderSide.none),
            ),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _targetController,
            keyboardType: TextInputType.number,
               decoration: InputDecoration(
              labelText: 'Upstream port (your real service)',
              filled: true,
              fillColor: _panelBg(context),
              border: OutlineInputBorder(borderSide: BorderSide.none),
            ),
          ),
          const SizedBox(height: 12),
          Container(
            padding: const EdgeInsets.all(8),
            decoration: BoxDecoration(
              color: _panelBg(context),
              borderRadius: BorderRadius.circular(6),
            ),
            child: const Text(
              'Workflow: 1) stop the service on :PORT, 2) restart it on the upstream port, 3) click Bind on :INSPECTOR_PORT, 4) all tunneled traffic will be logged here.',
              style: TextStyle(color: Colors.grey, fontSize: 11),
            ),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel', style: TextStyle(color: Colors.grey)),
        ),
        ElevatedButton(
          onPressed: () {
            final listen = int.tryParse(_listenController.text.trim());
            final target = int.tryParse(_targetController.text.trim());
            if (listen == null || target == null || listen <= 0 || target <= 0) {
              return;
            }
            Navigator.pop(context, {'listen': listen, 'target': target});
          },
          style: ElevatedButton.styleFrom(
            backgroundColor: const Color(0xFFF6821F),
            foregroundColor: Colors.white,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
          ),
          child: const Text('Start Inspector'),
        ),
      ],
    );
  }
}

class BindPortDialog extends StatefulWidget {
  final Map<String, Map<String, String>> tunnelConfigs;
  final String tunnelId;
  final List<OpenPort> openPorts;

  const BindPortDialog({
    super.key,
    required this.tunnelConfigs,
    required this.tunnelId,
    required this.openPorts,
  });

  @override
  State<BindPortDialog> createState() => _BindPortDialogState();
}

class _BindPortDialogState extends State<BindPortDialog> {
  late int _selectedPort;
  late String _selectedProtocol;
  final TextEditingController _portController = TextEditingController();

  @override
  void initState() {
    super.initState();
    final existing = widget.tunnelConfigs[widget.tunnelId];
    final service = existing?['service'] ?? '';
    final match = RegExp(r'localhost:(\d+)').firstMatch(service);
    _selectedPort = match != null ? int.parse(match.group(1)!) : (widget.openPorts.isNotEmpty ? widget.openPorts.first.port : 8080);
    _portController.text = '$_selectedPort';
    if (service.startsWith('ssh://') || _selectedPort == 22 || _selectedPort == 2222) {
      _selectedProtocol = 'ssh';
    } else if (service.startsWith('https://') || _selectedPort == 443 || _selectedPort == 8443) {
      _selectedProtocol = 'https';
    } else if (service.startsWith('tcp://')) {
      _selectedProtocol = 'tcp';
    } else if (service.startsWith('rdp://') || _selectedPort == 3389) {
      _selectedProtocol = 'rdp';
    } else {
      _selectedProtocol = 'http';
    }
  }

  @override
  void dispose() {
    _portController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final cfg = widget.tunnelConfigs[widget.tunnelId];
    final hostname = cfg?['hostname'] ?? widget.tunnelId.substring(0, 8);
    final fullDomain = hostname.contains('.') ? hostname : 'https://$hostname';
    return AlertDialog(
      backgroundColor: _cardBg(context),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      title: Row(
        children: [
          const Icon(Icons.link, color: Color(0xFFF6821F)),
          const SizedBox(width: 8),
          Expanded(
            child: Text('Bind $fullDomain → local port', style: const TextStyle(fontWeight: FontWeight.bold), overflow: TextOverflow.ellipsis),
          ),
        ],
      ),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            'Reconfigures the tunnel to point at a local port, then starts cloudflared. Existing DNS stays as-is.',
            style: TextStyle(color: Colors.white70, fontSize: 12),
          ),
          const SizedBox(height: 16),
          if (widget.openPorts.isNotEmpty) ...[
            const Text('Quick pick from listening ports:', style: TextStyle(color: Colors.grey, fontSize: 11)),
            const SizedBox(height: 8),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: widget.openPorts.map((p) {
                final selected = p.port == _selectedPort;
                return ChoiceChip(
                  label: Text('${p.port}  ·  ${p.processName}', style: const TextStyle(fontSize: 11)),
                  selected: selected,
                  selectedColor: const Color(0xFFF6821F).withOpacity(0.3),
                  backgroundColor: _panelBg(context),
                  side: BorderSide(color: selected ? const Color(0xFFF6821F) : _borderColor(context)),
                  onSelected: (_) {
                    setState(() {
                      _selectedPort = p.port;
                      _portController.text = '${p.port}';
                      if (_selectedPort == 22 || _selectedPort == 2222) {
                        _selectedProtocol = 'ssh';
                      } else if (_selectedPort == 443 || _selectedPort == 8443) {
                        _selectedProtocol = 'https';
                      } else if (_selectedPort == 3389) {
                        _selectedProtocol = 'rdp';
                      }
                    });
                  },
                );
              }).toList(),
            ),
            const SizedBox(height: 12),
          ],
          DropdownButtonFormField<String>(
            value: _selectedProtocol,
            decoration: InputDecoration(
              labelText: 'Protocol',
              filled: true,
              fillColor: _panelBg(context),
              border: OutlineInputBorder(borderRadius: BorderRadius.circular(8), borderSide: BorderSide.none),
            ),
            dropdownColor: _cardBg(context),
            items: const [
              DropdownMenuItem(value: 'http', child: Text('HTTP (http://)')),
              DropdownMenuItem(value: 'https', child: Text('HTTPS (https://)')),
              DropdownMenuItem(value: 'ssh', child: Text('SSH (ssh://)')),
              DropdownMenuItem(value: 'tcp', child: Text('Raw TCP (tcp://)')),
              DropdownMenuItem(value: 'rdp', child: Text('RDP (rdp://)')),
            ],
            onChanged: (val) => setState(() => _selectedProtocol = val ?? 'http'),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _portController,
            keyboardType: TextInputType.number,
            decoration: InputDecoration(
              labelText: 'Port',
              filled: true,
              fillColor: _panelBg(context),
              border: OutlineInputBorder(borderSide: BorderSide.none),
            ),
            onChanged: (v) {
              final p = int.tryParse(v);
              if (p != null) {
                _selectedPort = p;
                if (_selectedPort == 22 || _selectedPort == 2222) {
                  setState(() => _selectedProtocol = 'ssh');
                } else if (_selectedPort == 443 || _selectedPort == 8443) {
                  setState(() => _selectedProtocol = 'https');
                } else if (_selectedPort == 3389) {
                  setState(() => _selectedProtocol = 'rdp');
                }
              }
            },
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel', style: TextStyle(color: Colors.grey)),
        ),
        ElevatedButton(
          onPressed: () {
            final p = int.tryParse(_portController.text.trim());
            if (p == null || p <= 0 || p > 65535) return;
            Navigator.pop(context, {'port': p, 'protocol': _selectedProtocol});
          },
          style: ElevatedButton.styleFrom(
            backgroundColor: const Color(0xFFF6821F),
            foregroundColor: Colors.white,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
          ),
          child: const Text('Bind'),
        ),
      ],
    );
  }
}

class _BindDomainDialogState extends State<BindDomainDialog> {
  final _subdomainController = TextEditingController();
  List<Map<String, dynamic>> _zones = [];
  Map<String, dynamic>? _selectedZone;
  String _selectedProtocol = 'http';
  bool _serviceEnabled = false;
  bool _isLoading = true;

  @override
  void initState() {
    super.initState();
    final p = widget.localPort;
    if (p == 22 || p == 2222) {
      _selectedProtocol = 'ssh';
    } else if (p == 443 || p == 8443) {
      _selectedProtocol = 'https';
    } else if (p == 3389) {
      _selectedProtocol = 'rdp';
    }
    _fetchZones();
  }

  Future<void> _fetchZones() async {
    final zones = await CloudflareService.getZones();
    setState(() {
      _zones = zones;
      if (_zones.isNotEmpty) _selectedZone = _zones.first;
      _isLoading = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      backgroundColor: _cardBg(context),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      title: Text('Bind Port ${widget.localPort} to Domain', style: const TextStyle(fontWeight: FontWeight.bold)),
      content: _isLoading
          ? const SizedBox(height: 100, child: Center(child: CircularProgressIndicator()))
          : Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (_zones.isEmpty)
                  const Text('No domains found in your Cloudflare account. Please add a site first.', style: TextStyle(color: Colors.redAccent))
                else ...[
                  DropdownButtonFormField<String>(
                    value: _selectedProtocol,
                    decoration: InputDecoration(
                      labelText: 'Service Protocol',
                      filled: true,
                      fillColor: _panelBg(context),
                      border: OutlineInputBorder(borderRadius: BorderRadius.circular(8), borderSide: BorderSide.none),
                    ),
                    dropdownColor: _cardBg(context),
                    items: const [
                      DropdownMenuItem(value: 'http', child: Text('HTTP (http://)')),
                      DropdownMenuItem(value: 'https', child: Text('HTTPS (https://)')),
                      DropdownMenuItem(value: 'ssh', child: Text('SSH (ssh://)')),
                      DropdownMenuItem(value: 'tcp', child: Text('Raw TCP (tcp://)')),
                      DropdownMenuItem(value: 'rdp', child: Text('RDP (rdp://)')),
                    ],
                    onChanged: (val) => setState(() => _selectedProtocol = val ?? 'http'),
                  ),
                  if (_selectedProtocol == 'ssh') ...[
                    const SizedBox(height: 8),
                    const Text(
                      '💡 SSH via Cloudflare Tunnel: Connect via "cloudflared access ssh" or Cloudflare Access web browser terminal.',
                      style: TextStyle(color: Color(0xFFF6821F), fontSize: 11),
                    ),
                  ],
                  const SizedBox(height: 16),
                  TextField(
                    controller: _subdomainController,
                    decoration: InputDecoration(
                      labelText: 'Subdomain (leave empty for main domain)',
                      filled: true,
                      fillColor: _panelBg(context),
                      border: OutlineInputBorder(borderRadius: BorderRadius.circular(8), borderSide: BorderSide.none),
                    ),
                  ),
                  const SizedBox(height: 6),
                  ValueListenableBuilder<TextEditingValue>(
                    valueListenable: _subdomainController,
                    builder: (context, val, _) {
                      final text = val.text.trim();
                      final isApex = text.isEmpty || text == '@';
                      final zoneName = _selectedZone?['name'] ?? 'Domain';
                      return Row(
                        children: [
                          Icon(Icons.language, size: 14, color: isApex ? const Color(0xFFF6821F) : Colors.grey),
                          const SizedBox(width: 4),
                          Text(
                            isApex ? 'Target: Main domain ($zoneName)' : 'Target: $text.$zoneName',
                            style: TextStyle(
                              fontSize: 11,
                              color: isApex ? const Color(0xFFF6821F) : Colors.grey,
                              fontWeight: isApex ? FontWeight.w600 : FontWeight.normal,
                            ),
                          ),
                        ],
                      );
                    },
                  ),
                  const SizedBox(height: 12),
                  DropdownButtonFormField<Map<String, dynamic>>(
                    value: _selectedZone,
                    decoration: InputDecoration(
                      labelText: 'Zone / Domain',
                      filled: true,
                      fillColor: _panelBg(context),
                      border: OutlineInputBorder(borderRadius: BorderRadius.circular(8), borderSide: BorderSide.none),
                    ),
                    dropdownColor: _cardBg(context),
                    items: _zones.map((zone) {
                      return DropdownMenuItem<Map<String, dynamic>>(
                        value: zone,
                        child: Text(zone['name']),
                      );
                    }).toList(),
                    onChanged: (val) => setState(() => _selectedZone = val),
                  ),
                  const SizedBox(height: 8),
                  CheckboxListTile(
                    contentPadding: EdgeInsets.zero,
                    dense: true,
                    activeColor: const Color(0xFFF6821F),
                    title: const Text('Auto-start on boot', style: TextStyle(fontSize: 13)),
                    value: _serviceEnabled,
                    onChanged: (val) => setState(() => _serviceEnabled = val ?? false),
                  ),
                ]
              ],
            ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel', style: TextStyle(color: Colors.grey)),
        ),
        if (!_isLoading && _zones.isNotEmpty)
          ElevatedButton(
            onPressed: () {
              final sub = _subdomainController.text.trim();
              if (_selectedZone == null) return;
              Navigator.pop(context, {'subdomain': sub, 'zone': _selectedZone, 'protocol': _selectedProtocol, 'serviceEnabled': _serviceEnabled});
            },
            style: ElevatedButton.styleFrom(
              backgroundColor: const Color(0xFFF6821F),
              foregroundColor: Colors.white,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
            ),
            child: const Text('Bind'),
          ),
      ],
    );
  }
}
