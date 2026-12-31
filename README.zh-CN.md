<div align="center">

# flutter_eval

**零 SDK 的 Dart / Flutter 运行态代码求值工具（基于 Dart VM Service 与 DTD）。**

极简的单工具 MCP Server + 薄 CLI，用于补齐官方 Dart & Flutter MCP（`dart mcp-server`）缺失的运行态 `eval` 能力。

![Dart SDK](https://img.shields.io/badge/Dart-3.8%2B-0175C2?style=flat-square&logo=dart&logoColor=white)
![Flutter](https://img.shields.io/badge/Flutter-Zero%20SDK-027DFD?style=flat-square&logo=flutter&logoColor=white)
[![Apache 2.0](https://img.shields.io/badge/License-Apache%202.0-64748B?style=flat-square)](LICENSE)

[English](README.md) · **简体中文**

</div>

官方 Dart & Flutter MCP（`dart mcp-server`）已经提供了热重载、`widget_inspector` 和运行态错误读取，但缺少开箱即用的运行态 Dart `eval` 工具。直接通过底层 `vm_service` 调用 `evaluate` 仅支持同步单表达式、字符串超过 128 字符会被截断、无法跨调用保留对象句柄，也无法把 `widget_inspector` 节点直接绑定为带类型的 `state` / `widget` 变量。

`flutter_eval` 用来补齐这一环：**对目标 Flutter 应用零侵入（无需修改 `pubspec.yaml`）**，MCP 模式**仅暴露 1 个工具（`flutter_eval`）**，同时内置轻量 CLI。

## 核心能力

| 能力 | 说明 |
| --- | --- |
| **零 SDK 按需自举** | 首次调用时在目标 Debug Isolate 内通过 `dart:developer.registerExtension` 自动注册 `ext.flutter_eval.bridge`，不改应用代码，对 Release 构建零影响。 |
| **DTD 自动发现** | 通过 `dart tooling-daemon --list` 与 `package:dtd` 自动发现运行中的 `flutter run` / `flutter attach` / IDE 会话。单应用时无需传 `appUri`；多应用时自动在报错中返回候选清单。 |
| **多语句与 `await` 异步** | 自动折叠注释与多行字符串，支持表达式、多语句块、`void` 调用以及直接 `await` / `Future` 等待完成。 |
| **库作用域切换（`library`）** | 按完整库 URI 或唯一路径后缀切换求值作用域，无需修改导入即可读写库私有字段与业务单例。 |
| **完整 JSON 与对象句柄（`obj_…`）** | 长结果不截断，正确处理安全整数边界、`NaN`/`Infinity`、循环引用与非字符串键 Map，并签发跨调用、跨 CLI 进程可复用的弱引用句柄 `obj_…`。 |
| **联动官方 `widget_inspector`** | 直接接收官方 Flutter MCP `widget_inspector` 返回的 `inspector-…` ID，校验 `Element.mounted`，自动注入 `self`、`state`、`widget`、`renderObject` 并切入声明库。 |

## 安装

需要 Dart SDK 3.8+（建议 Dart 3.9+ / Flutter 3.35+，以获得完整的 DTD 自动发现并与官方 `dart mcp-server` 配合使用）。

### 通过 Dart Pub 全局安装（推荐）

```bash
dart pub global activate --source git https://github.com/MimicHunterZ/flutter_eval.git
```

确认 `~/.pub-cache/bin`（macOS/Linux）或 `%LOCALAPPDATA%\Pub\Cache\bin`（Windows）已在 `PATH` 中，验证安装：

```bash
flutter_eval --help
```

> 如果暂未将 `~/.pub-cache/bin` 加入 `PATH`，把下方 MCP 配置中的 `"command": "flutter_eval", "args": ["mcp"]` 替换为 `"command": "dart", "args": ["pub", "global", "run", "flutter_eval", "mcp"]` 即可。

### 可选：编译独立原生单二进制

```bash
git clone https://github.com/MimicHunterZ/flutter_eval.git
cd flutter_eval
dart pub get
dart compile exe bin/flutter_eval.dart -o build/flutter_eval
```

随后在 MCP 配置里将 `"command"` 直接指向 `/你的绝对路径/flutter_eval/build/flutter_eval`，`"args"` 填 `["mcp"]`。

## 配置 MCP 客户端

`flutter_eval` 适合与官方 Dart & Flutter MCP（`dart mcp-server`）并排配置，只增加 1 个 `flutter_eval` 工具，几乎不占上下文开销。

### Claude Code

```bash
claude mcp add flutter-eval -- flutter_eval mcp
```

或写入项目根目录 `.mcp.json`（与官方 Dart MCP 并排）：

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

或写入 `~/.codex/config.toml`：

```toml
[mcp_servers.dart]
command = "dart"
args = ["mcp-server"]

[mcp_servers.flutter-eval]
command = "flutter_eval"
args = ["mcp"]
```

### Cursor

写入 `~/.cursor/mcp.json`（全局）或 `.cursor/mcp.json`（项目级）：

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

写入 `~/.gemini/settings.json`（全局）或 `.gemini/settings.json`（项目级）：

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

### VS Code（Copilot）

写入 `.vscode/mcp.json`：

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

## 应用如何自动被发现

- **Flutter 应用**：通过 `flutter run`、`flutter attach` 或 IDE 启动 Debug 模式即可。只要未传入 `--no-dds`，Flutter 工具链默认会自动托管并注册到 Dart Tooling Daemon（DTD）。
- **纯 Dart 应用**：启动时加上 `dart --observe ...` 即可注册到 DTD，或直接通过 `appUri` / `--uri` 传入 VM Service URI。
- **免手工 `connect`**：调用 `flutter_eval` 省略 `appUri` 时会自动选中唯一的活跃应用；若同时运行多个应用，报错结果会直接附带所有候选 `appUri`，Agent 可直接选定重调。

## 使用示例

### 1. 联动官方 Flutter MCP `widget_inspector`

通过官方 `widget_inspector` 拿到节点 ID（例如 `MyHomePage` 的 `valueId: "inspector-4"`）后，直接传给 `flutter_eval`：

```json
// 读取私有状态并核对绑定类型（自动切入声明库）
{
  "target": "inspector-4",
  "code": "{\"state\": state.runtimeType.toString(), \"counter\": state._counter}"
}
```

```json
// 调用 setState 修改界面并等待渲染帧结束
{
  "target": "inspector-4",
  "code": "state.setState(() { state._counter += 5; }); await WidgetsBinding.instance.endOfFrame; return state._counter;"
}
```

命中 `Element` 时自动注入的变量：
- `self`：当前 `Element`（即 `BuildContext`）
- `state`：`StatefulElement.state`（无状态组件为 `null`）
- `widget`：`element.widget`
- `renderObject`：`element.findRenderObject()`

### 2. 切库查私有单例并复用 `obj_…` 句柄

```json
// 第 1 步：切入 repo.dart 作用域，取出业务单例的弱引用句柄
{
  "library": "repo.dart",
  "code": "DemoRepo.instance"
}
// -> { "value": { "handle": "obj_05ff...", "type": "DemoRepo" }, "handles": ["obj_05ff..."] }
```

```json
// 第 2 步：后续直接传入句柄（自动切入该对象声明库，支持异步 await）
{
  "target": "obj_05ff...",
  "code": "self.bump(23); return await self.fetchStatus();"
}
```

### 3. CLI 用法

```bash
# 列出通过 DTD 发现的运行中应用
flutter_eval list

# 执行内联 Dart 表达式（单应用自动发现）
flutter_eval eval '1 + 2 * 3'

# 按路径后缀切库，读取私有符号或单例
flutter_eval eval --library repo.dart 'DemoRepo.instance'

# 跨独立 CLI 进程复用 obj_… 句柄
flutter_eval eval obj_05ff... 'await self.fetchStatus()'

# 直接绑定官方 widget_inspector 返回的 valueId
flutter_eval eval inspector-4 'state._counter'

# 指定文件与显式 VM Service URI
flutter_eval eval --uri ws://127.0.0.1:50755/token/ws --file query.dart
```

## MCP 工具参数说明

MCP Server 仅暴露 1 个工具 **`flutter_eval`**：

| 参数 | 类型 | 必填 | 说明 |
| --- | --- | :---: | --- |
| `code` | `string` | 与 `filePath` 二选一 | 内联 Dart 表达式或多语句片段。 |
| `filePath` | `string` | 与 `code` 二选一 | 本地 `.dart` 片段文件路径。 |
| `appUri` | `string` | 否 | 显式 VM Service URI（`ws://` 或 `http://`）；省略时经 DTD 自动发现。 |
| `isolateId` | `string` | 否 | 多 Flutter 引擎或多 Isolate 场景下指定目标 Isolate。 |
| `library` | `string` | 否 | 完整库 URI 或唯一路径后缀（如 `repo.dart`）。 |
| `target` | `string` | 否 | 前序 eval 返回的 `obj_…` 句柄，或官方 `widget_inspector` 返回的 `inspector-…` ID。 |
| `timeoutMs` | `int` | 否 | 超时时间（毫秒，默认 `10000`）。 |

错误统一返回结构化 JSON，包含错误码 `code`（`INVALID_ARGS`、`NOT_FOUND`、`AMBIGUOUS`、`UNSUPPORTED`、`COMPILE_ERROR`、`EVAL_FAILED`、`STALE_REF`、`NOT_MOUNTED`、`TIMEOUT`、`DISCONNECTED`、`INTERNAL`）与执行状态 `execution`（`not_started`、`failed` 或 `unknown`）。

## 工作原理

1. 连接目标 Dart VM Service（支持跟随 DDS 的 HTTP 302 重定向），核验外部表达式编译服务可用。
2. 首次访问目标 Isolate 时，通过 `dart:developer.registerExtension` 按需注册轻量扩展 `ext.flutter_eval.bridge`，并用 Flutter 公开的 `WidgetInspectorService` 索引内部弱引用状态表（非 Flutter 纯 Dart Isolate 则回退到扩展闭包上下文恢复）。
3. 采用两阶段求值：第一阶段在目标库内 `evaluate` 编译延迟闭包 `() async { ... }`（编译错误保证返回 `execution: "not_started"`），第二阶段调用 `ext.flutter_eval.bridge` 等待异步完成并直接回传完整 JSON，避免 128 字符摘要截断。
4. 热重载（Hot Reload）保持桥接与活跃句柄继续有效；热重启（Hot Restart）自动清空状态并在下次调用时重新自举。

## 适用边界与 MobileUse

`flutter_eval` 刻意保持极简与零 SDK：它要求应用已通过 `flutter run` / `flutter attach` / IDE 启动（依赖外部 `compileExpression`），只负责 Dart 运行态求值。

如果你需要不依赖 `flutter run` 的冷启动 Debug 包调试、Android/iOS 原生与 Flutter `PlatformView` 混排 UI 树及遮挡检测、原生框架源码定位、Kotlin/Swift 原生求值或真实设备级触摸与文本输入（`tap`、`type`、`fill`），请使用 [MobileUse](https://github.com/MimicHunterZ/MobileUse)。

## 许可证

[Apache-2.0](LICENSE)
