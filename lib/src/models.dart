import 'errors.dart';

/// Target of a Dart evaluation request.
sealed class EvalTarget {
  const EvalTarget();

  factory EvalTarget.parse(String? raw) {
    if (raw == null || raw.isEmpty) return const EvalUnboundTarget();
    if (raw.startsWith('obj_') && raw.length > 4) {
      return EvalObjectTarget(raw);
    }
    if (raw.startsWith('inspector-') && raw.length > 'inspector-'.length) {
      return EvalInspectorTarget(raw);
    }
    throw EvalException(
      EvalErrorCode.invalidArgs,
      'Invalid target "$raw". Expected an object handle (obj_...) '
      'or Flutter WidgetInspector ID (inspector-...).',
    );
  }
}

/// Evaluates without a bound target object (defaults to isolate root library or
/// explicit `--library`).
final class EvalUnboundTarget extends EvalTarget {
  const EvalUnboundTarget();
}

/// Evaluates against a previously returned session object handle (`obj_…`).
final class EvalObjectTarget extends EvalTarget {
  const EvalObjectTarget(this.handle);

  final String handle;
}

/// Evaluates against a Flutter `WidgetInspectorService` object/value ID
/// (e.g. `inspector-42` from Flutter MCP `widget_inspector`).
final class EvalInspectorTarget extends EvalTarget {
  const EvalInspectorTarget(this.inspectorId);

  final String inspectorId;
}

/// A running Dart Tooling Daemon instance discovered on this machine.
final class DtdInstance {
  const DtdInstance({
    required this.wsUri,
    this.workspaceRoot,
    this.pid,
    this.dartVersion,
  });

  final String wsUri;
  final String? workspaceRoot;
  final int? pid;
  final String? dartVersion;

  Map<String, Object?> toJson() => {
    'wsUri': wsUri,
    if (workspaceRoot != null) 'workspaceRoot': workspaceRoot,
    if (pid != null) 'pid': pid,
    if (dartVersion != null) 'dartVersion': dartVersion,
  };
}

/// A running Dart/Flutter application discovered via DTD.
final class DiscoveredApp {
  const DiscoveredApp({
    required this.vmServiceUri,
    this.exposedUri,
    this.name,
    this.dtdUri,
    this.workspaceRoot,
  });

  final String vmServiceUri;
  final String? exposedUri;
  final String? name;
  final String? dtdUri;
  final String? workspaceRoot;

  /// Preferred URI for connecting from the local machine.
  String get connectUri => exposedUri ?? vmServiceUri;

  Map<String, Object?> toJson() => {
    'appUri': connectUri,
    if (exposedUri != null && exposedUri != vmServiceUri)
      'vmServiceUri': vmServiceUri,
    if (name != null) 'name': name,
    if (dtdUri != null) 'dtdUri': dtdUri,
    if (workspaceRoot != null) 'workspaceRoot': workspaceRoot,
  };
}

/// Parameters for a single Dart evaluation request.
final class EvalRequest {
  const EvalRequest({
    required this.code,
    this.appUri,
    this.isolateId,
    this.library,
    this.target,
    this.timeout = const Duration(seconds: 10),
  });

  final String code;
  final String? appUri;
  final String? isolateId;
  final String? library;
  final String? target;
  final Duration timeout;
}

/// Result of a completed Dart evaluation.
final class EvalResponse {
  const EvalResponse({
    required this.appUri,
    required this.isolateId,
    required this.libraryUri,
    required this.value,
    this.target,
    this.handles = const [],
  });

  final String appUri;
  final String isolateId;
  final String libraryUri;
  final Object? value;
  final String? target;
  final List<String> handles;

  Map<String, Object?> toJson() => {
    'appUri': appUri,
    'isolateId': isolateId,
    'library': libraryUri,
    if (target != null) 'target': target,
    'value': value,
    if (handles.isNotEmpty) 'handles': handles,
  };
}
