import 'dart:async';

import 'package:dio/dio.dart';
import 'package:universal_html/html.dart';
import 'package:vocechat_client/app.dart';
import 'package:vocechat_client/app_consts.dart';
import 'package:vocechat_client/services/persistent_connection/persistent_connection.dart';

class VoceSse extends PersistentConnection {
  static final VoceSse _singleton = VoceSse._internal();

  VoceSse._internal() {
    type = PersistentConnectionType.sse;
  }

  factory VoceSse() {
    return _singleton;
  }

  EventSource? eventSource;
  Timer? _heartbeatWatchdog;
  static const Duration _heartbeatTimeout = Duration(seconds: 45);

  void _resetHeartbeatWatchdog() {
    _heartbeatWatchdog?.cancel();
    _heartbeatWatchdog = Timer(_heartbeatTimeout, () {
      if (isConnected) {
        App.logger.warning(
            "SSE heartbeat timed out after ${_heartbeatTimeout.inSeconds}s, reconnecting");
        onError("SSE heartbeat timeout");
      }
    });
  }

  void _cancelHeartbeatWatchdog() {
    _heartbeatWatchdog?.cancel();
    _heartbeatWatchdog = null;
  }

  @override
  Future<bool> checkAvailability() async {
    final url = await prepareConnectionUrl(type);

    try {
      final response = await Dio().get(url);

      if (response.statusCode == 200) {
        return true;
      }
    } catch (e) {
      App.logger.severe(e);
    }

    return false;
  }

  @override
  Future<void> connect() async {
    if (isConnecting) return;

    await close();

    isConnecting = true;
    fireAfterReady(false);

    final url = await prepareConnectionUrl(type);
    if (url.isEmpty) {
      isConnecting = false;
      return;
    }
    App.logger.info("Connecting SSE: $url");
    App.app.statusService?.fireSseLoading(PersConnStatus.connecting);

    final eventSource = EventSource(Uri.parse(url).toString());

    try {
      eventSource.onMessage.listen((event) {
        App.app.statusService?.fireSseLoading(PersConnStatus.successful);
        App.logger.info(event.data);

        isConnecting = false;
        isConnected = true;
        resetReconnectionDelay();
        _resetHeartbeatWatchdog();

        if (event.data.toString().trim().isNotEmpty) {
          fireServerEvent(event.data);
        }
      });

      eventSource.onOpen.listen((event) {
        App.app.statusService?.fireSseLoading(PersConnStatus.successful);
        isConnecting = false;
        isConnected = true;
        resetReconnectionDelay();
        _resetHeartbeatWatchdog();
      });

      eventSource.onError.listen((event) {
        onError(event);
      });
    } catch (e) {
      App.logger.severe(e);

      onError(e);
    }

    this.eventSource = eventSource;
  }

  @override
  Future<void> close() async {
    _cancelHeartbeatWatchdog();
    eventSource?.close();
    eventSource = null;

    await generalClose();
  }
}
