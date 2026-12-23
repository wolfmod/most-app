// Codex (OpenAI) — 24.12.2026
import 'dart:async';

import 'package:grpc/grpc.dart';
import 'package:hiddify/hiddifycore/generated/v2/hcore/hcore.pb.dart';
import 'package:hiddify/hiddifycore/generated/v2/hcore/hcore_service.pbgrpc.dart';

/// One loopback server lifetime. A reused TCP port does not imply a live HTTP/2 connection.
class AndroidRpc {
  AndroidRpc(this.port, this.credentials);

  final int port;
  final ChannelCredentials credentials;
  ClientChannel? _channel;

  ClientChannel get channel => _channel ??= ClientChannel(
    '127.0.0.1',
    port: port,
    options: ChannelOptions(credentials: credentials),
  );

  Future<void> close() async {
    final previous = _channel;
    _channel = null;
    await previous?.terminate();
  }

  Future<CoreClient> replace() async {
    await close();
    return CoreClient(channel);
  }

  static bool interrupted(GrpcError error) =>
      error.code == StatusCode.unavailable ||
      (error.code == StatusCode.unknown && (error.message ?? '').contains('HTTP/2'));

  // Only retry this idempotent write. Never repeat Start after an ambiguous response.
  static Future<bool> configure(CoreClient client, String json, Future<CoreClient> Function() renew) async {
    Future<bool> write(CoreClient target) async {
      final reply = await target.changeHiddifySettings(
        ChangeHiddifySettingsRequest(hiddifySettingsJson: json),
        options: CallOptions(timeout: const Duration(seconds: 4)),
      );
      return reply.messageType == MessageType.EMPTY;
    }

    try {
      return await write(client);
    } on GrpcError catch (error) {
      if (!interrupted(error)) rethrow;
      return write(await renew());
    }
  }
}

/// Serializes activity pause/resume with writes to the foreground server.
class AndroidRpcQueue {
  Future<void> _tail = Future.value();

  Future<T> run<T>(Future<T> Function() work) {
    final result = _tail.then((_) => work());
    _tail = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }
}
