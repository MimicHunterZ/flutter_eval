import 'package:flutter_eval/flutter_eval.dart';
import 'package:test/test.dart';

void expectEvalError(
  void Function() fn,
  EvalErrorCode code, [
  String? messageContains,
]) {
  expect(
    fn,
    throwsA(
      isA<EvalException>()
          .having((e) => e.code, 'code', code)
          .having(
            (e) => e.message,
            'message',
            messageContains == null ? anything : contains(messageContains),
          ),
    ),
  );
}

void main() {
  group('parseDartSnippet & formatDartSnippet', () {
    test('prepares expressions and statements with nullable bindings', () {
      final expr = parseDartSnippet('1 + 2');
      expect(expr.folded, '1 + 2');
      expect(expr.isStatements, isFalse);
      expect(
        formatDartSnippet(expr, pinId: 'pin_1'),
        "(() { final feFn = () async => (1 + 2); fePending['pin_1'] = feFn; return true; })()",
      );

      expect(
        formatDartSnippet(
          expr,
          nullBindings: const ['state', 'renderObject'],
          pinId: 'pin_2',
        ),
        "(() { final dynamic state = null; final dynamic renderObject = null; "
        "final feFn = () async => (1 + 2); fePending['pin_2'] = feFn; return true; })()",
      );

      final stmt = parseDartSnippet('final x = 1;\nreturn x + 1;');
      expect(stmt.folded, 'final x = 1; return x + 1;');
      expect(stmt.isStatements, isTrue);
      expect(
        formatDartSnippet(stmt, pinId: 'pin_3'),
        "(() { final feFn = () async { final x = 1; return x + 1; }; fePending['pin_3'] = feFn; return true; })()",
      );
    });

    test('distinguishes braced blocks from map/set literals', () {
      expect(
        parseDartSnippet('/* block */ { final n = 41; return n + 1; }')
            .isStatements,
        isTrue,
      );
      expect(parseDartSnippet('{ print(1); }').isStatements, isTrue);

      for (final expr in const [
        '{}',
        '{1, 2}',
        "{'key': ';'}",
        "{'f': () { return 42; }}",
        '{() { return 1; }}',
      ]) {
        expect(parseDartSnippet(expr).isStatements, isFalse, reason: expr);
      }
    });

    test('classifies block statements and labeled loops', () {
      for (final stmt in const [
        'if (ok) { return 1; }',
        'for (final x in xs) { print(x); }',
        'await for (final x in stream) { return x; }',
        'outer: await for (final x in stream) { if (x < 0) break outer; return x; }',
        'outer: inner: await /* next */ for (final x in stream) { break outer; }',
        'while (flag) { step(); }',
        'try { work(); } catch (e) { return e; }',
      ]) {
        expect(parseDartSnippet(stmt).isStatements, isTrue, reason: stmt);
      }

      for (final expr in const [
        'const [1, 2]',
        "throw StateError('boom')",
        'items.map((e) { final v = e + 1; return v; }).toList()',
        'ifValue + 1',
        'await fetchValue()',
        'await formatValue()',
        '(label: await fetchValue())',
      ]) {
        expect(parseDartSnippet(expr).isStatements, isFalse, reason: expr);
      }
    });

    test('distinguishes switch statements from switch expressions', () {
      for (final stmt in const [
        "switch (x) {\n  case 1:\n    return 'a';\n  default:\n    return 'b';\n}",
        'switch (x) { case int n when check((v) => v > 0): return n; default: return 0; }',
        "switch (fn(')')) { case 1: return true; }",
        'switch (x) {}',
      ]) {
        expect(parseDartSnippet(stmt).isStatements, isTrue, reason: stmt);
      }

      for (final expr in const [
        "switch (x) { 1 => 'a', _ => 'b' }",
        'switch (x) { int n when check((v) => v > 0) => n, _ => 0 }',
        "switch (x) { 1 => () { switch (y) { case 0: return 'z'; } }, _ => () => 'w' }",
        "switch (x) { [1, 2] => 'list', _ => 'other' }",
        'switch (x) { caseValue => 1, defaultValue => 2 }',
        "switch (x) { 'case' => 1, 'default' => 2 }",
        'switch (x) {} + 1',
      ]) {
        expect(parseDartSnippet(expr).isStatements, isFalse, reason: expr);
      }
    });

    test('folds triple-quoted, raw, and interpolated strings', () {
      expect(
        parseDartSnippet("'''\nline1\nline2'''").folded,
        r"'line1\nline2'",
      );
      expect(
        parseDartSnippet("'''\r\nline1\r\nline2'''").folded,
        r"'line1\nline2'",
      );
      expect(parseDartSnippet("'''it's fine'''").folded, r"'it\'s fine'");
      expect(
        parseDartSnippet('"""say "hi" ok"""').folded,
        r'"say \"hi\" ok"',
      );
      expect(
        parseDartSnippet("r'''\npath\\to\\\$file \"q\"\nline2\r'''").folded,
        r'"path\\to\\\$file \"q\"\nline2\r"',
      );
      expect(
        parseDartSnippet("varr + 'ok'").folded,
        "varr + 'ok'",
      );

      final interp = parseDartSnippet(
        "'''line1\n\${\n  // comment\n  items.map((e) => e['k']).join(',')\n}\nline2'''",
      );
      expect(interp.isStatements, isFalse);
      expect(interp.folded, isNot(contains('\n')));
      expect(interp.folded, isNot(contains('comment')));
      expect(interp.folded, contains("items.map((e) => e['k']).join(',')"));
    });

    test('strips comments, guards top-level imports, and catches syntax errors', () {
      final parsed = parseDartSnippet('''
        // sum
        final a = 10; /* outer /* nested */ comment */
        final b = "hello // not /* a */ comment";
        return a + b.length;
      ''');
      expect(parsed.isStatements, isTrue);
      expect(parsed.folded, isNot(contains('\n')));
      expect(parsed.folded, contains('"hello // not /* a */ comment"'));

      for (final bad in const [
        "import 'dart:math';\npi",
        '/* leading */\n// comment\nimport "package:demo/repo.dart";\n1',
        "import/*c*/'dart:math';\n1",
        "import r'dart:math';",
      ]) {
        expectEvalError(
          () => parseDartSnippet(bad),
          EvalErrorCode.invalidArgs,
          'library',
        );
      }

      expect(() => parseDartSnippet("// import 'dart:math';\n1 + 1"), returnsNormally);
      expect(() => parseDartSnippet('importer + 1'), returnsNormally);

      expectEvalError(
        () => parseDartSnippet('   // only comment'),
        EvalErrorCode.invalidArgs,
        'non-empty',
      );
      expectEvalError(
        () => parseDartSnippet("'line1\nline2'"),
        EvalErrorCode.compileError,
        'string',
      );
      expectEvalError(
        () => parseDartSnippet('"hello \${1 + 2'),
        EvalErrorCode.compileError,
        'interpolation',
      );
      expectEvalError(
        () => parseDartSnippet('/* outer /* inner */ 1'),
        EvalErrorCode.compileError,
        'comment',
      );
    });
  });
}
