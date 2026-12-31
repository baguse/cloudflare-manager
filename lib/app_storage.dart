import 'dart:io';
import 'json_file_store.dart';

class AppStorage {
  static final AppStorage instance = AppStorage._();
  AppStorage._();

  File get _file {
    final home = Platform.environment['HOME'] ?? '/tmp';
    return File('$home/.cloudflared/app-settings.json');
  }

  Future<Map<String, dynamic>> readAll() => JsonFileStore.readMap(_file);

  Future<String?> read({required String key}) async {
    final data = await readAll();
    return data[key]?.toString();
  }

  Future<void> write({required String key, required String? value}) {
    return JsonFileStore.updateMap(_file, (data) {
      if (value == null) {
        data.remove(key);
      } else {
        data[key] = value;
      }
    });
  }

  Future<void> delete({required String key}) => write(key: key, value: null);
}
