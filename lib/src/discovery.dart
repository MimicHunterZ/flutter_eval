import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:dtd/dtd.dart';
import 'package:vm_service/vm_service.dart';

import 'errors.dart';
import 'models.dart';

/// Normalizes an HTTP or WebSocket Dart VM Service URI into a `ws://` / `wss://`
/// endpoint ending in `/ws`.
String normalizeVmServiceWsUri(String rawUri) {
  final trimmed = rawUri.trim();
  final parsed = Uri.tryParse(trimmed);
  if (parsed == null || !parsed.hasScheme || parsed.host.isEmpty) {
    throw EvalException(
      EvalErrorCode.invalidArgs,
      'Invalid VM Service URI: "$rawUri"',
    );
  }

  final String scheme;
  switch (parsed.scheme) {
    case 'http':
      scheme = 'ws';
    case 'https':
      scheme = 'wss';
    case 'ws':
    case 'wss':
      scheme = parsed.scheme;
    default:
      throw EvalException(
        EvalErrorCode.invalidArgs,
        'Unsupported VM Service URI scheme "${parsed.scheme}" in "$rawUri"',
      );
  }

  var path = parsed.path;
  if (!path.endsWith('/ws')) {
    path = path.endsWith('/') ? '${path}ws' : '$path/ws';
  }

  return parsed.replace(scheme: scheme, path: path).toString();
}

/// Resolves an HTTP redirect `Location` header relative to [baseWsUri] and
/// converts it to a normalized WebSocket URI.
String? resolveRedirectWsUri(String location, Uri baseWsUri) {
  final httpBase = baseWsUri.replace(
    scheme: baseWsUri.scheme == 'wss' ? 'https' : 'http',
  );
  final resolved = httpBase.resolve(location);
  if (!resolved.hasScheme || resolved.host.isEmpty) return null;
  if (resolved.scheme != 'http' &&
      resolved.scheme != 'https' &&
      resolved.scheme != 'ws' &&
      resolved.scheme != 'wss') {
    return null;
  }
  return normalizeVmServiceWsUri(resolved.toString());
}

/// Connects to a Dart VM Service WebSocket using a standard RFC 6455 Upgrade
/// handshake while safely following HTTP 3xx redirects (e.g. DDS takeover).
///
/// Using an explicit Upgrade request avoids sending a plain HTTP GET to `/ws`,
/// which crashes raw Dart `vm-service` isolates.
Future<VmService> connectVmService(
  String rawUri, {
  Duration timeout = const Duration(seconds: 5),
}) async {
  var currentWsUri = normalizeVmServiceWsUri(rawUri);
  final rng = Random.secure();
  final client = HttpClient()..connectionTimeout = timeout;

  try {
    for (var hop = 0; hop < 4; hop++) {
      final wsUri = Uri.parse(currentWsUri);
      final httpUri = wsUri.replace(
        scheme: wsUri.scheme == 'wss' ? 'https' : 'http',
      );
      final keyBytes = List<int>.generate(16, (_) => rng.nextInt(256));
      final wsKey = base64.encode(keyBytes);

      final request = await client.getUrl(httpUri).timeout(timeout);
      request.followRedirects = false;
      request.headers
        ..set(HttpHeaders.connectionHeader, 'Upgrade')
        ..set(HttpHeaders.upgradeHeader, 'websocket')
        ..set('Sec-WebSocket-Version', '13')
        ..set('Sec-WebSocket-Key', wsKey);

      final response = await request.close().timeout(timeout);
      final status = response.statusCode;

      if (status == HttpStatus.switchingProtocols) {
        final socket = await response.detachSocket();
        final ws = WebSocket.fromUpgradedSocket(socket, serverSide: false)
          ..pingInterval = const Duration(seconds: 15);
        client.close(force: false);
        return _vmServiceFromWebSocket(ws, currentWsUri);
      }

      final location = response.headers.value(HttpHeaders.locationHeader);
      await response.drain<void>();

      if (location != null &&
          (status == HttpStatus.movedPermanently ||
              status == HttpStatus.found ||
              status == HttpStatus.seeOther ||
              status == HttpStatus.temporaryRedirect ||
              status == HttpStatus.permanentRedirect)) {
        final next = resolveRedirectWsUri(location, wsUri);
        if (next != null) {
          currentWsUri = next;
          continue;
        }
      }

      throw EvalException(
        EvalErrorCode.disconnected,
        'Failed to upgrade Dart VM Service connection at $currentWsUri '
        '(HTTP $status)',
      );
    }

    throw EvalException(
      EvalErrorCode.disconnected,
      'Too many redirects connecting to Dart VM Service at $rawUri',
    );
  } on EvalException {
    client.close(force: true);
    rethrow;
  } on TimeoutException {
    client.close(force: true);
    throw EvalException(
      EvalErrorCode.timeout,
      'Timed out connecting to Dart VM Service at $currentWsUri',
    );
  } catch (error) {
    client.close(force: true);
    throw EvalException(
      EvalErrorCode.disconnected,
      'Failed to connect to Dart VM Service at $currentWsUri: $error',
    );
  }
}

VmService _vmServiceFromWebSocket(WebSocket socket, String wsUri) {
  final controller = StreamController<dynamic>();
  final done = Completer<void>();

  socket.listen(
    controller.add,
    onError: controller.addError,
    onDone: () {
      if (!done.isCompleted) done.complete();
      controller.close();
    },
  );

  return VmService(
    controller.stream,
    socket.add,
    disposeHandler: () => socket.close(),
    streamClosed: done.future,
    wsUri: wsUri,
  );
}

/// Parses JSON output from `dart tooling-daemon --list --machine`.
List<DtdInstance> parseDtdListJson(String output) {
  final trimmed = output.trim();
  if (trimmed.isEmpty) return const [];
  final Object? decoded;
  try {
    decoded = jsonDecode(trimmed);
  } on FormatException catch (error) {
    throw EvalException(
      EvalErrorCode.internal,
      'Failed to parse `dart tooling-daemon --list --machine` output: '
      '${error.message}',
    );
  }
  if (decoded is! List) return const [];

  final instances = <DtdInstance>[];
  for (final item in decoded) {
    if (item is! Map<Object?, Object?>) continue;
    final wsUri = item['wsUri'];
    if (wsUri is! String || wsUri.isEmpty) continue;
    instances.add(
      DtdInstance(
        wsUri: wsUri,
        workspaceRoot: item['workspaceRoot'] as String?,
        pid: item['pid'] is int ? item['pid'] as int : null,
        dartVersion: item['dartVersion'] as String?,
      ),
    );
  }
  return instances;
}

/// Function that executes `dart tooling-daemon --list --machine`.
typedef DtdListRunner = Future<String> Function();

/// Function that fetches registered VM Services from a DTD endpoint.
typedef DtdVmServicesFetcher =
    Future<List<VmServiceInfo>> Function(Uri dtdUri, Duration timeout);

/// Discovers running Flutter/Dart debug apps via local DTD instances.
final class AppDiscovery {
  AppDiscovery({
    DtdListRunner? listDtdJson,
    DtdVmServicesFetcher? fetchVmServices,
    String? dartExecutable,
  }) : _listDtdJson = listDtdJson ?? (() => _runDtdList(dartExecutable)),
       _fetchVmServices = fetchVmServices ?? _defaultFetchVmServices;

  final DtdListRunner _listDtdJson;
  final DtdVmServicesFetcher _fetchVmServices;

  /// Lists all active DTD instances on this machine.
  Future<List<DtdInstance>> listDtdInstances() async {
    final output = await _listDtdJson();
    return parseDtdListJson(output);
  }

  /// Discovers all connected Flutter/Dart apps registered across local DTDs.
  Future<List<DiscoveredApp>> listApps({
    Duration dtdTimeout = const Duration(seconds: 3),
  }) async {
    final dtds = await listDtdInstances();
    if (dtds.isEmpty) return const [];

    final seen = <String>{};
    final apps = <DiscoveredApp>[];

    await Future.wait(
      dtds.map((dtd) async {
        final uri = Uri.tryParse(dtd.wsUri);
        if (uri == null) return;
        try {
          final infos = await _fetchVmServices(uri, dtdTimeout);
          for (final info in infos) {
            final app = DiscoveredApp(
              vmServiceUri: info.uri,
              exposedUri: info.exposedUri,
              name: info.name,
              dtdUri: dtd.wsUri,
              workspaceRoot: dtd.workspaceRoot,
            );
            final key = _safeNormalizedKey(app.connectUri);
            if (seen.add(key)) {
              apps.add(app);
            }
          }
        } catch (_) {
          // Ignore stale or unreachable DTD instances; continue scanning others.
        }
      }),
    );

    return apps;
  }

  /// Resolves a target VM Service WebSocket URI from an explicit [appUri] or
  /// via automatic DTD discovery when [appUri] is omitted.
  Future<String> resolveAppUri(String? appUri) async {
    if (appUri != null && appUri.trim().isNotEmpty) {
      return normalizeVmServiceWsUri(appUri);
    }

    final apps = await listApps();
    if (apps.isEmpty) {
      throw const EvalException(
        EvalErrorCode.notFound,
        'No running Flutter/Dart debug apps found via DTD. '
        'Start your app with `flutter run`, `flutter attach`, or an IDE debug '
        'session, or pass an explicit appUri / --uri.',
      );
    }
    if (apps.length > 1) {
      final summary = apps
          .map((a) {
            final label = a.name != null ? '${a.name} (${a.connectUri})' : a.connectUri;
            return '  - $label';
          })
          .join('\n');
      throw EvalException(
        EvalErrorCode.ambiguous,
        'Multiple running Flutter/Dart apps found. Specify appUri / --uri '
        'from:\n$summary',
        details: {'apps': apps.map((a) => a.toJson()).toList()},
      );
    }

    return normalizeVmServiceWsUri(apps.single.connectUri);
  }

  static String _safeNormalizedKey(String rawUri) {
    try {
      return normalizeVmServiceWsUri(rawUri);
    } on EvalException {
      return rawUri;
    }
  }

  static Future<String> _runDtdList(String? dartExecutable) async {
    final exe = dartExecutable ?? _resolveDartExecutable();
    final ProcessResult result;
    try {
      result = await Process.run(
        exe,
        const ['tooling-daemon', '--list', '--machine'],
      ).timeout(const Duration(seconds: 5));
    } on TimeoutException {
      throw const EvalException(
        EvalErrorCode.timeout,
        'Timed out running `dart tooling-daemon --list --machine`',
      );
    } catch (error) {
      throw EvalException(
        EvalErrorCode.internal,
        'Failed to run `$exe tooling-daemon --list --machine`: $error',
      );
    }

    if (result.exitCode != 0) {
      final stderrText = (result.stderr as String?)?.trim() ?? '';
      throw EvalException(
        EvalErrorCode.internal,
        '`dart tooling-daemon --list --machine` failed '
        '(exit ${result.exitCode}): $stderrText',
      );
    }
    return result.stdout as String? ?? '';
  }

  static String _resolveDartExecutable() {
    // When running under `dart run`, Platform.resolvedExecutable is `dart`.
    // When compiled via `dart compile exe`, fall back to `dart` in PATH.
    final resolved = Platform.resolvedExecutable;
    final base = resolved.split(Platform.pathSeparator).last.toLowerCase();
    if (base == 'dart' || base == 'dart.exe') return resolved;
    return 'dart';
  }

  static Future<List<VmServiceInfo>> _defaultFetchVmServices(
    Uri dtdUri,
    Duration timeout,
  ) async {
    final dtd = await DartToolingDaemon.connect(dtdUri).timeout(timeout);
    try {
      final response = await dtd.getVmServices().timeout(timeout);
      return response.vmServicesInfos;
    } finally {
      await dtd.close();
    }
  }
}
