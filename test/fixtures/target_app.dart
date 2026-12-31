import 'dart:async';
import 'dart:developer' as developer;
import 'dart:isolate';

import 'secret_repo.dart';

Future<void> main() async {
  // Keep SecretRepo loaded in the isolate.
  final _ = SecretRepo.instance;
  final info = await developer.Service.getInfo();
  final uri =
      info.serverWebSocketUri ??
      (await developer.Service.controlWebServer(
        enable: true,
        silenceOutput: true,
      )).serverWebSocketUri;
  print('VM_SERVICE_URI=$uri');
  // Keep the Dart VM event loop alive until terminated by test teardown.
  final keepAlive = ReceivePort();
  await keepAlive.first;
}
