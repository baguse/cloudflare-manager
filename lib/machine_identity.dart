import 'dart:io';
import 'app_storage.dart';

class ParsedMachine {
  final String os;
  final String? host;
  final String rawTag;

  const ParsedMachine({
    required this.os,
    this.host,
    required this.rawTag,
  });

  String get displayOs {
    switch (os.toLowerCase()) {
      case 'macos':
        return 'macOS';
      case 'linux':
        return 'Linux';
      case 'windows':
        return 'Windows';
      default:
        return os;
    }
  }

  String get displayLabel => host != null && host!.isNotEmpty ? '$displayOs • $host' : displayOs;
}

class MachineIdentity {
  static const String machineAliasKey = 'cf_machine_alias';

  static String? _cachedAlias;

  final String os;
  final String host;
  final bool isCustomAlias;

  const MachineIdentity({
    required this.os,
    required this.host,
    this.isCustomAlias = false,
  });

  String get label => host.isNotEmpty ? '$os-$host' : os;
  String get suffix => '@$label';

  String get displayOs {
    switch (os.toLowerCase()) {
      case 'macos':
        return 'macOS';
      case 'linux':
        return 'Linux';
      case 'windows':
        return 'Windows';
      default:
        return os;
    }
  }

  String get displayLabel => host.isNotEmpty ? '$displayOs • $host' : displayOs;

  static String sanitizeSegment(String input, {int maxLength = 20}) {
    var cleaned = input.toLowerCase().trim();
    // Strip common local domain suffixes like .local or .lan
    cleaned = cleaned.replaceAll(RegExp(r'\.(local|lan|home|internal)$'), '');
    cleaned = cleaned.replaceAll(RegExp(r'[^a-z0-9-]+'), '-');
    cleaned = cleaned.replaceAll(RegExp(r'-{2,}'), '-');
    cleaned = cleaned.replaceAll(RegExp(r'^-+|-+$'), '');
    if (cleaned.length > maxLength) {
      cleaned = cleaned.substring(0, maxLength).replaceAll(RegExp(r'-+$'), '');
    }
    return cleaned;
  }

  factory MachineIdentity.fromParts({
    required String os,
    required String hostname,
    String? customAlias,
  }) {
    final normOs = os.toLowerCase().trim();
    final trimmedAlias = customAlias?.trim() ?? '';
    if (trimmedAlias.isNotEmpty) {
      var sanitizedAlias = sanitizeSegment(trimmedAlias);
      if (sanitizedAlias.startsWith('$normOs-')) {
        sanitizedAlias = sanitizedAlias.substring(normOs.length + 1);
      }
      if (sanitizedAlias.isNotEmpty) {
        return MachineIdentity(os: normOs, host: sanitizedAlias, isCustomAlias: true);
      }
    }
    final sanitizedHost = sanitizeSegment(hostname);
    return MachineIdentity(os: normOs, host: sanitizedHost, isCustomAlias: false);
  }

  static MachineIdentity get current => MachineIdentity.fromParts(
        os: Platform.operatingSystem,
        hostname: Platform.localHostname,
        customAlias: _cachedAlias,
      );

  static Future<MachineIdentity> loadCurrent() async {
    try {
      _cachedAlias = await AppStorage.instance.read(key: machineAliasKey);
    } catch (_) {}
    return current;
  }

  static Future<void> saveCustomAlias(String? alias) async {
    final trimmed = alias?.trim() ?? '';
    _cachedAlias = trimmed.isEmpty ? null : trimmed;
    if (trimmed.isEmpty) {
      await AppStorage.instance.delete(key: machineAliasKey);
    } else {
      await AppStorage.instance.write(key: machineAliasKey, value: trimmed);
    }
  }

  static void setCachedAliasForTest(String? alias) {
    _cachedAlias = alias;
  }

  static final RegExp _suffixPattern = RegExp(
    r'@(linux|macos|windows)(?:-([a-z0-9-]+))?$',
    caseSensitive: false,
  );

  static ParsedMachine? parseFromTunnelName(String name) {
    final match = _suffixPattern.firstMatch(name.trim());
    if (match == null) return null;
    final os = match.group(1)!.toLowerCase();
    final host = match.group(2)?.toLowerCase();
    final rawTag = host != null && host.isNotEmpty ? '$os-$host' : os;
    return ParsedMachine(os: os, host: host, rawTag: rawTag);
  }

  static String stripMachineSuffix(String name) {
    return name.trim().replaceFirst(_suffixPattern, '');
  }

  static String applyMachineSuffix(String name, MachineIdentity identity) {
    final base = stripMachineSuffix(name);
    final suffix = identity.suffix;
    const maxLen = 63;
    if (base.length + suffix.length <= maxLen) {
      return '$base$suffix';
    }
    final allowedBase = (maxLen - suffix.length).clamp(1, base.length);
    return '${base.substring(0, allowedBase)}$suffix';
  }

  bool matchesParsed(ParsedMachine? parsed) {
    if (parsed == null) return false;
    if (parsed.os != os) return false;
    if (parsed.host == null || parsed.host!.isEmpty) return true;
    return parsed.host == host;
  }
}
