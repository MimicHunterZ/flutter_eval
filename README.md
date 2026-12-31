<div align="center">

# flutter_eval

**Zero-SDK Dart and Flutter runtime evaluation over Dart VM Service and DTD.**

A minimal single-tool MCP server and CLI designed to complement the official Dart & Flutter MCP server (`dart mcp-server`).

![Dart SDK](https://img.shields.io/badge/Dart-3.8%2B-0175C2?style=flat-square&logo=dart&logoColor=white)
![Flutter](https://img.shields.io/badge/Flutter-Zero%20SDK-027DFD?style=flat-square&logo=flutter&logoColor=white)
[![Apache 2.0](https://img.shields.io/badge/License-Apache%202.0-64748B?style=flat-square)](LICENSE)

**English** · [简体中文](README.zh-CN.md)

</div>

The official Dart & Flutter MCP server (`dart mcp-server`) gives coding agents hot reload, `widget_inspector`, and runtime errors, but it does not provide a high-level runtime `eval` tool. Calling raw VM Service `evaluate` directly is synchronous only, truncates strings at 128 characters, cannot keep object handles across calls, and cannot bind `widget_inspector` nodes into typed `state` / `widget` variables.

`flutter_eval` fills that gap with **zero changes to your Flutter app** (`pubspec.yaml` stays untouched) and exposes **only one MCP tool (`flutter_eval`)** alongside a thin CLI.

## Capabilities

| Capability | What it does |
| --- | --- |
| **Zero-SDK Bootstrap** | Installs a lightweight `ext.flutter_eval.bridge` extension on demand inside the running Debug isolate. Nothing to add to your app or Release builds. |
| **Auto-Discovery via DTD** | Finds active `flutter run` / `flutter attach` / IDE sessions via `dart tooling-daemon --list` and `package:dtd`. Omit `appUri` when a single app is running; multiple apps return a candidate list. |
| **Async & Multi-Statement Dart** | Folds comments and multiline strings automatically; supports expressions, multi-statement blocks, `void` calls, and direct `await` / `Future` resolution. |
| **Library Scoping (`library`)** | Evaluates inside any loaded library (full URI or unique path suffix) to read or mutate library-private fields and singletons without changing imports. |
| **Lossless JSON & Handles (`obj_…`)** | Encodes large payloads without 128-character truncation, handles safe-int bounds, `NaN`/`Infinity`, circular references, non-string Map keys, and issues weak-reference `obj_…` handles reusable across calls and CLI processes. |
| **Official `widget_inspector` Binding** | Accepts `inspector-…` IDs returned by the official Flutter MCP `widget_inspector`, verifies `Element.mounted`, injects `self`, `state`, `widget`, and `renderObject`, and auto-selects the declaring library. |

## Installation

Requires Dart SDK 3.8+ (Dart 3.9+ / Flutter 3.35+ recommended for DTD auto-discovery and running alongside `dart mcp-server`).

### Global install via Dart Pub (recommended)

```bash
dart pub global activate --source git https://github.com/MimicHunterZ/flutter_eval.git
```

Make sure `~/.pub-cache/bin` (macOS/Linux) or `%LOCALAPPDATA%\Pub\Cache\bin` (Windows) is on your `PATH`, then verify:

```bash
flutter_eval --help
```

> If `~/.pub-cache/bin` is not on your `PATH`, replace `"command": "flutter_eval", "args": ["mcp"]` in the MCP configs below with `"command": "dart", "args": ["pub", "global", "run", "flutter_eval", "mcp"]`.

### Optional: compile a standalone native binary

```bash
git clone https://github.com/MimicHunterZ/flutter_eval.git
cd flutter_eval
dart pub get
dart compile exe bin/flutter_eval.dart -o build/flutter_eval
```

Then point your MCP client `"command"` directly to `/absolute/path/to/flutter_eval/build/flutter_eval` with `"args": ["mcp"]`.

## Set up your MCP client

`flutter_eval` is built to sit right next to the official Dart & Flutter MCP server (`dart mcp-server`), adding only 1 tool (`flutter_eval`) to your agent's context.

### Claude Code

```bash
claude mcp add flutter-eval -- flutter_eval mcp
```

Or in `.mcp.json` (alongside the official Dart MCP server):

```json
{
  "mcpServers": {
    "dart": {
      "command": "dart",
      "args": ["mcp-server"]
    },
    "flutter-eval": {
      "command": "flutter_eval",
      "args": ["mcp"]
    }
  }
}
```

### Codex CLI

```bash
codex mcp add flutter-eval -- flutter_eval mcp
```

Or in `~/.codex/config.toml`:

```toml
[mcp_servers.dart]
command = "dart"
args = ["mcp-server"]

[mcp_servers.flutter-eval]
command = "flutter_eval"
args = ["mcp"]
```

### Cursor

Add to `~/.cursor/mcp.json` (global) or `.cursor/mcp.json` (project):

```json
{
  "mcpServers": {
    "dart": {
      "command": "dart",
      "args": ["mcp-server"]
    },
    "flutter-eval": {
      "command": "flutter_eval",
      "args": ["mcp"]
    }
  }
}
```

### Gemini CLI

Add to `~/.gemini/settings.json` (global) or `.gemini/settings.json` (project):

```json
{
  "mcpServers": {
    "dart": {
      "command": "dart",
      "args": ["mcp-server"]
    },
    "flutter-eval": {
      "command": "flutter_eval",
      "args": ["mcp"]
    }
  }
}
```

### VS Code (Copilot)

Add to `.vscode/mcp.json`:

```json
{
  "servers": {
    "flutter-eval": {
      "type": "stdio",
      "command": "flutter_eval",
      "args": ["mcp"]
    }
  }
}
```

## Connecting to running apps

- **Flutter apps**: Run your app in debug mode via `flutter run`, `flutter attach`, or your IDE. Flutter automatically hosts and registers with the Dart Tooling Daemon (DTD) unless `--no-dds` is passed.
- **Pure Dart apps**: Start with `dart --observe ...` to register with DTD, or pass the VM Service URI directly via `appUri` / `--uri`.
- **No `connect` step needed**: Calling `flutter_eval` without `appUri` auto-discovers the single active app. If multiple apps are running, the error lists all candidate `appUri` values so the agent can retry immediately.

## Examples

### 1. Pair with official Flutter MCP `widget_inspector`

After the official `widget_inspector` returns a widget node such as `MyHomePage` with `valueId: "inspector-4"`:

```json
// Read private state and verify bindings (auto-selects declaring library)
{
  "target": "inspector-4",
  "code": "{\"state\": state.runtimeType.toString(), \"counter\": state._counter}"
}
```

```json
// Mutate state and trigger UI rebuild
{
  "target": "inspector-4",
  "code": "state.setState(() { state._counter += 5; }); await WidgetsBinding.instance.endOfFrame; return state._counter;"
}
```

Bound variables for `Element` targets:
- `self`: the `Element` (`BuildContext`)
- `state`: `StatefulElement.state` (`null` for stateless widgets)
- `widget`: `element.widget`
- `renderObject`: `element.findRenderObject()`

### 2. Inspect private singletons and reuse `obj_…` handles

```json
// Step 1: Switch scope to repo.dart and obtain a weak-reference handle
{
  "library": "repo.dart",
  "code": "DemoRepo.instance"
}
// -> { "value": { "handle": "obj_05ff...", "type": "DemoRepo" }, "handles": ["obj_05ff..."] }
```

```json
// Step 2: Reuse the handle in a later call (auto-selects declaring library)
{
  "target": "obj_05ff...",
  "code": "self.bump(23); return await self.fetchStatus();"
}
```

### 3. CLI usage

```bash
# List running apps discovered via DTD
flutter_eval list

# Evaluate inline Dart (auto-discovers the single active app)
flutter_eval eval '1 + 2 * 3'

# Target a specific library by unique path suffix
flutter_eval eval --library repo.dart 'DemoRepo.instance'

# Reuse an object handle across separate CLI invocations
flutter_eval eval obj_05ff... 'await self.fetchStatus()'

# Bind a Flutter widget_inspector valueId
flutter_eval eval inspector-4 'state._counter'

# Evaluate a multi-line file with explicit VM Service URI
flutter_eval eval --uri ws://127.0.0.1:50755/token/ws --file query.dart
```

## MCP tool reference

`flutter_eval` exposes a single tool named **`flutter_eval`**:

| Parameter | Type | Required | Description |
| --- | --- | :---: | --- |
| `code` | `string` | One of `code` / `filePath` | Inline Dart expression or multi-statement snippet. |
| `filePath` | `string` | One of `code` / `filePath` | Local path to a `.dart` snippet file. |
| `appUri` | `string` | No | Explicit VM Service URI (`ws://` or `http://`). Omit to auto-discover via DTD. |
| `isolateId` | `string` | No | Isolate ID when multiple Flutter engines or isolates are active. |
| `library` | `string` | No | Full library URI or unique path suffix (e.g. `repo.dart`). |
| `target` | `string` | No | `obj_…` handle from a prior eval or `inspector-…` ID from Flutter `widget_inspector`. |
| `timeoutMs` | `int` | No | Timeout in milliseconds (default `10000`). |

Errors return structured JSON with `code` (`INVALID_ARGS`, `NOT_FOUND`, `AMBIGUOUS`, `UNSUPPORTED`, `COMPILE_ERROR`, `EVAL_FAILED`, `STALE_REF`, `NOT_MOUNTED`, `TIMEOUT`, `DISCONNECTED`, `INTERNAL`) and `execution` (`not_started`, `failed`, or `unknown`).

## How it works

1. Connects to the target Dart VM Service (following HTTP 302 redirects when DDS has taken over) and verifies expression compilation is available.
2. On the first call to an isolate, bootstraps `ext.flutter_eval.bridge` via `dart:developer.registerExtension` and indexes its weak-reference state map with `WidgetInspectorService` (or falls back to extension closure recovery on non-Flutter Dart isolates).
3. Compiles your snippet in two phases: `evaluate` compiles a deferred `() async { ... }` closure in the chosen library scope (so compile errors always fail with `execution: "not_started"`), then `ext.flutter_eval.bridge` awaits completion and returns the full JSON payload.
4. Hot reload keeps the bridge and live handles intact; hot restart resets the isolate cleanly and triggers a fresh bootstrap on the next call.

## Scope and when to use MobileUse

`flutter_eval` intentionally stays small and zero-SDK. It requires an active `flutter run` / `flutter attach` / IDE session (which provides `compileExpression`) and focuses solely on Dart runtime evaluation.

If you need standalone cold-start Debug APK/IPA debugging (without `flutter run`), unified Android/iOS native + Flutter `PlatformView` UI trees with occlusion detection, source location across native frameworks, Kotlin/Swift native `eval`, or real device touch/text input (`tap`, `type`, `fill`), see [MobileUse](https://github.com/MimicHunterZ/MobileUse).

## License

[Apache-2.0](LICENSE)
