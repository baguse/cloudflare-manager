import 'dart:async';
import 'dart:io';
import 'app_storage.dart';
import 'package:tray_manager/tray_manager.dart';
import 'package:window_manager/window_manager.dart';

class TrayService {
  TrayService._();
  static final instance = TrayService._();

  final _storage = AppStorage.instance;
  bool _closeToTray = false;
  bool _autoStart = false;
  bool _initialized = false;
  final _showWindowController = StreamController<void>.broadcast();

  TrayIcon? _trayIcon;
  Menu? _menu;
  MenuItem? _showItem;
  MenuItem? _quitItem;
  ListenerId? _trayListenerId;
  ListenerId? _showListenerId;
  ListenerId? _quitListenerId;
  ListenerId? _windowCloseListenerId;

  Stream<void> get onShowWindow => _showWindowController.stream;
  bool get closeToTray => _closeToTray;
  bool get autoStart => _autoStart;

  Future<void> init() async {
    if (_initialized) return;
    _initialized = true;

    _closeToTray = await _storage.read(key: 'close_to_tray') == 'true';
    _autoStart = await _storage.read(key: 'auto_start') == 'true';

    final window = WindowManager.instance.getCurrent();
    if (window != null) {
      _windowCloseListenerId = window.addListener((event) {
        if (event is WindowCloseRequestedEvent && _closeToTray) {
          event.request.cancel();
          window.hide();
        }
      });
    }

    if (_closeToTray) {
      await _showTray();
    }
    if (_autoStart) {
      await _enableAutoStart();
    }
  }

  Future<void> setCloseToTray(bool value) async {
    _closeToTray = value;
    await _storage.write(key: 'close_to_tray', value: value.toString());

    if (value) {
      await _showTray();
    } else {
      await _hideTray();
    }
  }

  Future<void> setAutoStart(bool value) async {
    _autoStart = value;
    await _storage.write(key: 'auto_start', value: value.toString());

    if (value) {
      await _enableAutoStart();
    } else {
      await _disableAutoStart();
    }
  }

  Future<void> handleWindowClose() async {
    final window = WindowManager.instance.getCurrent();
    if (window == null) return;
    if (_closeToTray) {
      window.hide();
    } else {
      window.close();
    }
  }

  Future<void> showWindow() async {
    final window = WindowManager.instance.getCurrent();
    if (window == null) return;
    window.show();
    window.focus();
  }

  Future<void> _showTray() async {
    if (_trayIcon != null) {
      _trayIcon!.setVisible(true);
      return;
    }

    final trayIcon = TrayIcon.create();
    if (trayIcon == null) return;
    _trayIcon = trayIcon;

    trayIcon.icon = ImageAsset.fromAsset('assets/tray_icon.png');
    trayIcon.setTooltip('Cloudflare Manager');

    final menu = Menu.create();
    if (menu != null) {
      _menu = menu;
      final showItem = MenuItem.createWithLabelAndType('Show Window', MenuItemType.normal);
      if (showItem != null) {
        _showItem = showItem;
        _showListenerId = showItem.addListener((event) {
          if (event is MenuItemClickedEvent) showWindow();
        });
        menu.addItem(showItem);
      }

      final quitItem = MenuItem.createWithLabelAndType('Quit', MenuItemType.normal);
      if (quitItem != null) {
        _quitItem = quitItem;
        _quitListenerId = quitItem.addListener((event) {
          if (event is MenuItemClickedEvent) _forceQuit();
        });
        menu.addItem(quitItem);
      }

      trayIcon.setContextMenu(menu);
      trayIcon.setContextMenuTrigger(ContextMenuTrigger.rightClicked);
    }

    _trayListenerId = trayIcon.addListener((event) {
      if (event is TrayIconClickedEvent) {
        showWindow();
      }
    });

    trayIcon.setVisible(true);
  }

  Future<void> _hideTray() async {
    if (_trayIcon == null) return;
    _trayIcon!.setVisible(false);
    if (_trayListenerId != null) {
      _trayIcon!.removeListener(_trayListenerId!);
      _trayListenerId = null;
    }
    if (_showListenerId != null && _showItem != null) {
      _showItem!.removeListener(_showListenerId!);
      _showListenerId = null;
    }
    if (_quitListenerId != null && _quitItem != null) {
      _quitItem!.removeListener(_quitListenerId!);
      _quitListenerId = null;
    }
    _trayIcon!.dispose();
    _trayIcon = null;
    _menu?.dispose();
    _menu = null;
    _showItem = null;
    _quitItem = null;
  }

  Future<void> _forceQuit() async {
    _closeToTray = false;
    await _hideTray();
    final window = WindowManager.instance.getCurrent();
    if (_windowCloseListenerId != null && window != null) {
      window.removeListener(_windowCloseListenerId!);
      _windowCloseListenerId = null;
    }
    window?.close();
    exit(0);
  }

  Future<void> _enableAutoStart() async {
    try {
      if (Platform.isLinux) {
        await _createLinuxAutostart();
      } else if (Platform.isMacOS) {
        await _createMacAutostart();
      }
    } catch (_) {}
  }

  Future<void> _disableAutoStart() async {
    try {
      if (Platform.isLinux) {
        await _removeLinuxAutostart();
      } else if (Platform.isMacOS) {
        await _removeMacAutostart();
      }
    } catch (_) {}
  }

  Future<void> _createLinuxAutostart() async {
    final home = Platform.environment['HOME'] ?? '/tmp';
    final dir = Directory('$home/.config/autostart');
    if (!await dir.exists()) await dir.create(recursive: true);
    final file = File('${dir.path}/cloudflare-manager.desktop');
    final exe = Platform.resolvedExecutable;
    await file.writeAsString('''
[Desktop Entry]
Type=Application
Name=Cloudflare Manager
Exec=$exe --hidden
Hidden=false
NoDisplay=true
X-GNOME-Autostart-enabled=true
''');
  }

  Future<void> _removeLinuxAutostart() async {
    final home = Platform.environment['HOME'] ?? '/tmp';
    final file = File('$home/.config/autostart/cloudflare-manager.desktop');
    if (await file.exists()) await file.delete();
  }

  Future<void> _createMacAutostart() async {
    final home = Platform.environment['HOME'] ?? '/tmp';
    final plistDir = Directory('$home/Library/LaunchAgents');
    if (!await plistDir.exists()) await plistDir.create(recursive: true);
    final file = File('${plistDir.path}/com.cloudflare.manager.plist');
    final exe = Platform.resolvedExecutable;
    await file.writeAsString('''
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.cloudflare.manager</string>
    <key>ProgramArguments</key>
    <array>
        <string>$exe</string>
        <string>--hidden</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
</dict>
</plist>
''');
  }

  Future<void> _removeMacAutostart() async {
    final home = Platform.environment['HOME'] ?? '/tmp';
    final file = File('$home/Library/LaunchAgents/com.cloudflare.manager.plist');
    if (await file.exists()) await file.delete();
  }
}
