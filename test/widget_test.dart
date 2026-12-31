import 'package:flutter_test/flutter_test.dart';
import 'package:cloudflare_manager/api_key_gen.dart';
import 'package:cloudflare_manager/main.dart';

void main() {
  test('CloudflareManagerApp can be instantiated', () {
    const app = CloudflareManagerApp();
    expect(app, isA<CloudflareManagerApp>());
  });

  test('generateApiKey produces cm_ prefixed key of expected length', () {
    final key = generateApiKey();
    expect(key.startsWith('cm_'), isTrue);
    expect(key.length, greaterThan(20));
  });
}
