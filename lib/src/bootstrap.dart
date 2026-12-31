import 'dart:convert';

import 'package:vm_service/vm_service.dart';

import 'errors.dart';
import 'snippet.dart';

/// Service extension registered on-demand inside the target Dart/Flutter isolate.
const String bridgeExtensionName = 'ext.flutter_eval.bridge';

/// WidgetInspectorService object group used to anchor the bridge state map
/// across separate CLI processes in Flutter apps.
const String bridgeInspectorGroup = 'flutter_eval_bridge_state';

/// Handle to the bootstrapped bridge state inside a target isolate.
final class IsolateBridge {
  const IsolateBridge({
    required this.stateRefId,
    required this.pendingRefId,
    required this.objectsRefId,
    required this.hasFlutterInspector,
    this.widgetInspectorLibId,
    this.coreLibId,
  });

  final String stateRefId;
  final String pendingRefId;
  final String objectsRefId;
  final bool hasFlutterInspector;
  final String? widgetInspectorLibId;
  final String? coreLibId;
}

/// Self-bootstrapping Dart expression executed once in `dart:developer`.
///
/// Expects `scope` bindings:
/// - `feJsonEnc`: `jsonEncode` from `dart:convert`
/// - `feMkCompleter`: `() => Completer<Object?>()` from `dart:async`
/// - `feRng`: `Random.secure()` from `dart:math`
/// - `feToId`: `String? Function(Object)` wrapping `WidgetInspectorService.toId`
///   (or returning `null` in non-Flutter isolates)
const String _bootstrapSource = r'''
(() {
  const maxSafeJsInt = 9007199254740991;
  const minSafeJsInt = -9007199254740991;
  const initialPrune = 64;

  final pending = <String, Future<dynamic> Function()>{};
  final running = <String, Object>{};
  final objects = <String, WeakReference<Object>>{};
  final expando = Expando<String>('flutter_eval_obj');
  var nextPruneAt = initialPrune;

  String randomHex(int byteLength) {
    final sb = StringBuffer();
    for (var i = 0; i < byteLength; i++) {
      sb.write(feRng.nextInt(256).toRadixString(16).padLeft(2, '0'));
    }
    return sb.toString();
  }

  void pruneDead() {
    if (objects.length < nextPruneAt) return;
    objects.removeWhere((_, ref) => ref.target == null);
    nextPruneAt = objects.length * 2 > initialPrune ? objects.length * 2 : initialPrune;
  }

  String? registerObject(Object obj) {
    final WeakReference<Object> weakRef;
    try {
      final existing = expando[obj];
      if (existing != null && identical(objects[existing]?.target, obj)) {
        return existing;
      }
      weakRef = WeakReference<Object>(obj);
    } on ArgumentError {
      return null;
    }
    pruneDead();
    final id = 'obj_${randomHex(16)}';
    expando[obj] = id;
    objects[id] = weakRef;
    return id;
  }

  Map<String, Object?> encodeResult(Object? root) {
    final handles = <String>[];
    final seenHandles = <String>{};
    final ancestors = Set<Object>.identity();

    Object? encodeNode(Object? value) {
      if (value == null || value is bool || value is String) return value;
      if (value is int) {
        if (value > maxSafeJsInt || value < minSafeJsInt) {
          return value.toString();
        }
        return value;
      }
      if (value is double) {
        if (!value.isFinite) return value.toString();
        return value;
      }
      if (value is Iterable<Object?> && ancestors.add(value)) {
        try {
          final out = <Object?>[];
          for (final item in value) {
            out.add(encodeNode(item));
          }
          return out;
        } finally {
          ancestors.remove(value);
        }
      }
      if (value is Map<Object?, Object?> && ancestors.add(value)) {
        try {
          final entries = value.entries.toList(growable: false);
          var asObject = true;
          final seenKeys = <String>{};
          for (final entry in entries) {
            final k = entry.key;
            if (k is! String || !seenKeys.add(k)) {
              asObject = false;
              break;
            }
          }
          if (asObject) {
            final out = <String, Object?>{};
            for (final entry in entries) {
              out[entry.key as String] = encodeNode(entry.value);
            }
            return out;
          }
          final out = <Object?>[];
          for (final entry in entries) {
            out.add(<Object?>[encodeNode(entry.key), encodeNode(entry.value)]);
          }
          return out;
        } finally {
          ancestors.remove(value);
        }
      }

      final handle = registerObject(value);
      final type = value.runtimeType.toString();
      if (handle == null) {
        String desc;
        try {
          desc = value.toString();
        } catch (_) {
          desc = Error.safeToString(value);
        }
        return <String, Object?>{'type': type, 'description': desc};
      }
      if (seenHandles.add(handle)) handles.add(handle);
      return <String, Object?>{'handle': handle, 'type': type};
    }

    final encoded = encodeNode(root);
    return <String, Object?>{'value': encoded, 'handles': handles};
  }

  final state = <String, Object?>{
    'feBridgeMarker': 'flutter_eval_v1',
    'pending': pending,
    'running': running,
    'objects': objects,
    'stateId': null,
  };
  state['stateId'] = feToId(state);

  ServiceExtensionResponse err(String code, String message) {
    return ServiceExtensionResponse.error(
      ServiceExtensionResponse.extensionError,
      feJsonEnc(<String, Object?>{'code': code, 'message': message}),
    );
  }

  registerExtension('ext.flutter_eval.bridge', (method, params) async {
    final op = params['op'] ?? 'run';
    if (op == 'info') {
      return ServiceExtensionResponse.result(
        feJsonEnc(<String, Object?>{'stateId': state['stateId'], 'version': 1}),
      );
    }
    if (op == 'release') {
      final pinId = params['pinId'] ?? '';
      final removedPending = pending.remove(pinId) != null;
      final active = running.remove(pinId);
      if (active != null) {
        final dynamic completer = active;
        if (!(completer.isCompleted as bool)) {
          completer.complete(null);
        }
      }
      return ServiceExtensionResponse.result(
        feJsonEnc(<String, Object?>{'released': removedPending || active != null}),
      );
    }
    if (op != 'run') {
      return err('INVALID_ARGS', 'Unknown bridge op: $op');
    }

    final pinId = params['pinId'] ?? '';
    final timeoutMs = int.tryParse(params['timeoutMs'] ?? '');
    if (pinId.isEmpty || timeoutMs == null || timeoutMs <= 0) {
      return err('INVALID_ARGS', 'Invalid flutter_eval request parameters');
    }
    final fn = pending.remove(pinId);
    if (fn == null) {
      return err('STALE_REF', 'Eval pin expired or already used');
    }

    final dynamic cancelled = feMkCompleter();
    running[pinId] = cancelled as Object;
    final timeout = Duration(milliseconds: timeoutMs);
    final clock = Stopwatch()..start();
    try {
      Future<Object?> invokeFn() async => await fn();
      final resultFuture = invokeFn();
      final expired = Object();
      final value = await Future.any<Object?>(<Future<Object?>>[
        resultFuture,
        cancelled.future as Future<Object?>,
      ]).timeout(timeout, onTimeout: () => expired);

      if (cancelled.isCompleted as bool) {
        return err('DISCONNECTED', 'Evaluation cancelled');
      }
      if (identical(value, expired) || clock.elapsed >= timeout) {
        return err('TIMEOUT', 'Evaluation deadline exceeded');
      }
      return ServiceExtensionResponse.result(feJsonEnc(encodeResult(value)));
    } catch (error) {
      String message;
      try {
        message = error.toString();
      } catch (_) {
        message = Error.safeToString(error);
      }
      return err('EVAL_FAILED', message);
    } finally {
      running.remove(pinId);
    }
  });

  return state;
})()
''';

/// Folded single-line version of [_bootstrapSource] safe for `frontend_server`.
final String _foldedBootstrapExpr = parseDartSnippet(_bootstrapSource).folded;

/// Ensures `ext.flutter_eval.bridge` is installed in [isolate] and returns
/// live [InstanceRef] IDs to its internal maps (`pending`, `objects`).
Future<IsolateBridge> ensureIsolateBridge(
  VmService service,
  Isolate isolate, {
  String? cachedStateRefId,
}) async {
  final isolateId = isolate.id!;
  final libs = isolate.libraries ?? const <LibraryRef>[];

  String? findLib(bool Function(String uri) predicate) {
    for (final lib in libs) {
      final uri = lib.uri;
      if (uri != null && lib.id != null && predicate(uri)) return lib.id;
    }
    return null;
  }

  final coreLibId = findLib((u) => u == 'dart:core');
  final widgetInspectorLibId =
      findLib((u) => u == 'package:flutter/src/widgets/widget_inspector.dart') ??
      findLib((u) => u == 'package:flutter/widgets.dart');
  final hasInspector = widgetInspectorLibId != null;

  // 1. Reuse in-connection cached state map if still alive.
  if (cachedStateRefId != null) {
    try {
      return await _extractBridgeRefs(
        service,
        isolateId,
        cachedStateRefId,
        hasInspector: hasInspector,
        widgetInspectorLibId: widgetInspectorLibId,
        coreLibId: coreLibId,
      );
    } catch (_) {
      // Fall through to extension lookup or bootstrap.
    }
  }

  final extensions = isolate.extensionRPCs ?? const <String>[];
  final alreadyRegistered = extensions.contains(bridgeExtensionName);

  // 2. If another process already registered the extension, recover `state`
  //    via WidgetInspectorService.instance.toObject(stateId) (Flutter) or by
  //    locating the tagged state map captured by the registered extension
  //    handler (non-Flutter Dart isolates).
  if (alreadyRegistered) {
    final infoResp = await service.callServiceExtension(
      bridgeExtensionName,
      isolateId: isolateId,
      args: const {'op': 'info'},
    );
    final stateId = infoResp.json?['stateId'];
    if (stateId is String && stateId.isNotEmpty && widgetInspectorLibId != null) {
      try {
        final stateRef = await _evaluateExpectInstance(
          service,
          isolateId,
          widgetInspectorLibId,
          'WidgetInspectorService.instance.toObject(${jsonEncode(stateId)})',
        );
        if (stateRef.id != null && stateRef.kind != InstanceKind.kNull) {
          return await _extractBridgeRefs(
            service,
            isolateId,
            stateRef.id!,
            hasInspector: true,
            widgetInspectorLibId: widgetInspectorLibId,
            coreLibId: coreLibId,
          );
        }
      } catch (_) {
        // Fall through to closure-based recovery if inspector group was cleared.
      }
    }

    final devLibId = findLib((u) => u == 'dart:developer');
    if (devLibId != null) {
      final recoveredId = await _recoverStateFromExtensionClosure(
        service,
        isolateId,
        devLibId,
      );
      if (recoveredId != null) {
        return _extractBridgeRefs(
          service,
          isolateId,
          recoveredId,
          hasInspector: hasInspector,
          widgetInspectorLibId: widgetInspectorLibId,
          coreLibId: coreLibId,
        );
      }
    }

    throw const EvalException(
      EvalErrorCode.unsupported,
      'flutter_eval bridge is already registered in this isolate by another '
      'connection and its state could not be recovered. Restart the app or '
      'reuse the same MCP server session.',
    );
  }

  // 3. First-time bootstrap inside `dart:developer`.
  final devLibId = findLib((u) => u == 'dart:developer');
  final convertLibId = findLib((u) => u == 'dart:convert');
  final asyncLibId = findLib((u) => u == 'dart:async');
  final mathLibId = findLib((u) => u == 'dart:math');
  if (devLibId == null ||
      convertLibId == null ||
      asyncLibId == null ||
      mathLibId == null) {
    throw const EvalException(
      EvalErrorCode.unsupported,
      'Required Dart core libraries are missing in target isolate',
    );
  }

  final jsonEncRef = await _evaluateExpectInstance(
    service,
    isolateId,
    convertLibId,
    'jsonEncode',
  );
  final mkCompleterRef = await _evaluateExpectInstance(
    service,
    isolateId,
    asyncLibId,
    '() => Completer<Object?>()',
  );
  final rngRef = await _evaluateExpectInstance(
    service,
    isolateId,
    mathLibId,
    'Random.secure()',
  );

  final InstanceRef toIdRef;
  if (widgetInspectorLibId != null) {
    toIdRef = await _evaluateExpectInstance(
      service,
      isolateId,
      widgetInspectorLibId,
      '(Object o) => WidgetInspectorService.instance.toId(o, ${jsonEncode(bridgeInspectorGroup)})',
    );
  } else {
    toIdRef = await _evaluateExpectInstance(
      service,
      isolateId,
      coreLibId ?? devLibId,
      '(Object o) => null',
    );
  }

  final stateRef = await _evaluateExpectInstance(
    service,
    isolateId,
    devLibId,
    _foldedBootstrapExpr,
    scope: {
      'feJsonEnc': jsonEncRef.id!,
      'feMkCompleter': mkCompleterRef.id!,
      'feRng': rngRef.id!,
      'feToId': toIdRef.id!,
    },
  );

  return _extractBridgeRefs(
    service,
    isolateId,
    stateRef.id!,
    hasInspector: hasInspector,
    widgetInspectorLibId: widgetInspectorLibId,
    coreLibId: coreLibId,
  );
}

Future<IsolateBridge> _extractBridgeRefs(
  VmService service,
  String isolateId,
  String stateRefId, {
  required bool hasInspector,
  required String? widgetInspectorLibId,
  required String? coreLibId,
}) async {
  final stateObj = await service.getObject(isolateId, stateRefId);
  if (stateObj is! Instance) {
    throw const EvalException(
      EvalErrorCode.internal,
      'Unexpected bridge state object type in target isolate',
    );
  }

  String? pendingId;
  String? objectsId;
  for (final assoc in stateObj.associations ?? const <MapAssociation>[]) {
    final key = assoc.key;
    final val = assoc.value;
    if (key is InstanceRef && val is InstanceRef && val.id != null) {
      if (key.valueAsString == 'pending') pendingId = val.id;
      if (key.valueAsString == 'objects') objectsId = val.id;
    }
  }
  if (pendingId == null || objectsId == null) {
    throw const EvalException(
      EvalErrorCode.internal,
      'Incomplete flutter_eval bridge state in target isolate',
    );
  }

  return IsolateBridge(
    stateRefId: stateRefId,
    pendingRefId: pendingId,
    objectsRefId: objectsId,
    hasFlutterInspector: hasInspector,
    widgetInspectorLibId: widgetInspectorLibId,
    coreLibId: coreLibId,
  );
}

Future<String?> _recoverStateFromExtensionClosure(
  VmService service,
  String isolateId,
  String devLibId,
) async {
  try {
    final handlerRef = await _evaluateExpectInstance(
      service,
      isolateId,
      devLibId,
      '_lookupExtension(${jsonEncode(bridgeExtensionName)})',
    );
    final queue = <String>[handlerRef.id!];
    final visited = <String>{};

    while (queue.isNotEmpty && visited.length < 32) {
      final id = queue.removeAt(0);
      if (!visited.add(id)) continue;

      final obj = await service.getObject(isolateId, id);
      if (obj is Instance) {
        if (obj.kind == InstanceKind.kMap) {
          for (final assoc in obj.associations ?? const <MapAssociation>[]) {
            final k = assoc.key;
            final v = assoc.value;
            if (k is InstanceRef &&
                k.valueAsString == 'feBridgeMarker' &&
                v is InstanceRef &&
                v.valueAsString == 'flutter_eval_v1') {
              return id;
            }
          }
        } else if (obj.kind == InstanceKind.kClosure) {
          final ctxId = obj.closureContext?.id;
          if (ctxId != null) queue.add(ctxId);
        }
      } else if (obj is Context) {
        final parentId = obj.parent?.id;
        if (parentId != null) queue.add(parentId);
        for (final variable in obj.variables ?? const <ContextElement>[]) {
          final val = variable.value;
          if (val is InstanceRef &&
              val.id != null &&
              (val.kind == InstanceKind.kMap ||
                  val.kind == InstanceKind.kClosure)) {
            queue.add(val.id!);
          }
        }
      }
    }
  } catch (_) {
    // Recovery is best-effort; caller handles null cleanly.
  }
  return null;
}

Future<InstanceRef> _evaluateExpectInstance(
  VmService service,
  String isolateId,
  String targetId,
  String expression, {
  Map<String, String>? scope,
}) async {
  final response = await service.evaluate(
    isolateId,
    targetId,
    expression,
    scope: scope,
    disableBreakpoints: true,
  );
  if (response is InstanceRef && response.id != null) {
    return response;
  }
  if (response is ErrorRef) {
    throw EvalException(
      EvalErrorCode.internal,
      'Bootstrap evaluation failed: ${response.message ?? response.kind}',
    );
  }
  throw EvalException(
    EvalErrorCode.internal,
    'Unexpected bootstrap response: ${response.type}',
  );
}
