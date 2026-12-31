import 'package:flutter_test/flutter_test.dart';
import 'package:cloudflare_manager/auto_backup.dart';

void main() {
  group('AutoBackup crypto', () {
    test('encryptData and decryptData roundtrip succeeds', () {
      const secret = '{"cf_api_token":"test-token-123"}';
      const password = 'strong-passphrase-!@#';

      final encrypted = encryptData(secret, password);
      expect(encrypted.startsWith(encMagic), isTrue);
      expect(encrypted, isNot(contains('test-token-123')));

      final decrypted = decryptData(encrypted, password);
      expect(decrypted, equals(secret));
    });

    test('decryptData returns null on wrong password', () {
      final encrypted = encryptData('sensitive', 'correct-password');
      expect(decryptData(encrypted, 'wrong-password'), isNull);
    });

    test('decryptData returns null on tampered ciphertext', () {
      final encrypted = encryptData('sensitive', 'correct-password');
      final tampered = encrypted.substring(0, encrypted.length - 4) + 'AAAA';
      expect(decryptData(tampered, 'correct-password'), isNull);
    });
  });
}
