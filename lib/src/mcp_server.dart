import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dart_mcp/server.dart';

import 'errors.dart';
import 'evaluator.dart';
import 'models.dart';

/// Minimal MCP server exposing a single `flutter_eval` tool to complement the
/// official Dart & Flutter MCP server with zero-SDK runtime evaluation.
base class FlutterEvalMcpServer extends MCPServer with ToolsSupport {
  FlutterEvalMcpServer(super.channel, {FlutterEvaluator? evaluator})
    : _evaluator = evaluator ?? FlutterEvaluator(keepConnections: true),
      super.fromStreamChannel(
        implementation: Implementation(name: 'flutter-eval', version: '0.1.0'),
        instructions:
            'Evaluates Dart expressions or statements inside a running '
            'Flutter debug app over Dart VM Service without any embedded SDK. '
            'Auto-discovers the active app via DTD when appUri is omitted. '
            'Supports async/await, --library scoping for private members, '
            'cross-call object handles (obj_...), and binding Flutter '
            'widget_inspector valueIds (inspector-...).',
      ) {
    registerTool(evalTool, _handleEval);
  }

  final FlutterEvaluator _evaluator;

  /// The single MCP tool exposed by this server.
  static final Tool evalTool = Tool(
    name: 'flutter_eval',
    description:
        'Execute Dart code (expression or multi-statement, sync or async/await) '
        'inside a running Flutter/Dart debug app over VM Service. '
        'Omit appUri to auto-discover the active app via DTD (if multiple apps '
        'are running, the error lists their appUris). '
        'Pass library (full URI or unique path suffix) to access library-private '
        'members. Pass target as an obj_... handle from a prior eval or an '
        'inspector-... valueId from Flutter widget_inspector (binds self, state, '
        'widget, and renderObject).',
    inputSchema: Schema.object(
      properties: {
        'code': Schema.string(
          description:
              'Inline Dart expression or statements to evaluate. '
              'Provide either code or filePath, not both.',
        ),
        'filePath': Schema.string(
          description:
              'Path to a local .dart snippet file to evaluate. '
              'Provide either code or filePath, not both.',
        ),
        'appUri': Schema.string(
          description:
              'Optional VM Service URI (ws:// or http://). When omitted, '
              'auto-discovers the single active app via DTD.',
        ),
        'isolateId': Schema.string(
          description:
              'Optional isolate ID (only needed when multiple Flutter engines '
              'or isolates are active).',
        ),
        'library': Schema.string(
          description:
              'Optional library URI or unique path suffix (e.g. '
              '"counter_page.dart") to evaluate inside that library scope.',
        ),
        'target': Schema.string(
          description:
              'Optional target to bind: an obj_... handle returned by a prior '
              'flutter_eval call, or an inspector-... valueId from Flutter '
              'widget_inspector.',
        ),
        'timeoutMs': Schema.int(
          description: 'Optional timeout in milliseconds (default: 10000).',
        ),
      },
    ),
  );

  Future<CallToolResult> _handleEval(CallToolRequest request) async {
    try {
      final args = request.arguments ?? const <String, Object?>{};
      final inlineCode = args['code'] as String?;
      final filePath = args['filePath'] as String?;

      if ((inlineCode == null && filePath == null) ||
          (inlineCode != null && filePath != null)) {
        throw const EvalException(
          EvalErrorCode.invalidArgs,
          'Provide exactly one of `code` or `filePath`.',
        );
      }

      final String code;
      if (filePath != null) {
        final file = File(filePath);
        if (!await file.exists()) {
          throw EvalException(
            EvalErrorCode.notFound,
            'Snippet file not found: $filePath',
          );
        }
        code = await file.readAsString();
      } else {
        code = inlineCode!;
      }

      final timeoutMs = (args['timeoutMs'] as int?) ?? 10000;
      final response = await _evaluator.eval(
        EvalRequest(
          code: code,
          appUri: args['appUri'] as String?,
          isolateId: args['isolateId'] as String?,
          library: args['library'] as String?,
          target: args['target'] as String?,
          timeout: Duration(milliseconds: timeoutMs),
        ),
      );

      final jsonMap = response.toJson();
      return CallToolResult(
        content: [
          TextContent(text: const JsonEncoder.withIndent('  ').convert(jsonMap)),
        ],
        structuredContent: jsonMap,
      );
    } on EvalException catch (err) {
      final errorJson = err.toJson();
      return CallToolResult(
        isError: true,
        content: [
          TextContent(
            text: const JsonEncoder.withIndent('  ').convert(errorJson),
          ),
        ],
        structuredContent: errorJson,
      );
    } catch (err) {
      final errorJson = EvalException(
        EvalErrorCode.internal,
        err.toString(),
      ).toJson();
      return CallToolResult(
        isError: true,
        content: [
          TextContent(
            text: const JsonEncoder.withIndent('  ').convert(errorJson),
          ),
        ],
        structuredContent: errorJson,
      );
    }
  }

  @override
  Future<void> shutdown() async {
    await _evaluator.close();
    await super.shutdown();
  }
}
