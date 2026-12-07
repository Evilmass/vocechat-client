import 'dart:async';
import 'dart:io';

import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:vocechat_client/api/lib/token_api.dart';
import 'package:vocechat_client/app.dart';
import 'package:vocechat_client/firebase_options.dart';

@pragma('vm:entry-point')
Future<void> firebaseMessagingBackgroundHandler(RemoteMessage message) async {
  try {
    if (Firebase.apps.isEmpty) {
      await Firebase.initializeApp(
        options: DefaultFirebaseOptions.currentPlatform,
      );
    }
  } catch (e) {
    if (kDebugMode) {
      print("Background Firebase init failed: $e");
    }
  }

  if (kDebugMode) {
    print("FCM background message received: ${message.messageId}");
  }
}

class FcmService {
  FcmService._internal();

  static final FcmService instance = FcmService._internal();

  static const MethodChannel _androidNotificationChannel =
      MethodChannel('com.privoce.vocechatclient/notifications');

  bool _initialized = false;
  bool _permissionRequested = false;
  bool _isSyncingToken = false;
  String? _lastUploadedToken;
  String? _lastUploadedTargetKey;
  Timer? _retryTimer;
  StreamSubscription<String>? _tokenRefreshSub;

  void Function(Map<String, dynamic> data)? onLocalNotificationTapped;

  Future<void> initialize() async {
    if (_initialized) return;

    try {
      if (Firebase.apps.isEmpty) {
        await Firebase.initializeApp(
          options: DefaultFirebaseOptions.currentPlatform,
        );
      }

      FirebaseMessaging.onBackgroundMessage(firebaseMessagingBackgroundHandler);

      await ensureAndroidNotificationChannel();

      if (!kIsWeb && Platform.isAndroid) {
        _androidNotificationChannel.setMethodCallHandler((call) async {
          if (call.method == 'onNotificationTapped' && call.arguments is Map) {
            final data = Map<String, dynamic>.from(call.arguments as Map);
            onLocalNotificationTapped?.call(data);
          }
        });
      }

      _tokenRefreshSub ??=
          FirebaseMessaging.instance.onTokenRefresh.listen((newToken) {
        App.logger.info("FCM token refreshed, syncing with server");
        unawaited(syncTokenToServer(token: newToken, force: true));
      });

      _initialized = true;
    } catch (e) {
      App.logger.severe("Failed to initialize FCM service: $e");
    }
  }

  Future<void> ensureAndroidNotificationChannel() async {
    if (kIsWeb || !Platform.isAndroid) return;
    try {
      await _androidNotificationChannel.invokeMethod('ensureChannel');
    } catch (e) {
      App.logger.warning("Failed to ensure Android notification channel: $e");
    }
  }

  Future<void> requestNotificationPermission() async {
    if (_permissionRequested) return;
    _permissionRequested = true;

    try {
      if (!_initialized) {
        await initialize();
      }
      final settings = await FirebaseMessaging.instance.requestPermission(
        alert: true,
        announcement: false,
        badge: true,
        carPlay: false,
        criticalAlert: false,
        provisional: false,
        sound: true,
      );
      App.logger.info(
          "Notification permission status: ${settings.authorizationStatus}");
    } catch (e) {
      _permissionRequested = false;
      App.logger.warning("Failed to request notification permission: $e");
    }
  }

  Future<String> getDeviceToken({
    Duration timeout = const Duration(seconds: 10),
  }) async {
    App.logger.info("Starts fetching Firebase device token");
    try {
      if (!_initialized) {
        await initialize();
      }
      final token = await FirebaseMessaging.instance
          .getToken()
          .timeout(timeout, onTimeout: () {
        App.logger.warning(
            "FCM getToken timed out after ${timeout.inSeconds}s");
        return null;
      });
      final normalized = token?.trim() ?? "";
      App.logger.info(normalized.isNotEmpty
          ? "Finished fetching Firebase device token"
          : "Firebase device token is empty");
      return normalized;
    } catch (e) {
      App.logger.warning("Failed to fetch Firebase device token: $e");
      return "";
    }
  }

  void markTokenSynced(String token) {
    final trimmed = token.trim();
    final targetKey = _currentTargetKey();
    if (trimmed.isEmpty || targetKey == null) return;
    _lastUploadedToken = trimmed;
    _lastUploadedTargetKey = targetKey;
  }

  void clearSyncedState() {
    _retryTimer?.cancel();
    _retryTimer = null;
    _lastUploadedToken = null;
    _lastUploadedTargetKey = null;
  }

  String? _currentTargetKey() {
    final userDb = App.app.userDb;
    final serverUrl = App.app.chatServerM.url;
    if (userDb == null || userDb.loggedIn != 1 || serverUrl.isEmpty) {
      return null;
    }
    return "${App.app.chatServerM.fullUrl}|${userDb.uid}";
  }

  Future<void> syncTokenToServer({
    String? token,
    bool force = false,
    bool allowRetry = true,
  }) async {
    final targetKey = _currentTargetKey();
    if (targetKey == null) return;
    if (_isSyncingToken && !force) return;

    _isSyncingToken = true;
    try {
      final resolvedToken =
          (token != null && token.trim().isNotEmpty)
              ? token.trim()
              : await getDeviceToken();

      if (resolvedToken.isEmpty) {
        if (allowRetry) {
          _scheduleTokenSyncRetry();
        }
        return;
      }

      if (!force &&
          _lastUploadedToken == resolvedToken &&
          _lastUploadedTargetKey == targetKey) {
        return;
      }

      final res = await TokenApi().updateFcmDeviceToken(resolvedToken);
      if (res.statusCode == 200) {
        _retryTimer?.cancel();
        _retryTimer = null;
        _lastUploadedToken = resolvedToken;
        _lastUploadedTargetKey = targetKey;
        App.logger.info("Synced FCM device token with server");
      } else {
        App.logger.warning(
            "Failed to sync FCM device token, status: ${res.statusCode}");
        if (allowRetry) {
          _scheduleTokenSyncRetry();
        }
      }
    } catch (e) {
      App.logger.warning("Error syncing FCM device token: $e");
      if (allowRetry) {
        _scheduleTokenSyncRetry();
      }
    } finally {
      _isSyncingToken = false;
    }
  }

  void _scheduleTokenSyncRetry() {
    _retryTimer?.cancel();
    _retryTimer = Timer(const Duration(seconds: 15), () {
      unawaited(syncTokenToServer(allowRetry: false));
    });
  }

  Future<Map<String, dynamic>?> getInitialLocalNotification() async {
    if (kIsWeb || !Platform.isAndroid) return null;
    try {
      final result = await _androidNotificationChannel
          .invokeMethod<Map<dynamic, dynamic>>('getInitialLocalNotification');
      if (result == null) return null;
      return Map<String, dynamic>.from(result);
    } catch (e) {
      App.logger.warning("Failed to get initial local notification: $e");
      return null;
    }
  }

  Future<void> handleForegroundMessage(
    RemoteMessage message,
    AppLifecycleState? lifecycleState,
  ) async {
    if (kDebugMode) {
      print("FCM foreground message received: ${message.data}");
    }

    if (kIsWeb || !Platform.isAndroid) return;

    final title = message.notification?.title ?? "";
    final body = message.notification?.body ?? "";
    if (title.isEmpty && body.isEmpty) {
      return;
    }

    bool isInteractive = true;
    bool isLocked = false;
    try {
      isInteractive = await _androidNotificationChannel
              .invokeMethod<bool>('isDeviceInteractive') ??
          true;
      isLocked = await _androidNotificationChannel
              .invokeMethod<bool>('isDeviceLocked') ??
          false;
    } catch (e) {
      App.logger.warning("Failed to query Android screen/lock state: $e");
    }

    final notificationServerId = message.data['vocechat_server_id']?.toString();
    final currentServerId = App.app.userDb?.dbName.split("_").first;
    final isDifferentServer = notificationServerId != null &&
        notificationServerId.isNotEmpty &&
        currentServerId != null &&
        currentServerId.isNotEmpty &&
        notificationServerId != currentServerId;

    final appNotActive =
        lifecycleState != null && lifecycleState != AppLifecycleState.resumed;

    // Show a high-priority lock-screen-visible notification whenever the screen
    // is off/locked (including during Android's auto-lock grace period), the app
    // is not actively resumed, or the push belongs to another server account.
    if (!isInteractive || isLocked || appNotActive || isDifferentServer) {
      final data = <String, String>{};
      message.data.forEach((key, value) {
        if (value != null) {
          data[key] = value.toString();
        }
      });

      try {
        await _androidNotificationChannel.invokeMethod('showNotification', {
          'title': title.isNotEmpty ? title : 'VoceChat',
          'body': body,
          'data': data,
        });
      } catch (e) {
        App.logger.warning("Failed to display Android local notification: $e");
      }
    }
  }
}
