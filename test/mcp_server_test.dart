import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dart_mcp/client.dart';
import 'package:flutter_eval/flutter_eval.dart';
import 'package:stream_channel/stream_channel.dart';
import 'package:test/test.dart';

Future<({Process process, String wsUri})> _startTargetApp() async {
  final process = await Process.start(Platform.resolvedExecutable, const [
    '--enable-vm-service=0',
    '--disable-service-auth-codes',
    'test/fixtures/target_app.dart',
  ]);
  final uriCompleter = Completer<String>();
  process.stdout
      .transform(utf8.decoder)
      .transform(const LineSplitter())
      .listen((line) {
        if (line.startsWith('VM_SERVICE_URI=') && !uriCompleter.isCompleted) {
          uriCompleter.complete(line.substring('VM_SERVICE_URI='.length));
        }
      });
  final wsUri = await uriCompleter.future.timeout(const Duration(seconds: 10));
  return (process: process, wsUri: wsUri);
}

void main() {
  late Process targetProc;
  late String wsUri;

  setUpAll(() async {
    final started = await _startTargetApp();
    targetProc = started.process;
    wsUri = started.wsUri;
  });

  tearDownAll(() async {
    targetProc.kill();
    await targetProc.exitCode;
  });

  test('MCP server exposes only flutter_eval and evaluates inline + file + handles', () async {
    final clientToServer = StreamController<String>();
    final serverToClient = StreamController<String>();
    final serverChannel = StreamChannel<String>(
      clientToServer.stream,
      serverToClient.sink,
    );
    final clientChannel = StreamChannel<String>(
      serverToClient.stream,
      clientToServer.sink,
    );

    final discovery = AppDiscovery(
      listDtdJson: () async => '[]',
      fetchVmServices: (_, _) async => const [],
    );
    final evaluator = FlutterEvaluator(
      discovery: discovery,
      keepConnections: true,
    );
    final mcpServer = FlutterEvalMcpServer(serverChannel, evaluator: evaluator);

    final client = MCPClient(
      Implementation(name: 'test-client', version: '0.1.0'),
    );
    final conn = client.connectServer(clientChannel);

    try {
      final init = await conn.initialize(
        InitializeRequest(
          protocolVersion: ProtocolVersion.latestSupported,
          capabilities: client.capabilities,
          clientInfo: client.implementation,
        ),
      );
      expect(init.capabilities.tools, isNotNull);
      conn.notifyInitialized();

      // Verify exactly 1 tool is exposed: `flutter_eval`.
      final tools = await conn.listTools(ListToolsRequest());
      expect(tools.tools.map((t) => t.name).toList(), ['flutter_eval']);

      // Inline async eval + handle creation.
      final res1 = await conn.callTool(
        CallToolRequest(
          name: 'flutter_eval',
          arguments: {
            'appUri': wsUri,
            'library': 'secret_repo.dart',
            'code': 'SecretRepo.instance',
          },
        ),
      );
      expect(res1.isError, isNot(true));
      final structured1 = res1.structuredContent!;
      final handle = (structured1['handles'] as List).single as String;
      expect(handle, startsWith('obj_'));

      // Follow-up eval via handle.
      final res2 = await conn.callTool(
        CallToolRequest(
          name: 'flutter_eval',
          arguments: {
            'appUri': wsUri,
            'target': handle,
            'code': "await self.fetchAsync('mcp')",
          },
        ),
      );
      expect(res2.isError, isNot(true));
      expect(res2.structuredContent!['value'], 'mcp:7');

      // File-based eval.
      final tmpDir = await Directory.systemTemp.createTemp('flutter_eval_mcp_');
      addTearDown(() => tmpDir.delete(recursive: true));
      final snippetFile = File('${tmpDir.path}/snippet.dart');
      await snippetFile.writeAsString('final x = 19;\nreturn x + 23;');

      final res3 = await conn.callTool(
        CallToolRequest(
          name: 'flutter_eval',
          arguments: {'appUri': wsUri, 'filePath': snippetFile.path},
        ),
      );
      expect(res3.isError, isNot(true));
      expect(res3.structuredContent!['value'], 42);

      // Missing app via DTD returns structured NOT_FOUND error.
      final res4 = await conn.callTool(
        CallToolRequest(name: 'flutter_eval', arguments: {'code': '1 + 1'}),
      );
      expect(res4.isError, isTrue);
      expect(res4.structuredContent!['code'], 'NOT_FOUND');
    } finally {
      await client.shutdown();
      await mcpServer.shutdown();
    }
  });
}
