import 'package:flutter_test/flutter_test.dart';
import 'package:cloudflare_manager/protocol_utils.dart';

void main() {
  group('protocol_utils', () {
    test('inferProtocol prioritizes explicit protocol, then service scheme, then port', () {
      expect(inferProtocol(protocol: 'SSH://'), 'ssh');
      expect(inferProtocol(service: 'rdp://localhost:3389'), 'rdp');
      expect(inferProtocol(port: 22), 'ssh');
      expect(inferProtocol(port: 2222), 'ssh');
      expect(inferProtocol(port: 443), 'https');
      expect(inferProtocol(port: 8443), 'https');
      expect(inferProtocol(port: 3389), 'rdp');
      expect(inferProtocol(port: 8080), 'http');
    });

    test('extractPortFromService ignores non-URL services like http_status:404', () {
      expect(extractPortFromService('http_status:404'), isNull);
      expect(extractPortFromService('ssh://localhost:22'), 22);
      expect(extractPortFromService('http://localhost:9845'), 9845);
    });

    test('formatTunnelUrl formats protocol-appropriate URLs', () {
      expect(formatTunnelUrl('ssh.example.com', protocol: 'ssh'), 'ssh://ssh.example.com');
      expect(formatTunnelUrl('app.example.com', protocol: 'http'), 'https://app.example.com');
      expect(formatTunnelUrl('rdp.example.com', service: 'rdp://localhost:3389'), 'rdp://rdp.example.com');
    });
  });
}
