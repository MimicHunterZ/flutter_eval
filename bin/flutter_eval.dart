import 'dart:convert';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:dart_mcp/stdio.dart';
import 'package:flutter_eval/flutter_eval.dart';

Future<void> main(List<String> arguments) async {
  final runner =
      CommandRunner<int>(
          'flutter_eval',
          'Zero-SDK Dart/Flutter runtime evaluator over Dart VM Service & DTD.',
        )
        ..addCommand(_McpCommand())
        ..addCommand(_ListCommand())
        ..addCommand(_EvalCommand());

  try {
    final code = await runner.run(arguments) ?? 0;
    exitCode = code;
  } on UsageException catch (err) {
    stderr.writeln(err.message);
    stderr.writeln();
    stderr.writeln(err.usage);
    exitCode = 64;
  } on EvalException catch (err) {
    _printJson({'ok': false, 'error': err.toJson()}, pretty: true);
    exitCode = 1;
  } catch (err) {
    _printJson({
      'ok': false,
      'error': EvalException(EvalErrorCode.internal, err.toString()).toJson(),
    }, pretty: true);
    exitCode = 1;
  }
}

void _printJson(Map<String, Object?> data, {required bool pretty}) {
  final encoder = pretty
      ? const JsonEncoder.withIndent('  ')
      : const JsonEncoder();
  stdout.writeln(encoder.convert(data));
}

final class _McpCommand extends Command<int> {
  @override
  String get name => 'mcp';

  @override
  String get description =>
      'Start the minimal MCP server over stdio (exposes flutter_eval).';

  @override
  Future<int> run() async {
    final server = FlutterEvalMcpServer(
      stdioChannel(input: stdin, output: stdout),
    );
    await server.done;
    return 0;
  }
}

final class _ListCommand extends Command<int> {
  _ListCommand() {
    argParser.addFlag(
      'pretty',
      defaultsTo: true,
      help: 'Pretty-print JSON output.',
    );
  }

  @override
  String get name => 'list';

  @override
  String get description =>
      'List running Flutter/Dart apps discovered via local DTD instances.';

  @override
  Future<int> run() async {
    final pretty = argResults!['pretty'] as bool;
    final discovery = AppDiscovery();
    final apps = await discovery.listApps();
    _printJson({
      'ok': true,
      'apps': apps.map((a) => a.toJson()).toList(),
    }, pretty: pretty);
    return 0;
  }
}

final class _EvalCommand extends Command<int> {
  _EvalCommand() {
    argParser
      ..addOption(
        'uri',
        abbr: 'u',
        valueHelp: 'ws://...',
        help: 'Explicit VM Service URI (defaults to DTD auto-discovery).',
      )
      ..addOption(
        'isolate',
        valueHelp: 'isolates/...',
        help: 'Target isolate ID (when multiple isolates are active).',
      )
      ..addOption(
        'library',
        abbr: 'l',
        valueHelp: 'uri-or-suffix',
        help: 'Library URI or unique path suffix to evaluate inside.',
      )
      ..addOption(
        'file',
        abbr: 'f',
        valueHelp: 'path',
        help: 'Read Dart snippet from file instead of inline argument.',
      )
      ..addOption(
        'timeout',
        abbr: 't',
        defaultsTo: '10000',
        valueHelp: 'ms',
        help: 'Timeout in milliseconds.',
      )
      ..addFlag(
        'pretty',
        defaultsTo: true,
        help: 'Pretty-print JSON output.',
      );
  }

  @override
  String get name => 'eval';

  @override
  String get description =>
      'Evaluate Dart code inside a running Flutter/Dart debug app.';

  @override
  String get invocation =>
      'flutter_eval eval [target] [code | --file <path>] [options]';

  @override
  Future<int> run() async {
    final args = argResults!;
    final pretty = args['pretty'] as bool;
    final filePath = args['file'] as String?;
    final uri = args['uri'] as String? ?? Platform.environment['VM_SERVICE_URI'];
    final isolateId = args['isolate'] as String?;
    final library = args['library'] as String?;
    final timeoutMs = int.tryParse(args['timeout'] as String? ?? '');
    if (timeoutMs == null || timeoutMs <= 0) {
      throw const EvalException(
        EvalErrorCode.invalidArgs,
        'Expected --timeout to be a positive integer (milliseconds).',
      );
    }

    final rest = args.rest;
    String? target;
    String? code;

    if (filePath != null) {
      if (rest.length > 1) {
        throw const EvalException(
          EvalErrorCode.invalidArgs,
          'When using --file, pass at most one positional target (obj_... or inspector-...).',
        );
      }
      if (rest.length == 1) {
        target = rest.single;
      }
      final file = File(filePath);
      if (!await file.exists()) {
        throw EvalException(
          EvalErrorCode.notFound,
          'Snippet file not found: $filePath',
        );
      }
      code = await file.readAsString();
    } else {
      if (rest.isEmpty || rest.length > 2) {
        throw const EvalException(
          EvalErrorCode.invalidArgs,
          'Expected [target] <code> or --file <path>.',
        );
      }
      if (rest.length == 2) {
        target = rest[0];
        code = rest[1];
      } else {
        code = rest[0];
      }
    }

    final evaluator = FlutterEvaluator(keepConnections: false);
    try {
      final result = await evaluator.eval(
        EvalRequest(
          code: code,
          appUri: uri,
          isolateId: isolateId,
          library: library,
          target: target,
          timeout: Duration(milliseconds: timeoutMs),
        ),
      );
      _printJson({'ok': true, 'data': result.toJson()}, pretty: pretty);
      return 0;
    } finally {
      await evaluator.close();
    }
  }
}
