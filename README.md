# flutter_eval

Zero-SDK Dart/Flutter runtime expression evaluator over Dart VM Service and DTD.
Built to complement the official Dart & Flutter MCP server (`flutter_dart-mcp-server`) with full runtime `eval` — no embedded Flutter SDK, no `pubspec.yaml` changes, and no native Android/iOS build setup.

## Features

- **Zero SDK**: Bootstraps a lightweight `ext.flutter_eval.bridge` extension on-demand inside the target isolate via `dart:developer.registerExtension`.
- **Single-tool MCP Server + Thin CLI**: Exposes 1 MCP tool (`flutter_eval`) alongside `list` and `eval` CLI subcommands from the same Dart executable.
- **Auto-discovery via DTD**: Finds active `flutter run` / `flutter attach` / IDE sessions via `dart tooling-daemon --list --machine` + `package:dtd`, or connects directly to an explicit `appUri` / `--uri`.
- **Full Dart eval semantics**:
  - Expressions and multi-statement blocks (with automatic folding of comments and multiline strings)
  - Direct `await` / `Future` support and `void` expressions
  - `--library` / `library` scoping (full URI or unique path suffix) to access library-private fields and singletons
  - Lossless structured JSON encoding (safe-int bounds, `NaN`/`Infinity`, circular references, non-string Map keys, large responses without 128-char truncation)
  - Cross-call weak-reference object handles (`obj_…`)
  - Direct binding of Flutter `widget_inspector` IDs (`inspector-…`) with `mounted` verification and automatic `self` / `state` / `widget` / `renderObject` injection

## Requirements

- Dart SDK `^3.8.0`
- A running Flutter/Dart debug session launched via `flutter run`, `flutter attach`, or an IDE (so `compileExpression` is registered on VM Service / DDS).

## Usage

### Build a native binary (optional)

```sh
dart compile exe bin/flutter_eval.dart -o flutter_eval
```

### MCP Server

Add to your MCP client configuration (alongside the official Dart & Flutter MCP server):

```json
{
  "mcpServers": {
    "flutter-eval": {
      "command": "dart",
      "args": ["run", "/path/to/flutter_eval/bin/flutter_eval.dart", "mcp"]
    }
  }
}
```

Or using the compiled binary:

```json
{
  "mcpServers": {
    "flutter-eval": {
      "command": "/path/to/flutter_eval/flutter_eval",
      "args": ["mcp"]
    }
  }
}
```

### CLI

```sh
# List running Flutter/Dart apps discovered via DTD
dart run bin/flutter_eval.dart list

# Evaluate an inline expression (auto-discovers the single active app)
dart run bin/flutter_eval.dart eval '1 + 2'

# Evaluate inside a specific library to access private members
dart run bin/flutter_eval.dart eval --library counter_page.dart 'CounterRepo.instance'

# Reuse a returned object handle across CLI invocations
dart run bin/flutter_eval.dart eval obj_<handle> 'self._secretCount'

# Bind a Flutter widget_inspector valueId directly
dart run bin/flutter_eval.dart eval inspector-42 'state.setState(() { state._counter += 1; })'

# Evaluate a multi-line Dart snippet file
dart run bin/flutter_eval.dart eval --file query.dart
```
