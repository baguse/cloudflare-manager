/// Shared helpers for service protocol inference and tunnel URL formatting.
String inferProtocol({String? protocol, String? service, int? port}) {
  if (protocol != null && protocol.trim().isNotEmpty) {
    return protocol.toLowerCase().trim().replaceAll('://', '');
  }
  if (service != null && service.contains('://')) {
    return service.substring(0, service.indexOf('://')).toLowerCase();
  }
  final p = port ?? extractPortFromService(service) ?? 0;
  if (p == 22 || p == 2222) return 'ssh';
  if (p == 443 || p == 8443) return 'https';
  if (p == 3389) return 'rdp';
  return 'http';
}

int? extractPortFromService(String? service) {
  if (service == null || !service.contains('://')) return null;
  final parsed = Uri.tryParse(service);
  if (parsed != null && parsed.hasPort) return parsed.port;
  return null;
}

String formatTunnelUrl(String hostname, {String? protocol, String? service, int? port}) {
  if (hostname.isEmpty) return '';
  final proto = inferProtocol(protocol: protocol, service: service, port: port);
  if (proto == 'ssh') return 'ssh://$hostname';
  if (proto == 'rdp') return 'rdp://$hostname';
  if (proto == 'tcp') return 'tcp://$hostname';
  return 'https://$hostname';
}
