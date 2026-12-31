import 'dart:convert';
import 'dart:io';

/// Thread-safe (async-serialized) atomic JSON file helper with optional `chmod 600`.
class JsonFileStore {
  static final Map<String, Future<void>> _locks = {};

  static Future<T> _withLock<T>(String path, Future<T> Function() fn) {
    final prev = _locks[path] ?? Future.value();
    final next = prev.then((_) => fn());
    _locks[path] = next.then((_) {}, onError: (_) {});
    return next;
  }

  static Future<Map<String, dynamic>> readMap(File file) async {
    try {
      if (await file.exists()) {
        final content = await file.readAsString();
        if (content.isNotEmpty) {
          final data = json.decode(content);
          if (data is Map) return Map<String, dynamic>.from(data);
        }
      }
    } catch (_) {}
    return {};
  }

  static Future<void> writeAtomic(
    File file,
    Object data, {
    bool restrictPermissions = true,
  }) async {
    await file.parent.create(recursive: true);
    final tmp = File('${file.path}.tmp.$pid.${DateTime.now().microsecondsSinceEpoch}');
    await tmp.writeAsString(json.encode(data), flush: true);
    if (restrictPermissions && !Platform.isWindows) {
      try {
        await Process.run('chmod', ['600', tmp.path]);
      } catch (_) {}
    }
    await tmp.rename(file.path);
  }

  static Future<void> updateMap(
    File file,
    void Function(Map<String, dynamic> map) mutate, {
    bool restrictPermissions = true,
  }) {
    return _withLock(file.path, () async {
      final map = await readMap(file);
      mutate(map);
      await writeAtomic(file, map, restrictPermissions: restrictPermissions);
    });
  }
}
