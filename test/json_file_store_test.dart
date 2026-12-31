import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:cloudflare_manager/json_file_store.dart';

void main() {
  test('JsonFileStore serializes concurrent updateMap writes without data loss', () async {
    final tmpDir = await Directory.systemTemp.createTemp('json_file_store_test_');
    try {
      final file = File('${tmpDir.path}/state.json');
      await Future.wait(
        List.generate(
          20,
          (i) => JsonFileStore.updateMap(file, (map) {
            map['key_$i'] = i;
          }, restrictPermissions: false),
        ),
      );
      final result = await JsonFileStore.readMap(file);
      expect(result.length, equals(20));
      for (var i = 0; i < 20; i++) {
        expect(result['key_$i'], equals(i));
      }
    } finally {
      await tmpDir.delete(recursive: true);
    }
  });
}
