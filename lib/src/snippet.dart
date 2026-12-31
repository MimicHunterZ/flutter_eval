import 'errors.dart';

/// Result of folding and classifying a Dart snippet for VM Service `evaluate`.
final class ParsedDartSnippet {
  const ParsedDartSnippet({required this.folded, required this.isStatements});

  final String folded;
  final bool isStatements;
}

final _leadingLabelsRe = RegExp(r'^(?:[A-Za-z_$][\w$]*\s*:\s*)+');
final _blockStatementStartRe = RegExp(r'^(?:if|(?:await\s+)?for|while|try)\b');
final _topLevelImportRe = RegExp(r'''^import(?=\s|['"])''');
final _identCharRe = RegExp(r'[\w$]');
final _rawEscapeRe = RegExp(r'[\\"$\r\n]');
const _rawEscapeMap = <String, String>{
  r'\': r'\\',
  '"': r'\"',
  r'$': r'\$',
  '\n': r'\n',
  '\r': r'\r',
};
final _nestedBlockCommentRe = RegExp(r'/\*|\*/');
final _stringSpecialRe = RegExp(r'''['"\\\r\n]|\$\{''');
final _segmentSyntaxRe = RegExp(r'''[{}()[\];'"\r\n]|r(?=['"])|/(?=[/*])''');
final _switchHeaderRe = RegExp(r'^switch\s*\(');
final _switchTokenRe = RegExp(
  r'''[(){}[\]'"]|(?<![\w$])r(?=['"])|=>|(?<![\w$])(?:case|default)(?![\w$])''',
);
final _openBracePrefixRe = RegExp(r'^\s*\{');

int _skipLineComment(String code, int from) {
  var i = from;
  while (i < code.length && code[i] != '\n' && code[i] != '\r') {
    i += 1;
  }
  return i;
}

int _skipNestedBlockComment(String code, int from) {
  var depth = 1;
  var cursor = from;
  while (depth > 0) {
    final match = _nestedBlockCommentRe.firstMatch(code.substring(cursor));
    if (match == null) {
      throw const EvalException(
        EvalErrorCode.compileError,
        'Unterminated Dart comment',
      );
    }
    depth += match.group(0) == '/*' ? 1 : -1;
    cursor += match.end;
  }
  return cursor;
}

int? _skipCommentAt(String code, int offset) {
  if (offset + 1 >= code.length || code[offset] != '/') return null;
  final next = code[offset + 1];
  if (next == '/') return _skipLineComment(code, offset + 2);
  if (next == '*') return _skipNestedBlockComment(code, offset + 2);
  return null;
}

({String text, int next})? _foldStringAt(String code, int start) {
  final raw =
      code[start] == 'r' &&
      (start == 0 || !_identCharRe.hasMatch(code[start - 1]));
  final offset = raw ? start + 1 : start;
  if (offset >= code.length) return null;
  final quote = code[offset];
  if (quote != "'" && quote != '"') return null;

  final triple =
      offset + 2 < code.length &&
      code[offset + 1] == quote &&
      code[offset + 2] == quote;
  final closing = triple ? quote * 3 : quote;
  final error = triple
      ? 'Unterminated Dart multiline string literal'
      : 'Unterminated Dart string literal';

  var i = offset + closing.length;
  if (triple) {
    if (code.startsWith('\r\n', i)) {
      i += 2;
    } else if (i < code.length && code[i] == '\n') {
      i += 1;
    }
  }

  if (raw) {
    final end = code.indexOf(closing, i);
    if (end < 0) {
      throw EvalException(EvalErrorCode.compileError, error);
    }
    final content = code.substring(i, end);
    if (!triple) {
      if (content.contains('\n') || content.contains('\r')) {
        throw EvalException(EvalErrorCode.compileError, error);
      }
      return (text: code.substring(start, end + 1), next: end + 1);
    }
    final escaped = content.replaceAllMapped(
      _rawEscapeRe,
      (m) => _rawEscapeMap[m.group(0)!] ?? m.group(0)!,
    );
    return (text: '"$escaped"', next: end + closing.length);
  }

  final out = StringBuffer(quote);
  while (i < code.length) {
    final match = _stringSpecialRe.firstMatch(code.substring(i));
    if (match == null) break;
    final tokenIndex = i + match.start;
    final token = match.group(0)!;
    out.write(code.substring(i, tokenIndex));
    i = i + match.end;

    if (code.startsWith(closing, tokenIndex)) {
      out.write(quote);
      return (text: out.toString(), next: tokenIndex + closing.length);
    }
    if (token == r'${') {
      final expr = _foldSegment(code, i, stopOnCloseBrace: true);
      out
        ..write(r'${')
        ..write(expr.text)
        ..write('}');
      i = expr.next;
      continue;
    }

    final escaped = token == r'\';
    final String ch;
    if (escaped) {
      if (i >= code.length) {
        throw EvalException(EvalErrorCode.compileError, error);
      }
      ch = code[i++];
    } else {
      ch = token;
    }

    if (ch == '\r' || ch == '\n') {
      if (!triple) {
        throw EvalException(EvalErrorCode.compileError, error);
      }
      if (ch == '\r' && i < code.length && code[i] == '\n') {
        i += 1;
      }
      out.write(r'\n');
    } else {
      if (escaped || ch == quote) out.write(r'\');
      out.write(ch);
    }
  }
  throw EvalException(EvalErrorCode.compileError, error);
}

({String text, int next, bool hasStatementSemicolon}) _foldSegment(
  String code,
  int start, {
  required bool stopOnCloseBrace,
}) {
  final out = StringBuffer();
  var i = start;
  var braceDepth = stopOnCloseBrace ? 1 : 0;
  var parenBracketDepth = 0;
  bool? outerBlock;
  var hasStatementSemicolon = false;

  while (i < code.length) {
    final match = _segmentSyntaxRe.firstMatch(code.substring(i));
    if (match == null) break;
    final tokenIndex = i + match.start;
    out.write(code.substring(i, tokenIndex));
    i = tokenIndex;

    final afterComment = _skipCommentAt(code, i);
    if (afterComment != null) {
      out.write(' ');
      i = afterComment;
      continue;
    }

    final str = _foldStringAt(code, i);
    if (str != null) {
      out.write(str.text);
      i = str.next;
      continue;
    }

    final ch = code[i];
    if (ch == '{') {
      outerBlock ??= !stopOnCloseBrace && out.toString().trim().isEmpty;
      braceDepth += 1;
    } else if (ch == '}' && braceDepth > 0) {
      braceDepth -= 1;
      if (braceDepth == 0) {
        if (stopOnCloseBrace) {
          return (
            text: out.toString(),
            next: i + 1,
            hasStatementSemicolon: hasStatementSemicolon,
          );
        }
        outerBlock = false;
      }
    } else if (ch == '(' || ch == '[') {
      parenBracketDepth += 1;
    } else if (ch == ')' || ch == ']') {
      if (parenBracketDepth > 0) parenBracketDepth -= 1;
    } else if (ch == ';' &&
        parenBracketDepth == 0 &&
        (braceDepth == 0 || (braceDepth == 1 && (outerBlock ?? false)))) {
      hasStatementSemicolon = true;
    }

    out.write(ch == '\r' || ch == '\n' ? ' ' : ch);
    i += 1;
  }

  if (stopOnCloseBrace) {
    throw const EvalException(
      EvalErrorCode.compileError,
      'Unterminated Dart string interpolation',
    );
  }
  out.write(code.substring(i));
  return (
    text: out.toString(),
    next: code.length,
    hasStatementSemicolon: hasStatementSemicolon,
  );
}

bool _isSwitchStatement(String code) {
  final header = _switchHeaderRe.firstMatch(code);
  if (header == null) return false;
  var cursor = header.end;
  var parens = 1;
  var brackets = 0;
  var braces = 0;

  while (cursor < code.length) {
    final match = _switchTokenRe.firstMatch(code.substring(cursor));
    if (match == null) break;
    final tokenIndex = cursor + match.start;
    final str = _foldStringAt(code, tokenIndex);
    if (str != null) {
      cursor = str.next;
      continue;
    }
    cursor = cursor + match.end;
    final ch = match.group(0)!;
    if (braces == 0) {
      if (ch == '(') parens += 1;
      if (ch == ')' && --parens == 0) {
        final body = _openBracePrefixRe.firstMatch(code.substring(cursor));
        if (body == null) return false;
        braces = 1;
        cursor += body.end;
      }
      continue;
    }
    if (ch == '(') {
      parens += 1;
    } else if (ch == ')') {
      if (parens > 0) parens -= 1;
    } else if (ch == '[') {
      brackets += 1;
    } else if (ch == ']') {
      if (brackets > 0) brackets -= 1;
    } else if (ch == '{') {
      braces += 1;
    } else if (ch == '}') {
      if (--braces == 0) return code.substring(cursor).trim().isEmpty;
    } else if (braces == 1 && parens == 0 && brackets == 0) {
      return ch != '=>';
    }
  }
  return false;
}

/// Folds comments and newlines into a single-line Dart snippet suitable for
/// VM Service `evaluate` / `compileExpression`.
ParsedDartSnippet parseDartSnippet(String code) {
  final segment = _foldSegment(code, 0, stopOnCloseBrace: false);
  final folded = segment.text.trim();
  if (folded.isEmpty) {
    throw const EvalException(
      EvalErrorCode.invalidArgs,
      'Expected a non-empty Dart snippet',
    );
  }
  if (_topLevelImportRe.hasMatch(folded)) {
    throw const EvalException(
      EvalErrorCode.invalidArgs,
      'Top-level import statements are not supported in Dart eval; '
      'use --library / library parameter instead.',
    );
  }
  final unlabelled = folded.replaceFirst(_leadingLabelsRe, '');
  final isStatements =
      segment.hasStatementSemicolon ||
      _blockStatementStartRe.hasMatch(unlabelled) ||
      _isSwitchStatement(unlabelled);
  return ParsedDartSnippet(folded: folded, isStatements: isStatements);
}

/// Wraps a parsed snippet into a deferred async closure registered into
/// `fePending[<pinIdLiteral>]` so compilation happens without executing user code.
String formatDartSnippet(
  ParsedDartSnippet parsed, {
  List<String> nullBindings = const [],
  String pendingVar = 'fePending',
  required String pinId,
}) {
  final nullPart = nullBindings
      .map((name) => 'final dynamic $name = null; ')
      .join();
  final body = parsed.isStatements
      ? '{ ${parsed.folded} }'
      : '=> (${parsed.folded})';
  final escapedPin = pinId.replaceAll(r'\', r'\\').replaceAll("'", r"\'");
  return '(() { '
      '${nullPart}final feFn = () async $body; '
      "$pendingVar['$escapedPin'] = feFn; "
      'return true; '
      '})()';
}
