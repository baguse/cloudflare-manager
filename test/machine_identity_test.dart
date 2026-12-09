import 'package:flutter_test/flutter_test.dart';
import 'package:cloudflare_manager/machine_identity.dart';

void main() {
  group('MachineIdentity', () {
    test('builds default identity from OS and hostname', () {
      final id = MachineIdentity.fromParts(
        os: 'linux',
        hostname: 'WorkStation.local',
      );
      expect(id.os, 'linux');
      expect(id.host, 'workstation');
      expect(id.label, 'linux-workstation');
      expect(id.suffix, '@linux-workstation');
      expect(id.displayLabel, 'Linux • workstation');
      expect(id.isCustomAlias, isFalse);
    });

    test('uses custom alias when provided without duplicating OS prefix', () {
      final id = MachineIdentity.fromParts(
        os: 'macos',
        hostname: 'MacBook-Pro.local',
        customAlias: 'macos-work-mbp',
      );
      expect(id.os, 'macos');
      expect(id.host, 'work-mbp');
      expect(id.suffix, '@macos-work-mbp');
      expect(id.displayLabel, 'macOS • work-mbp');
      expect(id.isCustomAlias, isTrue);
    });

    test('parses OS and host from tunnel name', () {
      final linux = MachineIdentity.parseFromTunnelName('tunnel-api-3000@linux-devbox');
      expect(linux, isNotNull);
      expect(linux!.os, 'linux');
      expect(linux.host, 'devbox');
      expect(linux.displayLabel, 'Linux • devbox');

      final mac = MachineIdentity.parseFromTunnelName('tunnel-root-8080@macos-mbp');
      expect(mac, isNotNull);
      expect(mac!.os, 'macos');
      expect(mac.host, 'mbp');
      expect(mac.displayLabel, 'macOS • mbp');

      final legacy = MachineIdentity.parseFromTunnelName('tunnel-api-3000');
      expect(legacy, isNull);
    });

    test('applies and replaces machine suffix cleanly', () {
      final id = MachineIdentity.fromParts(os: 'linux', hostname: 'box1');
      expect(
        MachineIdentity.applyMachineSuffix('tunnel-api-3000', id),
        'tunnel-api-3000@linux-box1',
      );
      expect(
        MachineIdentity.applyMachineSuffix('tunnel-api-3000@macos-old', id),
        'tunnel-api-3000@linux-box1',
      );
    });

    test('matchesParsed compares OS and host', () {
      final id = MachineIdentity.fromParts(os: 'linux', hostname: 'box1');
      expect(id.matchesParsed(MachineIdentity.parseFromTunnelName('t@linux-box1')), isTrue);
      expect(id.matchesParsed(MachineIdentity.parseFromTunnelName('t@linux-box2')), isFalse);
      expect(id.matchesParsed(MachineIdentity.parseFromTunnelName('t@macos-box1')), isFalse);
    });
  });
}
