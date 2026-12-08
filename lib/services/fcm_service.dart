import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui';

import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:vocechat_client/api/lib/token_api.dart';
import 'package:vocechat_client/app.dart';
import 'package:vocechat_client/app_consts.dart';
import 'package:vocechat_client/dao/init_dao/chat_msg.dart';
import 'package:vocechat_client/dao/init_dao/group_info.dart';
import 'package:vocechat_client/dao/init_dao/properties_models/user_settings/user_settings.dart';
import 'package:vocechat_client/dao/init_dao/user_info.dart';
import 'package:vocechat_client/dao/init_dao/user_settings.dart';
import 'package:vocechat_client/firebase_options.dart';
import 'package:vocechat_client/globals.dart' as globals;
import 'package:vocechat_client/shared_funcs.dart';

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

  bool _localChannelInitialized = false;
  bool _firebaseInitialized = false;
  bool _permissionRequested = false;
  bool _isSyncingToken = false;
  String? _lastUploadedToken;
  String? _lastUploadedTargetKey;
  Timer? _retryTimer;
  StreamSubscription<String>? _tokenRefreshSub;

  AppLifecycleState _lifecycleState = AppLifecycleState.resumed;
  final List<String> _activeChatStack = [];

  void Function(Map<String, dynamic> data)? onLocalNotificationTapped;

  bool get isFirebaseReady => _firebaseInitialized;

  void updateAppLifecycleState(AppLifecycleState state) {
    _lifecycleState = state;
  }

  String? _chatKey({int? uid, int? gid}) {
    if (gid != null && gid >= 0) return "G:$gid";
    if (uid != null && uid >= 0) return "U:$uid";
    return null;
  }

  void enterChat({int? uid, int? gid}) {
    final key = _chatKey(uid: uid, gid: gid);
    if (key == null) return;
    _activeChatStack.add(key);
  }

  void leaveChat({int? uid, int? gid}) {
    final key = _chatKey(uid: uid, gid: gid);
    if (key == null) return;
    final idx = _activeChatStack.lastIndexOf(key);
    if (idx >= 0) {
      _activeChatStack.removeAt(idx);
    }
  }

  void clearActiveChats() {
    _activeChatStack.clear();
  }

  bool isViewingChat({int? uid, int? gid}) {
    final key = _chatKey(uid: uid, gid: gid);
    if (key == null || _activeChatStack.isEmpty) return false;
    return _activeChatStack.last == key;
  }

  Future<void> initialize() async {
    if (!_localChannelInitialized) {
      await ensureAndroidNotificationChannel();

      if (!kIsWeb && Platform.isAndroid) {
        _androidNotificationChannel.setMethodCallHandler((call) async {
          if (call.method == 'onNotificationTapped' && call.arguments is Map) {
            final data = Map<String, dynamic>.from(call.arguments as Map);
            onLocalNotificationTapped?.call(data);
          }
        });
      }
      _localChannelInitialized = true;
    }

    if (_firebaseInitialized) return;

    try {
      if (Firebase.apps.isEmpty) {
        await Firebase.initializeApp(
          options: DefaultFirebaseOptions.currentPlatform,
        );
      }

      FirebaseMessaging.onBackgroundMessage(firebaseMessagingBackgroundHandler);

      _tokenRefreshSub ??=
          FirebaseMessaging.instance.onTokenRefresh.listen((newToken) {
        App.logger.info("FCM token refreshed, syncing with server");
        unawaited(syncTokenToServer(token: newToken, force: true));
      });

      _firebaseInitialized = true;
    } catch (e) {
      App.logger.severe("Failed to initialize Firebase/FCM service: $e");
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

  Future<void> startKeepAliveService() async {
    if (kIsWeb || !Platform.isAndroid) return;
    try {
      await _androidNotificationChannel.invokeMethod('startKeepAliveService');
    } catch (e) {
      App.logger.warning("Failed to start Android keep-alive service: $e");
    }
  }

  Future<void> stopKeepAliveService() async {
    if (kIsWeb || !Platform.isAndroid) return;
    try {
      await _androidNotificationChannel.invokeMethod('stopKeepAliveService');
    } catch (e) {
      App.logger.warning("Failed to stop Android keep-alive service: $e");
    }
  }

  Future<void> requestNotificationPermission() async {
    if (_permissionRequested) return;
    _permissionRequested = true;

    if (!_localChannelInitialized || !_firebaseInitialized) {
      await initialize();
    }

    // Request Android POST_NOTIFICATIONS directly via permission_handler so
    // local SSE notifications work even if Firebase/GMS is unavailable.
    if (!kIsWeb && Platform.isAndroid) {
      try {
        var status = await Permission.notification.status;
        if (!status.isGranted) {
          status = await Permission.notification.request();
        }
        final enabled = await _androidNotificationChannel
                .invokeMethod<bool>('areNotificationsEnabled') ??
            status.isGranted;
        App.logger.info(
            "Android notification permission: $status, enabled: $enabled");
      } catch (e) {
        _permissionRequested = false;
        App.logger.warning("Failed to request Android notification permission: $e");
      }
    }

    if (!_firebaseInitialized) return;

    try {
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
          "Firebase notification permission status: ${settings.authorizationStatus}");
    } catch (e) {
      App.logger.warning("Failed to request Firebase notification permission: $e");
    }
  }

  Future<String> getDeviceToken({
    Duration timeout = const Duration(seconds: 10),
  }) async {
    App.logger.info("Starts fetching Firebase device token");
    try {
      if (!_firebaseInitialized) {
        await initialize();
      }
      if (!_firebaseInitialized) {
        return "";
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

  Future<bool> _isForegroundResumedAndUnlocked(
      [AppLifecycleState? overrideState]) async {
    final state = overrideState ?? _lifecycleState;
    if (state != AppLifecycleState.resumed) {
      return false;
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

    return isInteractive && !isLocked;
  }

  Future<void> _showAndroidLocalNotification({
    required String title,
    required String body,
    required Map<String, String> data,
  }) async {
    if (kIsWeb || !Platform.isAndroid) return;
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

  Future<void> handleForegroundMessage(
    RemoteMessage message, [
    AppLifecycleState? lifecycleState,
  ]) async {
    if (kDebugMode) {
      print("FCM foreground message received: ${message.data}");
    }

    if (kIsWeb || !Platform.isAndroid) return;

    final title = message.notification?.title ?? "";
    final body = message.notification?.body ?? "";
    if (title.isEmpty && body.isEmpty) {
      return;
    }

    final notificationServerId = message.data['vocechat_server_id']?.toString();
    final currentServerId = App.app.userDb?.dbName.split("_").first;
    final isDifferentServer = notificationServerId != null &&
        notificationServerId.isNotEmpty &&
        currentServerId != null &&
        currentServerId.isNotEmpty &&
        notificationServerId != currentServerId;

    final gid = int.tryParse(message.data['vocechat_to_gid']?.toString() ?? "");
    final uid = gid == null
        ? int.tryParse(message.data['vocechat_from_uid']?.toString() ?? "")
        : null;

    final isForegroundUnlocked =
        await _isForegroundResumedAndUnlocked(lifecycleState);
    final viewingSameChat =
        !isDifferentServer && isViewingChat(uid: uid, gid: gid);

    if (isForegroundUnlocked && viewingSameChat) {
      return;
    }

    final data = <String, String>{};
    message.data.forEach((key, value) {
      if (value != null) {
        data[key] = value.toString();
      }
    });

    await _showAndroidLocalNotification(
      title: title,
      body: body,
      data: data,
    );
  }

  Future<void> handleIncomingSseMessagesBatch(List<ChatMsgM> messages) async {
    if (kIsWeb || !Platform.isAndroid || messages.isEmpty) return;

    final selfUid = App.app.userDb?.uid;
    if (selfUid == null || App.app.userDb?.loggedIn != 1) return;

    final eligible = messages
        .where((m) =>
            m.fromUid != selfUid &&
            !m.expired &&
            (m.isNormalMsg || m.isReplyMsg))
        .toList()
      ..sort((a, b) => a.mid.compareTo(b.mid));

    if (eligible.isEmpty) return;

    // Limit burst notifications after a background reconnect while still
    // alerting the user to the latest unread messages.
    final toNotify = eligible.length > 3
        ? eligible.sublist(eligible.length - 3)
        : eligible;

    for (final msg in toNotify) {
      await handleIncomingSseMessage(msg);
    }
  }

  Future<void> handleIncomingSseMessage(ChatMsgM msg) async {
    if (kIsWeb || !Platform.isAndroid) return;

    final userDb = App.app.userDb;
    if (userDb == null || userDb.loggedIn != 1) return;

    final selfUid = userDb.uid;
    if (msg.fromUid == selfUid || msg.expired) return;
    if (!msg.isNormalMsg && !msg.isReplyMsg) return;

    if (await _isMessageMuted(msg, selfUid)) {
      return;
    }

    final isForegroundUnlocked = await _isForegroundResumedAndUnlocked();
    final viewingSameChat = isViewingChat(
      uid: msg.isGroupMsg ? null : msg.dmUid,
      gid: msg.isGroupMsg ? msg.gid : null,
    );

    if (isForegroundUnlocked && viewingSameChat) {
      return;
    }

    final senderInfo = await UserInfoDao().getUserByUid(msg.fromUid);
    final senderName = senderInfo?.userInfo.name.trim().isNotEmpty == true
        ? senderInfo!.userInfo.name.trim()
        : "User ${msg.fromUid}";

    final preview = await _buildMessagePreview(msg);
    if (preview.isEmpty) return;

    late final String title;
    late final String body;
    final data = <String, String>{
      'vocechat_server_id': userDb.dbName.split("_").first,
      'vocechat_from_uid': msg.fromUid.toString(),
    };
    if (msg.mid >= 0) {
      data['vocechat_mid'] = msg.mid.toString();
    }

    if (msg.isGroupMsg) {
      final groupInfo = await GroupInfoDao().getGroupByGid(msg.gid);
      title = groupInfo?.groupInfo.name.trim().isNotEmpty == true
          ? groupInfo!.groupInfo.name.trim()
          : "VoceChat";
      body = "$senderName: $preview";
      data['vocechat_to_gid'] = msg.gid.toString();
    } else {
      title = senderName;
      body = preview;
      data['vocechat_to_uid'] = selfUid.toString();
    }

    await _showAndroidLocalNotification(
      title: title,
      body: body,
      data: data,
    );
  }

  Future<bool> _isMessageMuted(ChatMsgM msg, int selfUid) async {
    UserSettings? settings = globals.userSettings.value;
    if (settings.muteGroups == null && settings.muteUsers == null) {
      settings = await UserSettingsDao().getSettings();
    }
    if (settings == null) return false;

    if (msg.isGroupMsg) {
      if (_mentionsSelf(msg, selfUid)) {
        return false;
      }
      final muteGroups = settings.muteGroups;
      if (muteGroups != null && muteGroups.containsKey(msg.gid)) {
        return _isMuteActive(muteGroups[msg.gid]);
      }
      return false;
    } else {
      final targetUid = msg.dmUid >= 0 ? msg.dmUid : msg.fromUid;
      final muteUsers = settings.muteUsers;
      if (muteUsers != null && muteUsers.containsKey(targetUid)) {
        return _isMuteActive(muteUsers[targetUid]);
      }
      return false;
    }
  }

  bool _isMuteActive(int? expiredAt) {
    if (expiredAt == null) return true;
    if (expiredAt <= 0) return false;
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final expiredAtMs =
        expiredAt < 1000000000000 ? expiredAt * 1000 : expiredAt;
    return expiredAtMs > nowMs;
  }

  bool _mentionsSelf(ChatMsgM msg, int selfUid) {
    try {
      if (msg.detail.isEmpty) return false;
      final detailMap = json.decode(msg.detail);
      if (detailMap is! Map) return false;
      final properties = detailMap['properties'];
      if (properties is! Map) return false;
      final mentions = properties['mentions'];
      if (mentions is! List) return false;
      return mentions
          .any((m) => m == selfUid || m?.toString() == selfUid.toString());
    } catch (_) {
      return false;
    }
  }

  Future<String> _buildMessagePreview(ChatMsgM msg) async {
    final isZh = PlatformDispatcher.instance.locale.languageCode
        .toLowerCase()
        .startsWith('zh');
    final fallbackText = isZh ? '发来一条新消息' : 'You have a new message';

    try {
      if (msg.detail.isEmpty) return fallbackText;
      final detailMap = json.decode(msg.detail);
      if (detailMap is! Map) return fallbackText;

      final contentType = detailMap['content_type']?.toString() ?? '';
      final content = detailMap['content']?.toString() ?? '';
      final properties =
          detailMap['properties'] is Map ? detailMap['properties'] as Map : null;

      switch (contentType) {
        case typeText:
          final parsed = await SharedFuncs.parseMention(content);
          final normalized = parsed.replaceAll(RegExp(r'\s+'), ' ').trim();
          return normalized.isNotEmpty
              ? _truncate(normalized)
              : fallbackText;
        case typeMarkdown:
          final normalized = content.replaceAll(RegExp(r'\s+'), ' ').trim();
          return normalized.isNotEmpty
              ? _truncate(normalized)
              : fallbackText;
        case typeAudio:
          return isZh ? '[语音消息]' : '[Voice message]';
        case typeArchive:
          return isZh ? '[聊天记录]' : '[Forwarded messages]';
        case typeFile:
          final mime =
              properties?['content_type']?.toString().toLowerCase() ?? '';
          final fileName = properties?['name']?.toString().trim() ?? '';
          if (mime.startsWith('image/')) {
            return isZh ? '[图片]' : '[Image]';
          }
          if (mime.startsWith('video/')) {
            return isZh ? '[视频]' : '[Video]';
          }
          if (fileName.isNotEmpty) {
            return _truncate(isZh ? '[文件] $fileName' : '[File] $fileName');
          }
          return isZh ? '[文件]' : '[File]';
        default:
          final normalized = content.replaceAll(RegExp(r'\s+'), ' ').trim();
          return normalized.isNotEmpty
              ? _truncate(normalized)
              : fallbackText;
      }
    } catch (_) {
      return fallbackText;
    }
  }

  String _truncate(String text, {int maxLen = 160}) {
    if (text.length <= maxLen) return text;
    return "${text.substring(0, maxLen - 1)}…";
  }
}
