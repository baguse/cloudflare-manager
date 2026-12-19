import 'dart:convert';
import 'dart:io';

class AppStorage {
  static final AppStorage instance = AppStorage._();
  AppStorage._();

  Future<void> _writeLock = Future.value();

  File get _file {
    final home = Platform.environment['HOME'] ?? '/tmp';
    return File('$home/.cloudflared/app-settings.json');
  }

  Future<Map<String, dynamic>> readAll() async {
    try {
      if (await _file.exists()) {
        final content = await _file.readAsString();
        if (content.isNotEmpty) {
          final data = json.decode(content);
          if (data is Map<String, dynamic>) return data;
        }
      }
    } catch (_) {}
    return {};
  }

  Future<void> _writeAll(Map<String, dynamic> data) async {
    final dir = _file.parent;
    if (!await dir.exists()) await dir.create(recursive: true);
    final tmp = File('${_file.path}.tmp.${pid}');
    await tmp.writeAsString(json.encode(data), flush: true);
    if (!Platform.isWindows) {
      try {
        await Process.run('chmod', ['600', tmp.path]);
      } catch (_) {}
    }
    await tmp.rename(_file.path);
  }

  Future<String?> read({required String key}) async {
    final data = await readAll();
    return data[key]?.toString();
  }

  Future<void> write({required String key, required String? value}) {
    final next = _writeLock.then((_) async {
      final data = await readAll();
      if (value == null) {
        data.remove(key);
      } else {
        data[key] = value;
      }
      await _writeAll(data);
    });
    _writeLock = next.catchError((_) {});
    return next;
  }

  Future<void> delete({required String key}) => write(key: key, value: null);
}
