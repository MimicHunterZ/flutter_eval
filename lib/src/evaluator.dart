import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:vm_service/vm_service.dart';

import 'bootstrap.dart';
import 'discovery.dart';
import 'errors.dart';
import 'models.dart';
import 'snippet.dart';

/// Function that establishes a [VmService] connection to [wsUri].
typedef VmServiceConnector =
    Future<VmService> Function(String wsUri, {Duration timeout});

final class _VmSession {
  _VmSession({required this.wsUri, required this.service});

  final String wsUri;
  final VmService service;
  final Set<String> registeredServices = <String>{};
  final Map<String, String> stateRefByIsolate = <String, String>{};
  StreamSubscription<Event>? _serviceSub;
  bool closed = false;

  bool get hasCompileExpression =>
      registeredServices.contains('compileExpression');

  Future<void> initServiceStream() async {
    _serviceSub = service.onServiceEvent.listen((event) {
      final name = event.service;
      if (name == null || name.isEmpty) return;
      if (event.kind == EventKind.kServiceRegistered) {
        registeredServices.add(name);
      } else if (event.kind == EventKind.kServiceUnregistered) {
        registeredServices.remove(name);
      }
    });
    try {
      await service.streamListen(EventStreams.kService);
    } on RPCError catch (err) {
      // 103 = stream already subscribed.
      if (err.code != 103) rethrow;
    }
    // Give DDS/VM Service a microtask turn to replay ServiceRegistered events.
    await Future<void>.delayed(Duration.zero);
  }

  Future<void> dispose() async {
    if (closed) return;
    closed = true;
    await _serviceSub?.cancel();
    try {
      await service.dispose();
    } catch (_) {
      // Ignore disconnect errors during cleanup.
    }
  }
}

final class _ResolvedTargetBindings {
  const _ResolvedTargetBindings({
    required this.scope,
    required this.nullBindings,
    this.defaultLibraryUri,
  });

  final Map<String, String> scope;
  final List<String> nullBindings;
  final String? defaultLibraryUri;
}

/// Evaluates Dart expressions/statements against a live Dart/Flutter VM Service
/// without requiring any SDK embedded in the target application.
final class FlutterEvaluator {
  FlutterEvaluator({
    AppDiscovery? discovery,
    VmServiceConnector? connector,
    this.keepConnections = false,
  }) : _discovery = discovery ?? AppDiscovery(),
       _connector = connector ?? connectVmService;

  final AppDiscovery _discovery;
  final VmServiceConnector _connector;

  /// When `true` (e.g. inside a long-lived MCP server), VM Service connections
  /// and in-isolate state refs are reused across evaluations.
  final bool keepConnections;

  final Map<String, _VmSession> _sessions = <String, _VmSession>{};
  final Random _random = Random.secure();

  /// Lists all discovered Flutter/Dart apps via DTD.
  Future<List<DiscoveredApp>> listApps() => _discovery.listApps();

  /// Executes [request] against the resolved Flutter/Dart app.
  Future<EvalResponse> eval(EvalRequest request) async {
    if (request.timeout <= Duration.zero) {
      throw const EvalException(
        EvalErrorCode.invalidArgs,
        'Timeout must be positive',
      );
    }

    final parsedSnippet = parseDartSnippet(request.code);
    final target = EvalTarget.parse(request.target);
    final wsUri = await _discovery.resolveAppUri(request.appUri);

    final deadline = DateTime.now().add(request.timeout);
    final session = await _acquireSession(wsUri, _remaining(deadline));
    final service = session.service;

    String? isolateId;
    String? pinId;
    var prepared = false;
    var executed = false;

    try {
      final isolate = await _resolveIsolate(
        service,
        request.isolateId,
        _remaining(deadline),
      );
      isolateId = isolate.id!;

      final bridge = await ensureIsolateBridge(
        service,
        isolate,
        cachedStateRefId: session.stateRefByIsolate[isolateId],
      ).timeout(_remaining(deadline));
      session.stateRefByIsolate[isolateId] = bridge.stateRefId;

      final bindings = await _resolveTargetBindings(
        service,
        isolateId,
        bridge,
        target,
        _remaining(deadline),
      );

      final targetLib = _resolveTargetLibrary(
        isolate,
        request.library,
        bindings.defaultLibraryUri,
      );

      pinId = 'pin_${_randomHex(8)}';
      final prepareExpr = formatDartSnippet(
        parsedSnippet,
        nullBindings: bindings.nullBindings,
        pinId: pinId,
      );

      final scope = <String, String>{
        'fePending': bridge.pendingRefId,
        ...bindings.scope,
      };

      final Response prepResp;
      try {
        prepResp = await service
            .evaluate(
              isolateId,
              targetLib.id!,
              prepareExpr,
              scope: scope,
              disableBreakpoints: true,
            )
            .timeout(_remaining(deadline));
      } on RPCError catch (err) {
        _throwMappedRpcError(
          err,
          stage: _EvalStage.prepare,
          hasCompileExpression: session.hasCompileExpression,
        );
      }
      _checkPrepareResponse(prepResp);
      prepared = true;

      final runRemaining = _remaining(deadline);
      final Response runResp;
      try {
        runResp = await service
            .callServiceExtension(
              bridgeExtensionName,
              isolateId: isolateId,
              args: {
                'op': 'run',
                'pinId': pinId,
                'timeoutMs': '${runRemaining.inMilliseconds}',
              },
            )
            .timeout(runRemaining + const Duration(seconds: 2));
        executed = true;
      } on RPCError catch (err) {
        executed = err.code == -32000;
        _throwMappedRpcError(
          err,
          stage: _EvalStage.run,
          hasCompileExpression: session.hasCompileExpression,
        );
      } on TimeoutException {
        throw const EvalException(
          EvalErrorCode.timeout,
          'Evaluation deadline exceeded',
          execution: EvalExecutionState.unknown,
        );
      }

      final payload = runResp.json;
      if (payload == null) {
        throw const EvalException(
          EvalErrorCode.internal,
          'Empty response from flutter_eval bridge extension',
          execution: EvalExecutionState.unknown,
        );
      }
      final rawHandles = payload['handles'];
      final handles = rawHandles is List
          ? rawHandles.whereType<String>().toList()
          : const <String>[];

      return EvalResponse(
        appUri: wsUri,
        isolateId: isolateId,
        libraryUri: targetLib.uri ?? targetLib.id!,
        target: request.target,
        value: payload['value'],
        handles: handles,
      );
    } on EvalException {
      rethrow;
    } on TimeoutException {
      throw EvalException(
        EvalErrorCode.timeout,
        'Evaluation deadline exceeded',
        execution: prepared
            ? EvalExecutionState.unknown
            : EvalExecutionState.notStarted,
      );
    } on SentinelException catch (err) {
      throw EvalException(
        EvalErrorCode.disconnected,
        'Target isolate or object expired: ${err.sentinel.valueAsString}',
        execution: prepared
            ? EvalExecutionState.unknown
            : EvalExecutionState.notStarted,
      );
    } on RPCError catch (err) {
      _throwMappedRpcError(
        err,
        stage: prepared ? _EvalStage.run : _EvalStage.prepare,
        hasCompileExpression: session.hasCompileExpression,
      );
    } finally {
      if (prepared && !executed && isolateId != null && pinId != null) {
        try {
          await service
              .callServiceExtension(
                bridgeExtensionName,
                isolateId: isolateId,
                args: {'op': 'release', 'pinId': pinId},
              )
              .timeout(const Duration(seconds: 2));
        } catch (_) {
          // Best-effort cleanup.
        }
      }
      if (!keepConnections) {
        await session.dispose();
      }
    }
  }

  /// Closes any cached VM Service connections.
  Future<void> close() async {
    final active = _sessions.values.toList();
    _sessions.clear();
    await Future.wait(active.map((s) => s.dispose()));
  }

  Future<_VmSession> _acquireSession(String wsUri, Duration timeout) async {
    if (keepConnections) {
      final existing = _sessions[wsUri];
      if (existing != null && !existing.closed) {
        return existing;
      }
    }

    final service = await _connector(wsUri, timeout: timeout);
    final session = _VmSession(wsUri: wsUri, service: service);
    unawaited(
      service.onDone.then((_) {
        session.closed = true;
        if (_sessions[wsUri] == session) {
          _sessions.remove(wsUri);
        }
      }),
    );

    try {
      await session.initServiceStream().timeout(timeout);
    } catch (_) {
      await session.dispose();
      rethrow;
    }

    if (keepConnections) {
      _sessions[wsUri] = session;
    }
    return session;
  }

  Future<Isolate> _resolveIsolate(
    VmService service,
    String? requestedIsolateId,
    Duration timeout,
  ) async {
    final vm = await service.getVM().timeout(timeout);
    final refs = vm.isolates ?? const <IsolateRef>[];
    if (refs.isEmpty) {
      throw const EvalException(
        EvalErrorCode.notFound,
        'No runnable isolates found in target VM',
      );
    }

    if (requestedIsolateId != null && requestedIsolateId.isNotEmpty) {
      final matched = refs.where((r) => r.id == requestedIsolateId).toList();
      if (matched.isEmpty) {
        final available = refs
            .map((r) => '${r.id} (${r.name ?? "unnamed"})')
            .join(', ');
        throw EvalException(
          EvalErrorCode.notFound,
          'Isolate "$requestedIsolateId" not found. Available: $available',
        );
      }
      return service.getIsolate(matched.single.id!).timeout(timeout);
    }

    if (refs.length == 1) {
      return service.getIsolate(refs.single.id!).timeout(timeout);
    }

    // Multiple isolates: inspect and prefer Flutter UI isolates (ones with
    // ext.flutter.* extensions or package:flutter/widgets.dart).
    final loaded = <Isolate>[];
    for (final ref in refs) {
      final id = ref.id;
      if (id == null) continue;
      try {
        loaded.add(await service.getIsolate(id).timeout(timeout));
      } on SentinelException {
        // Isolate exited concurrently.
      }
    }
    if (loaded.isEmpty) {
      throw const EvalException(
        EvalErrorCode.notFound,
        'No active isolates available in target VM',
      );
    }
    if (loaded.length == 1) return loaded.single;

    final flutterIsolates = loaded.where(_isFlutterUiIsolate).toList();
    if (flutterIsolates.length == 1) return flutterIsolates.single;

    final candidates = flutterIsolates.isNotEmpty ? flutterIsolates : loaded;
    final list = candidates
        .map((i) => '  - ${i.id} (${i.name ?? "unnamed"})')
        .join('\n');
    throw EvalException(
      EvalErrorCode.ambiguous,
      'Multiple candidate isolates found. Specify isolateId / --isolate:\n$list',
      details: {
        'isolates': candidates
            .map((i) => {'id': i.id, 'name': i.name})
            .toList(),
      },
    );
  }

  static bool _isFlutterUiIsolate(Isolate isolate) {
    final exts = isolate.extensionRPCs ?? const <String>[];
    if (exts.any((e) => e.startsWith('ext.flutter.'))) return true;
    final libs = isolate.libraries ?? const <LibraryRef>[];
    return libs.any((l) => l.uri == 'package:flutter/widgets.dart');
  }

  Future<_ResolvedTargetBindings> _resolveTargetBindings(
    VmService service,
    String isolateId,
    IsolateBridge bridge,
    EvalTarget target,
    Duration timeout,
  ) async {
    switch (target) {
      case EvalUnboundTarget():
        return const _ResolvedTargetBindings(scope: {}, nullBindings: []);

      case EvalObjectTarget(:final handle):
        final coreLibId = bridge.coreLibId;
        if (coreLibId == null) {
          throw const EvalException(
            EvalErrorCode.internal,
            'dart:core library not found in target isolate',
          );
        }
        final resp = await service
            .evaluate(
              isolateId,
              coreLibId,
              'feObjects[${jsonEncode(handle)}]?.target',
              scope: {'feObjects': bridge.objectsRefId},
              disableBreakpoints: true,
            )
            .timeout(timeout);
        if (resp is! InstanceRef ||
            resp.id == null ||
            resp.kind == InstanceKind.kNull) {
          throw EvalException(
            EvalErrorCode.staleRef,
            'Object handle "$handle" was garbage-collected or does not exist '
            'in this session',
          );
        }
        final defaultLib = await _declaringLibraryUri(
          service,
          isolateId,
          resp,
          timeout,
        );
        return _ResolvedTargetBindings(
          scope: {'self': resp.id!},
          nullBindings: const [],
          defaultLibraryUri: defaultLib,
        );

      case EvalInspectorTarget(:final inspectorId):
        final inspectorLibId = bridge.widgetInspectorLibId;
        if (inspectorLibId == null) {
          throw EvalException(
            EvalErrorCode.unsupported,
            'Target "$inspectorId" requires Flutter WidgetInspectorService, '
            'which is not loaded in this isolate',
          );
        }
        final lookupExpr =
            '(() { '
            'Object? raw; '
            'try { '
            'raw = WidgetInspectorService.instance.toObject(${jsonEncode(inspectorId)}); '
            '} catch (_) { '
            "return <String, Object?>{'error': 'STALE_REF'}; "
            '} '
            'final obj = raw is DiagnosticsNode ? raw.value : raw; '
            "if (obj == null) return <String, Object?>{'error': 'STALE_REF'}; "
            'if (obj is Element) { '
            "if (!obj.mounted) return <String, Object?>{'error': 'NOT_MOUNTED'}; "
            "return <String, Object?>{'kind': 'element', 'self': obj, "
            "'state': obj is StatefulElement ? obj.state : null, "
            "'widget': obj.widget, 'renderObject': obj.findRenderObject()}; "
            '} '
            "return <String, Object?>{'kind': 'object', 'self': obj}; "
            '})()';
        final mapResp = await service
            .evaluate(
              isolateId,
              inspectorLibId,
              lookupExpr,
              disableBreakpoints: true,
            )
            .timeout(timeout);
        if (mapResp is! InstanceRef || mapResp.id == null) {
          throw EvalException(
            EvalErrorCode.internal,
            'Failed to resolve WidgetInspector target "$inspectorId"',
          );
        }
        final mapObj = await service
            .getObject(isolateId, mapResp.id!)
            .timeout(timeout);
        if (mapObj is! Instance) {
          throw EvalException(
            EvalErrorCode.internal,
            'Unexpected inspector resolution payload for "$inspectorId"',
          );
        }

        final fields = <String, InstanceRef>{};
        for (final assoc in mapObj.associations ?? const <MapAssociation>[]) {
          final key = assoc.key;
          final val = assoc.value;
          if (key is InstanceRef &&
              key.valueAsString != null &&
              val is InstanceRef) {
            fields[key.valueAsString!] = val;
          }
        }

        final errorCode = fields['error']?.valueAsString;
        if (errorCode == 'STALE_REF') {
          throw EvalException(
            EvalErrorCode.staleRef,
            'WidgetInspector target "$inspectorId" was not found or expired',
          );
        }
        if (errorCode == 'NOT_MOUNTED') {
          throw EvalException(
            EvalErrorCode.notMounted,
            'WidgetInspector Element "$inspectorId" is no longer mounted',
          );
        }

        final isElement = fields['kind']?.valueAsString == 'element';
        final scope = <String, String>{};
        final nullBindings = <String>[];
        final bindingNames = isElement
            ? const ['self', 'state', 'widget', 'renderObject']
            : const ['self'];

        for (final name in bindingNames) {
          final ref = fields[name];
          if (ref != null &&
              ref.id != null &&
              ref.kind != InstanceKind.kNull) {
            scope[name] = ref.id!;
          } else if (isElement && name != 'self') {
            nullBindings.add(name);
          } else {
            throw EvalException(
              EvalErrorCode.staleRef,
              'WidgetInspector target "$inspectorId" is missing $name',
            );
          }
        }

        final primary =
            _nonNullRef(fields['state']) ??
            _nonNullRef(fields['widget']) ??
            _nonNullRef(fields['self']);
        final defaultLib = primary != null
            ? await _declaringLibraryUri(service, isolateId, primary, timeout)
            : null;

        return _ResolvedTargetBindings(
          scope: scope,
          nullBindings: nullBindings,
          defaultLibraryUri: defaultLib,
        );
    }
  }

  static InstanceRef? _nonNullRef(InstanceRef? ref) {
    if (ref == null || ref.id == null || ref.kind == InstanceKind.kNull) {
      return null;
    }
    return ref;
  }

  Future<String?> _declaringLibraryUri(
    VmService service,
    String isolateId,
    InstanceRef ref,
    Duration timeout,
  ) async {
    final classId = ref.classRef?.id;
    if (classId == null) return null;
    try {
      final cls = await service.getObject(isolateId, classId).timeout(timeout);
      if (cls is Class) {
        return cls.library?.uri;
      }
    } catch (_) {
      // Fall back to isolate root library if class lookup fails.
    }
    return null;
  }

  LibraryRef _resolveTargetLibrary(
    Isolate isolate,
    String? requestedLibrary,
    String? defaultLibraryUri,
  ) {
    final libs = isolate.libraries ?? const <LibraryRef>[];
    if (requestedLibrary != null && requestedLibrary.isNotEmpty) {
      for (final lib in libs) {
        if (lib.uri == requestedLibrary && lib.id != null) return lib;
      }
      final normalized = requestedLibrary.startsWith('/')
          ? requestedLibrary.substring(1)
          : requestedLibrary;
      final matches = libs.where((lib) {
        final uri = lib.uri;
        return uri != null &&
            lib.id != null &&
            (uri.endsWith('/$normalized') || uri.endsWith(':$normalized'));
      }).toList();

      if (matches.isEmpty) {
        throw EvalException(
          EvalErrorCode.notFound,
          'Library not found in target isolate: "$requestedLibrary"',
        );
      }
      if (matches.length > 1) {
        final uris = matches.map((m) => m.uri).join(', ');
        throw EvalException(
          EvalErrorCode.ambiguous,
          'Multiple libraries match "$requestedLibrary": $uris',
          details: {'libraries': matches.map((m) => m.uri).toList()},
        );
      }
      return matches.single;
    }

    if (defaultLibraryUri != null) {
      for (final lib in libs) {
        if (lib.uri == defaultLibraryUri && lib.id != null) return lib;
      }
    }

    final rootLib = isolate.rootLib;
    if (rootLib == null || rootLib.id == null) {
      throw const EvalException(
        EvalErrorCode.internal,
        'Target isolate has no root library',
      );
    }
    return rootLib;
  }

  void _checkPrepareResponse(Response resp) {
    if (resp is ErrorRef) {
      final isCompile = resp.kind == ErrorKind.kLanguageError;
      throw EvalException(
        isCompile ? EvalErrorCode.compileError : EvalErrorCode.internal,
        resp.message ?? 'Dart expression preparation failed',
        execution: EvalExecutionState.notStarted,
      );
    }
    if (resp is! InstanceRef ||
        resp.kind != InstanceKind.kBool ||
        resp.valueAsString != 'true') {
      throw EvalException(
        EvalErrorCode.internal,
        'Unexpected preparation result: ${resp.type}',
        execution: EvalExecutionState.notStarted,
      );
    }
  }

  Never _throwMappedRpcError(
    RPCError err, {
    required _EvalStage stage,
    required bool hasCompileExpression,
  }) {
    final details = err.data is Map ? (err.data as Map)['details'] : null;
    final detailsText = details is String ? details : null;

    if (stage == _EvalStage.run && err.code == -32000 && detailsText != null) {
      try {
        final decoded = jsonDecode(detailsText);
        if (decoded is Map<String, Object?>) {
          final code = EvalErrorCode.fromWire(decoded['code'] as String?);
          final message = decoded['message'] as String?;
          if (code != null && message != null) {
            final execution = switch (code) {
              EvalErrorCode.evalFailed => EvalExecutionState.failed,
              EvalErrorCode.staleRef ||
              EvalErrorCode.invalidArgs => EvalExecutionState.notStarted,
              _ => EvalExecutionState.unknown,
            };
            throw EvalException(code, message, execution: execution);
          }
        }
      } on FormatException {
        // Fall through to generic mapping.
      }
    }

    if (stage == _EvalStage.prepare) {
      final msg = detailsText ?? err.message;
      final missingCompiler =
          !hasCompileExpression &&
          (err.code == -32601 ||
              msg.toLowerCase().contains('expression compiler') ||
              msg.toLowerCase().contains('compileexpression'));
      if (missingCompiler) {
        throw const EvalException(
          EvalErrorCode.unsupported,
          'No external expression compiler (`compileExpression`) is registered '
          'on this VM Service. Launch the app via `flutter run`, `flutter '
          'attach`, or an IDE debug session.',
          execution: EvalExecutionState.notStarted,
        );
      }
      if (err.code == 113) {
        throw EvalException(
          EvalErrorCode.compileError,
          msg,
          execution: EvalExecutionState.notStarted,
        );
      }
    }

    if (err.code == -32601) {
      throw EvalException(
        EvalErrorCode.unsupported,
        err.message,
        execution: EvalExecutionState.notStarted,
      );
    }

    throw EvalException(
      err.code == 112 ? EvalErrorCode.disconnected : EvalErrorCode.internal,
      detailsText ?? err.message,
      execution: stage == _EvalStage.prepare
          ? EvalExecutionState.notStarted
          : EvalExecutionState.unknown,
    );
  }

  Duration _remaining(DateTime deadline) {
    final diff = deadline.difference(DateTime.now());
    if (diff <= Duration.zero) {
      throw const EvalException(
        EvalErrorCode.timeout,
        'Evaluation deadline exceeded',
      );
    }
    return diff;
  }

  String _randomHex(int byteLength) {
    final sb = StringBuffer();
    for (var i = 0; i < byteLength; i++) {
      sb.write(_random.nextInt(256).toRadixString(16).padLeft(2, '0'));
    }
    return sb.toString();
  }
}

enum _EvalStage { prepare, run }
