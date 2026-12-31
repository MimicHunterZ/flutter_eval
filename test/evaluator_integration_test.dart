import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_eval/flutter_eval.dart';
import 'package:test/test.dart';

Future<({Process process, String wsUri})> _startTargetApp() async {
  final process = await Process.start(Platform.resolvedExecutable, const [
    '--enable-vm-service=0',
    '--disable-service-auth-codes',
    'test/fixtures/target_app.dart',
  ]);
  final uriCompleter = Completer<String>();
  final stderrLines = <String>[];

  process.stdout
      .transform(utf8.decoder)
      .transform(const LineSplitter())
      .listen((line) {
        if (line.startsWith('VM_SERVICE_URI=') && !uriCompleter.isCompleted) {
          uriCompleter.complete(line.substring('VM_SERVICE_URI='.length));
        }
      });
  process.stderr
      .transform(utf8.decoder)
      .transform(const LineSplitter())
      .listen(stderrLines.add);

  final wsUri = await uriCompleter.future.timeout(
    const Duration(seconds: 10),
    onTimeout: () {
      process.kill();
      throw StateError(
        'Target app did not print VM_SERVICE_URI. stderr:\n'
        '${stderrLines.join('\n')}',
      );
    },
  );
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

  group('FlutterEvaluator live VM Service integration', () {
    late FlutterEvaluator evaluator;

    setUp(() {
      evaluator = FlutterEvaluator(keepConnections: true);
    });

    tearDown(() async {
      await evaluator.close();
    });

    test('evaluates sync, multi-statement, async/await, and void snippets', () async {
      final sum = await evaluator.eval(
        EvalRequest(appUri: wsUri, code: '1 + 2 * 3'),
      );
      expect(sum.value, 7);

      final multi = await evaluator.eval(
        EvalRequest(
          appUri: wsUri,
          code: '''
            final items = [10, 20, 30];
            var total = 0;
            for (final n in items) {
              total += n;
            }
            return total;
          ''',
        ),
      );
      expect(multi.value, 60);

      final delayed = await evaluator.eval(
        EvalRequest(
          appUri: wsUri,
          code: '''
            await Future<void>.delayed(const Duration(milliseconds: 25));
            return 'awaited-ok';
          ''',
        ),
      );
      expect(delayed.value, 'awaited-ok');

      // Void expression must compile and return null cleanly.
      final voidRes = await evaluator.eval(
        EvalRequest(
          appUri: wsUri,
          library: 'secret_repo.dart',
          code: 'SecretRepo.instance.resetVoid(7)',
        ),
      );
      expect(voidRes.value, isNull);
    });

    test('switches library scope, accesses private members, and reuses obj_ handles', () async {
      final repoRes = await evaluator.eval(
        EvalRequest(
          appUri: wsUri,
          library: 'secret_repo.dart',
          code: 'SecretRepo.instance',
        ),
      );
      expect(repoRes.handles, hasLength(1));
      final handle = repoRes.handles.single;
      expect(handle, startsWith('obj_'));
      expect(repoRes.value, {'handle': handle, 'type': 'SecretRepo'});
      expect(repoRes.libraryUri, endsWith('secret_repo.dart'));

      // Target handle auto-selects declaring library (secret_repo.dart) without passing --library.
      final secretVal = await evaluator.eval(
        EvalRequest(appUri: wsUri, target: handle, code: 'self._secretCount'),
      );
      expect(secretVal.value, 7);
      expect(secretVal.libraryUri, endsWith('secret_repo.dart'));

      final bumped = await evaluator.eval(
        EvalRequest(appUri: wsUri, target: handle, code: 'self.bump(5)'),
      );
      expect(bumped.value, 12);

      final asyncFetch = await evaluator.eval(
        EvalRequest(
          appUri: wsUri,
          target: handle,
          code: "await self.fetchAsync('val')",
        ),
      );
      expect(asyncFetch.value, 'val:12');

      // Re-returning the same instance reuses the identical obj_ handle.
      final sameRef = await evaluator.eval(
        EvalRequest(
          appUri: wsUri,
          library: 'secret_repo.dart',
          code: 'SecretRepo.instance',
        ),
      );
      expect(sameRef.handles, [handle]);
    });

    test('encodes edge values and >128KB JSON without truncation', () async {
      final edges = await evaluator.eval(
        EvalRequest(
          appUri: wsUri,
          code: '''
            final cyclic = <Object?>[1];
            cyclic.add(cyclic);
            return {
              'bigInt': 9007199254740993,
              'negBigInt': -9007199254740993,
              'nan': double.nan,
              'inf': double.infinity,
              'negInf': double.negativeInfinity,
              'nonStringMap': {1: 'one', 2: 'two'},
              'cyclic': cyclic,
            };
          ''',
        ),
      );
      final map = edges.value as Map<String, Object?>;
      expect(map['bigInt'], '9007199254740993');
      expect(map['negBigInt'], '-9007199254740993');
      expect(map['nan'], 'NaN');
      expect(map['inf'], 'Infinity');
      expect(map['negInf'], '-Infinity');
      expect(map['nonStringMap'], [
        [1, 'one'],
        [2, 'two'],
      ]);
      final cyclicOut = map['cyclic'] as List<Object?>;
      expect(cyclicOut[0], 1);
      expect(cyclicOut[1], isA<Map<String, Object?>>());
      expect((cyclicOut[1] as Map<String, Object?>)['handle'], startsWith('obj_'));

      // >128KB payload must arrive intact via ServiceExtensionResponse.
      final large = await evaluator.eval(
        EvalRequest(appUri: wsUri, code: "'x' * 140000"),
      );
      expect((large.value as String).length, 140000);
    });

    test('classifies compile errors, runtime errors, stale refs, and timeouts', () async {
      await expectLater(
        () => evaluator.eval(
          EvalRequest(appUri: wsUri, code: 'final int x = "not_an_int"; x'),
        ),
        throwsA(
          isA<EvalException>()
              .having((e) => e.code, 'code', EvalErrorCode.compileError)
              .having(
                (e) => e.execution,
                'execution',
                EvalExecutionState.notStarted,
              ),
        ),
      );

      await expectLater(
        () => evaluator.eval(
          EvalRequest(appUri: wsUri, code: "throw StateError('boom')"),
        ),
        throwsA(
          isA<EvalException>()
              .having((e) => e.code, 'code', EvalErrorCode.evalFailed)
              .having(
                (e) => e.execution,
                'execution',
                EvalExecutionState.failed,
              )
              .having((e) => e.message, 'message', contains('boom')),
        ),
      );

      await expectLater(
        () => evaluator.eval(
          EvalRequest(
            appUri: wsUri,
            target: 'obj_00000000000000000000000000000000',
            code: 'self',
          ),
        ),
        throwsA(
          isA<EvalException>().having(
            (e) => e.code,
            'code',
            EvalErrorCode.staleRef,
          ),
        ),
      );

      await expectLater(
        () => evaluator.eval(
          EvalRequest(
            appUri: wsUri,
            code: 'await Future<void>.delayed(const Duration(seconds: 5))',
            timeout: const Duration(milliseconds: 250),
          ),
        ),
        throwsA(
          isA<EvalException>().having(
            (e) => e.code,
            'code',
            EvalErrorCode.timeout,
          ),
        ),
      );
    });

    test('connectVmService follows HTTP 302 redirects (DDS takeover)', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      server.listen((req) {
        req.response.statusCode = HttpStatus.found;
        req.response.headers.set(HttpHeaders.locationHeader, wsUri);
        req.response.close();
      });

      final redirectUri = 'http://127.0.0.1:${server.port}/ws';
      final result = await evaluator.eval(
        EvalRequest(appUri: redirectUri, code: '21 * 2'),
      );
      expect(result.value, 42);
    });
  });
}
