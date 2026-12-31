import 'package:dtd/dtd.dart';
import 'package:flutter_eval/flutter_eval.dart';
import 'package:test/test.dart';

void main() {
  group('normalizeVmServiceWsUri & redirects', () {
    test('normalizes http/https/ws URIs to /ws', () {
      expect(
        normalizeVmServiceWsUri('http://127.0.0.1:51234/abc=/'),
        'ws://127.0.0.1:51234/abc=/ws',
      );
      expect(
        normalizeVmServiceWsUri('http://127.0.0.1:51234/abc='),
        'ws://127.0.0.1:51234/abc=/ws',
      );
      expect(
        normalizeVmServiceWsUri('https://localhost:8443/token/ws'),
        'wss://localhost:8443/token/ws',
      );
      expect(
        normalizeVmServiceWsUri('ws://127.0.0.1:51234/abc=/ws'),
        'ws://127.0.0.1:51234/abc=/ws',
      );
    });

    test('rejects invalid URIs', () {
      expect(
        () => normalizeVmServiceWsUri('ftp://127.0.0.1:8080/ws'),
        throwsA(
          isA<EvalException>().having(
            (e) => e.code,
            'code',
            EvalErrorCode.invalidArgs,
          ),
        ),
      );
      expect(
        () => normalizeVmServiceWsUri('not a uri'),
        throwsA(
          isA<EvalException>().having(
            (e) => e.code,
            'code',
            EvalErrorCode.invalidArgs,
          ),
        ),
      );
    });

    test('resolves redirect locations relative to base WS URI', () {
      final base = Uri.parse('ws://127.0.0.1:50000/tok/ws');
      expect(
        resolveRedirectWsUri('http://127.0.0.1:60000/dds/', base),
        'ws://127.0.0.1:60000/dds/ws',
      );
      expect(
        resolveRedirectWsUri('/newTok/ws', base),
        'ws://127.0.0.1:50000/newTok/ws',
      );
    });
  });

  group('parseDtdListJson & AppDiscovery', () {
    test('parses dart tooling-daemon --list --machine JSON', () {
      const sample = '''
[
  {
    "wsUri": "ws://127.0.0.1:65532/abc=",
    "epoch": 1798703114197,
    "pid": 41359,
    "dartVersion": "3.13.5",
    "workspaceRoot": "/tmp/app"
  }
]
''';
      final instances = parseDtdListJson(sample);
      expect(instances, hasLength(1));
      expect(instances.single.wsUri, 'ws://127.0.0.1:65532/abc=');
      expect(instances.single.workspaceRoot, '/tmp/app');
      expect(instances.single.pid, 41359);
    });

    test('resolves unique app, errors on 0 or multiple apps, and deduplicates', () async {
      final emptyDiscovery = AppDiscovery(
        listDtdJson: () async => '[]',
        fetchVmServices: (_, _) async => const [],
      );
      await expectLater(
        () => emptyDiscovery.resolveAppUri(null),
        throwsA(
          isA<EvalException>().having(
            (e) => e.code,
            'code',
            EvalErrorCode.notFound,
          ),
        ),
      );

      final singleDiscovery = AppDiscovery(
        listDtdJson: () async =>
            '[{"wsUri":"ws://127.0.0.1:1001/a"},{"wsUri":"ws://127.0.0.1:1002/b"}]',
        fetchVmServices: (_, _) async => const [
          VmServiceInfo(
            uri: 'http://127.0.0.1:5555/tok/',
            name: 'Flutter - iPhone',
          ),
        ],
      );
      expect(
        await singleDiscovery.resolveAppUri(null),
        'ws://127.0.0.1:5555/tok/ws',
      );

      final multiDiscovery = AppDiscovery(
        listDtdJson: () async => '[{"wsUri":"ws://127.0.0.1:1001/a"}]',
        fetchVmServices: (_, _) async => const [
          VmServiceInfo(uri: 'ws://127.0.0.1:5555/a/ws', name: 'App A'),
          VmServiceInfo(uri: 'ws://127.0.0.1:5556/b/ws', name: 'App B'),
        ],
      );
      await expectLater(
        () => multiDiscovery.resolveAppUri(null),
        throwsA(
          isA<EvalException>()
              .having((e) => e.code, 'code', EvalErrorCode.ambiguous)
              .having((e) => e.message, 'message', contains('App A'))
              .having((e) => e.message, 'message', contains('App B')),
        ),
      );

      // Explicit appUri bypasses DTD discovery.
      expect(
        await multiDiscovery.resolveAppUri('http://127.0.0.1:5556/b/'),
        'ws://127.0.0.1:5556/b/ws',
      );
    });
  });
}
