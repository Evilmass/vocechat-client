import 'dart:io';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:vocechat_client/api/lib/group_api.dart';
import 'package:vocechat_client/api/lib/user_api.dart';
import 'package:vocechat_client/app.dart';
import 'package:vocechat_client/dao/init_dao/chat_msg.dart';
import 'package:vocechat_client/dao/init_dao/group_info.dart';
import 'package:vocechat_client/dao/init_dao/user_info.dart';
import 'package:vocechat_client/dao/init_dao/user_settings.dart';
import 'package:vocechat_client/globals.dart' as globals;
import 'package:vocechat_client/models/local_kits.dart';
import 'package:vocechat_client/models/ui_models/msg_tile_data.dart';
import 'package:vocechat_client/services/file_handler.dart';
import 'package:vocechat_client/services/file_handler/audio_file_handler.dart';
import 'package:vocechat_client/services/file_handler/user_avatar_handler.dart';
import 'package:vocechat_client/services/task_queue.dart';
import 'package:vocechat_client/services/voce_chat_service.dart';
import 'package:vocechat_client/ui/chats/chat/voce_msg_tile/voce_msg_tile.dart';

class ChatPageController {
  // What do we need?

  // 1. A list of messages
  // 2. A map of message sender's info (UserInfoM), which acts like a cache
  //    - Do we need ValueNotifiers for that?
  // 3. A map of message sender's avatar (File), which acts like a cache

  // Constructors
  ChatPageController.user(
      {required ValueNotifier<UserInfoM> this.userInfoMNotifier})
      : groupInfoMNotifier = null {
    handleSubscriptions();
  }

  ChatPageController.channel(
      {required ValueNotifier<GroupInfoM> this.groupInfoMNotifier})
      : userInfoMNotifier = null {
    handleSubscriptions();
  }

  // Message data
  final Set<String> _localMidSet = {};
  final Map<int, File> _avatarMap = {};
  List<MsgTileData> tileDataList = [];
  final Map<int, UserInfoM> _userInfoMap = {};

  // Properties and meta data
  ValueNotifier<UserInfoM>? userInfoMNotifier;
  ValueNotifier<GroupInfoM>? groupInfoMNotifier;

  // UI variables
  ValueNotifier<bool> isLoadingNotifier = ValueNotifier(false);
  final Set<ScrollToBottomCallback> _scrollToBottomListeners = {};
  ValueNotifier<bool> isLoadingHistory = ValueNotifier(false);
  ValueNotifier<bool> isRefreshingNotifier = ValueNotifier(false);
  // ValueNotifier<ContactStatus> contactStatusNotifier =
  //     ValueNotifier(ContactStatus.none);

  bool _isDisposed = false;

  // Instances of tools
  final ChatMsgDao _chatMsgDao = ChatMsgDao();
  final taskQueue = TaskQueue();

  // Instances of list variables
  final GlobalKey<AnimatedListState> listKey = GlobalKey<AnimatedListState>();

  final PageMeta _pageMeta = PageMeta()
    ..pageSize = defaultPageSize
    ..pageNumber = 0;

  static const int _historyBatchLimit = 25;
  static const int _maxServerHistoryRequestsPerLoad = 10;

  bool _localEnds = false;
  bool _serverHasMore = true;
  bool _serverBeforeMidInitialized = false;
  int? _serverBeforeMid;

  bool get isChannel => groupInfoMNotifier != null && userInfoMNotifier == null;
  bool get isUser => groupInfoMNotifier == null && userInfoMNotifier != null;

  Future<bool> get reachesEnd async {
    if (isLoadingHistory.value) return true;
    return _localEnds && !_serverHasMore;
  }

  int get count => tileDataList.length;

  void handleSubscriptions() {
    App.app.chatService.subscribeMsg(onMessage);
    App.app.chatService.subscribeUsers(onUser);
    App.app.chatService.subscribeMidDelete(onDeleteWithMid);
    App.app.chatService.subscribeLmidDelete(onDeleteWithLocalMid);
    App.app.chatService.subscribeReady(onReady);
  }

  void handleUnsubscriptions() {
    App.app.chatService.unsubscribeMsg(onMessage);
    App.app.chatService.unsubscribeUsers(onUser);
    App.app.chatService.unsubscribeMidDelete(onDeleteWithMid);
    App.app.chatService.unsubscribeLmidDelete(onDeleteWithLocalMid);
    App.app.chatService.unsubscribeReady(onReady);
  }

  /// Must be called after chat page is dismissed.
  void dispose() {
    _isDisposed = true;
    handleUnsubscriptions();
    _scrollToBottomListeners.clear();
    tileDataList.clear();
    _localMidSet.clear();
    _userInfoMap.clear();
    _avatarMap.clear();
  }

  void notifyScrollToBottomListeners({bool jump = false}) {
    for (final listener in List<ScrollToBottomCallback>.from(
        _scrollToBottomListeners)) {
      listener(jump: jump);
    }
  }

  void addScrollToBottomListener(ScrollToBottomCallback listener) {
    _scrollToBottomListeners.add(listener);
  }

  void removeScrollToBottomListener(ScrollToBottomCallback listener) {
    _scrollToBottomListeners.remove(listener);
  }

  /// Prepare the data for the chat page.
  ///
  /// Includes first page of messages and the user info map.
  /// Should be called before the chat page is built, then pass into the chat page.
  Future<void> prepare() async {
    await loadHistory(enableServerHistory: false);
  }

  Future<void> updateReadIndex(int mid) async {
    if (mid <= 0) return;

    if (isChannel) {
      final gid = groupInfoMNotifier!.value.gid;
      App.app.chatService.addGroupReadIndex(mid, gid);

      await UserSettingsDao()
          .updateGroupSettings(gid, readIndex: mid)
          .then((value) {
        if (value != null) {
          globals.userSettings.value = value;
        }
      });
    } else if (isUser) {
      final uid = userInfoMNotifier!.value.uid;
      App.app.chatService.addUserReadIndex(mid, uid);

      await UserSettingsDao()
          .updateDmSettings(uid, readIndex: mid)
          .then((value) {
        if (value != null) {
          globals.userSettings.value = value;
        }
      });
    } else {
      throw Exception('Neither channel nor user');
    }
  }

  /// Filter expired and deleted(only in server history) messages, prepare and
  /// insert valid messages into the list.
  /// Only do data-level operations, will not update UI list.
  ///
  /// Remove expired messages. For duplicated messages, substitude old with the
  /// new one. Can be only used in [prepare] due to message ordering.
  Future<List<ChatMsgM>> removeExpiredMsgs(List<ChatMsgM> msgList) async {
    final msgListCopy = List<ChatMsgM>.from(msgList);

    for (ChatMsgM chatMsgM in msgListCopy) {
      if ((await checkAndDeleteExpiredMsg(chatMsgM)) != null) {
        // not null == expired == should be removed from list.
        msgList.remove(chatMsgM);
      } else {
        // Do nothing. Do massive insert after [loadHistory] finishes.
      }
    }

    return msgList;
  }

  /// Check if the message expires. If so, delete it from db.
  ///
  /// Return the message to be deleted. If the message is valid, return null.
  Future<ChatMsgM?> checkAndDeleteExpiredMsg(ChatMsgM chatMsgM) async {
    if (await chatMsgM.expiredOrNeedsDeleting) {
      await _chatMsgDao.deleteMsgByLocalMid(chatMsgM);
      FileHandler.singleton.deleteWithChatMsgM(chatMsgM);
      AudioFileHandler().deleteWithChatMsgM(chatMsgM);
      return chatMsgM;
    } else {
      return null;
    }
  }

  /// Prepare the single [ChatMsgM] data.
  ///
  /// It calls [MsgTileData.primaryPrepare] to prepare the [tileData] with local
  /// db data.
  Future<MsgTileData> prepareTileData(ChatMsgM chatMsgM) async {
    UserInfoM? userInfoM;
    final senderUid = chatMsgM.fromUid;
    if (_userInfoMap.containsKey(senderUid)) {
      userInfoM = _userInfoMap[senderUid];
    } else {
      userInfoM = await UserInfoDao().getUserByUid(chatMsgM.fromUid);
      userInfoM ??= UserInfoM.deleted();

      _userInfoMap.addAll({senderUid: userInfoM});
    }

    File? avatarFile;
    if (_avatarMap.containsKey(userInfoM!.uid)) {
      avatarFile = _avatarMap[userInfoM.uid];
    } else {
      bool enableServerFetch = userInfoM.userInfo.avatarUpdatedAt > 0;
      avatarFile = await UserAvatarHandler()
          .readOrFetch(userInfoM, enableServerFetch: enableServerFetch);
      if (avatarFile != null) {
        _avatarMap.addAll({userInfoM.uid: avatarFile});
      }
    }

    final tileData = MsgTileData(
        chatMsgM: chatMsgM, userInfoM: userInfoM, avatarFile: avatarFile);

    await tileData.primaryPrepare();

    return tileData;
  }

  Future<void> loadHistory({bool enableServerHistory = true}) async {
    if (_isDisposed || isLoadingHistory.value) return;

    App.logger.info("Loading history");

    isLoadingHistory.value = true;
    final wasEmpty = tileDataList.isEmpty;

    try {
      final msgList = <ChatMsgM>[];

      // Recursively load local messages first, then recursively load server
      // messages, until [msgList.length] reaches [defaultPageSize].
      if (!_localEnds) {
        await _recursivelyLoadHistory(msgList);
        if (!_pageMeta.hasNextPage) {
          _localEnds = true;
        }
      }

      // Load older messages from server for both channels and DMs once local
      // history has been exhausted.
      if ((isChannel || isUser) &&
          enableServerHistory &&
          _serverHasMore &&
          msgList.length < defaultPageSize &&
          _localEnds) {
        await _loadServerHistory(msgList);
      }

      if (_isDisposed) return;

      msgList.sort(_compareNewestFirst);

      if (msgList.isNotEmpty) {
        final midList = msgList.map((e) => e.mid).toList();
        final maxMid = midList.reduce(max);
        await updateReadIndex(maxMid);
      }

      for (var msg in msgList) {
        if (_isDisposed) return;
        final tileData = await prepareTileData(msg);
        if (_isDisposed) return;
        final msgLocalMid = tileData.chatMsgMNotifier.value.localMid;
        final msgMid = tileData.chatMsgMNotifier.value.mid;

        final existingIndex = tileDataList.indexWhere((element) =>
            element.chatMsgMNotifier.value.localMid == msgLocalMid ||
            (msgMid > 0 && element.chatMsgMNotifier.value.mid == msgMid));

        if (_localMidSet.contains(msgLocalMid) || existingIndex >= 0) {
          if (existingIndex >= 0) {
            tileDataList[existingIndex] = tileData;
          }
        } else {
          await insert(
              findInsertIndex(tileData.chatMsgMNotifier.value), tileData,
              scroll: false);
        }
      }

      if (wasEmpty && tileDataList.isNotEmpty && !_isDisposed) {
        notifyScrollToBottomListeners(jump: true);
      }

      App.logger.info("History message loaded, length: ${msgList.length}");
    } catch (e) {
      App.logger.severe(e);
    } finally {
      isLoadingHistory.value = false;
    }
  }

  /// Refresh the latest messages for the active channel/DM and jump back to
  /// the newest message.
  Future<void> refreshToLatest(
      {bool clearAll = false, bool fetchServerLatest = false}) async {
    if (_isDisposed || isRefreshingNotifier.value) return;

    isRefreshingNotifier.value = true;

    try {
      if (clearAll) {
        for (int i = tileDataList.length - 1; i >= 0; i--) {
          final removedItem = tileDataList.removeAt(i);
          listKey.currentState?.removeItem(
            i,
            (context, animation) =>
                _buildRemovedItem(removedItem, context, animation),
            duration: Duration.zero,
          );
        }
        _localMidSet.clear();
        _pageMeta
          ..pageSize = defaultPageSize
          ..pageNumber = 0
          ..recordCount = -1;
        _localEnds = false;
        _serverHasMore = true;
        _serverBeforeMidInitialized = false;
        _serverBeforeMid = null;

        await loadHistory(enableServerHistory: fetchServerLatest);
        if (!_isDisposed) {
          notifyScrollToBottomListeners(jump: true);
        }
        return;
      }

      if (fetchServerLatest && (isChannel || isUser)) {
        try {
          final res = isChannel
              ? await GroupApi().getHistory(
                  groupInfoMNotifier!.value.gid, null,
                  limit: _historyBatchLimit)
              : await UserApi().getHistory(
                  userInfoMNotifier!.value.uid, null,
                  limit: _historyBatchLimit);
          if (res.statusCode == 200 && res.data is List) {
            await App.app.chatService.handleServerHistory(res.data);
          }
        } catch (e) {
          App.logger.warning("Failed to fetch latest history on refresh: $e");
        }
      }

      if (_isDisposed) return;

      final latestPageMeta = PageMeta()
        ..pageSize = defaultPageSize
        ..pageNumber = 1;
      PageData<ChatMsgM> latestPage;
      if (isChannel) {
        latestPage = await _chatMsgDao.paginateLastByGid(
            latestPageMeta, '', groupInfoMNotifier!.value.gid,
            withReactions: true);
      } else if (isUser) {
        latestPage = await _chatMsgDao.paginateLastByDmUid(
            latestPageMeta, '', userInfoMNotifier!.value.uid,
            withReactions: true);
      } else {
        return;
      }

      final latestMsgs =
          await removeExpiredMsgs(latestPage.records.reversed.toList());
      latestMsgs.sort(_compareNewestFirst);

      if (_isDisposed) return;

      if (latestMsgs.isNotEmpty) {
        final maxMid = latestMsgs.map((e) => e.mid).reduce(max);
        await updateReadIndex(maxMid);
      }

      for (final msg in latestMsgs) {
        if (_isDisposed) return;
        final tileData = await prepareTileData(msg);
        if (_isDisposed) return;
        await insert(findInsertIndex(msg), tileData, scroll: false);
      }

      if (!_isDisposed) {
        notifyScrollToBottomListeners(jump: true);
      }
    } catch (e) {
      App.logger.severe("Failed to refresh chat to latest: $e");
    } finally {
      isRefreshingNotifier.value = false;
    }
  }

  Future<void> _recursivelyLoadHistory(List<ChatMsgM> msgList) async {
    PageData<ChatMsgM> pageData;
    if (isChannel) {
      pageData = await ChatMsgDao().paginateLastByGid(
          _pageMeta..pageNumber += 1, '', groupInfoMNotifier!.value.gid,
          withReactions: true);
    } else if (isUser) {
      pageData = await ChatMsgDao().paginateLastByDmUid(
          _pageMeta..pageNumber += 1, '', userInfoMNotifier!.value.uid,
          withReactions: true);
    } else {
      throw Exception('Neither channel nor user');
    }

    msgList.addAll(await removeExpiredMsgs(pageData.records.reversed.toList()));

    if (msgList.length < _pageMeta.pageSize && _pageMeta.hasNextPage) {
      _pageMeta.pageNumber -= 1;
      await _recursivelyLoadHistory(msgList);
    }
  }

  Future<void> _loadServerHistory(List<ChatMsgM> msgList) async {
    if (!_serverBeforeMidInitialized) {
      if (isChannel) {
        _serverBeforeMid =
            await _chatMsgDao.getChannelMinMid(groupInfoMNotifier!.value.gid);
      } else if (isUser) {
        _serverBeforeMid =
            await _chatMsgDao.getDmMinMid(userInfoMNotifier!.value.uid);
      }
      _serverBeforeMidInitialized = true;
    }

    await _recursivelyLoadServerHistory(msgList, 0);
  }

  Future<void> _recursivelyLoadServerHistory(
      List<ChatMsgM> msgList, int requestCount) async {
    if (!_serverHasMore || requestCount >= _maxServerHistoryRequestsPerLoad) {
      return;
    }

    final res = isChannel
        ? await GroupApi().getHistory(
            groupInfoMNotifier!.value.gid, _serverBeforeMid,
            limit: _historyBatchLimit)
        : await UserApi().getHistory(
            userInfoMNotifier!.value.uid, _serverBeforeMid,
            limit: _historyBatchLimit);

    if (res.statusCode != 200 || res.data is! List) return;

    final rawList = res.data as List<dynamic>;
    if (rawList.isEmpty) {
      _serverHasMore = false;
      return;
    }

    int? batchMinMid;
    for (final item in rawList) {
      if (item is Map && item['mid'] is int) {
        final mid = item['mid'] as int;
        if (mid >= 0) {
          batchMinMid = batchMinMid == null ? mid : min(batchMinMid, mid);
        }
      }
    }

    // Advance the pagination cursor using raw server mids so reaction-only or
    // deleted-message batches never stall pagination or loop on the same mid.
    if (batchMinMid == null ||
        (_serverBeforeMid != null && batchMinMid >= _serverBeforeMid!)) {
      _serverHasMore = false;
      return;
    }
    _serverBeforeMid = batchMinMid;

    if (rawList.length < _historyBatchLimit) {
      _serverHasMore = false;
    }

    final msgs = await App.app.chatService.handleServerHistory(rawList);
    msgList.addAll(await removeExpiredMsgs(msgs));

    if (msgList.length < defaultPageSize && _serverHasMore) {
      await _recursivelyLoadServerHistory(msgList, requestCount + 1);
    }
  }

  /// Insert the [tileData] at [index].
  ///
  /// If the [tileData] is duplicated, update the [tileData] at [index].
  /// Also updates the [_localMidSet], [tileDataList] and [AnimatedList].
  ///
  /// Only called after [prepare] is called, usually when new message arrives.
  Future<void> insert(int index, MsgTileData tileData,
      {bool scroll = true, bool jump = false}) async {
    if (_isDisposed) return;

    // Check if any local messages of type reply has the same localMid as the
    // newly inserted message, if so, update the local reply message.
    for (final localTileData in tileDataList) {
      if (localTileData.chatMsgMNotifier.value.isReplyMsg &&
          localTileData.repliedMsgMNotifier.value?.localMid ==
              tileData.chatMsgMNotifier.value.localMid) {
        localTileData.repliedMsgMNotifier.value =
            tileData.chatMsgMNotifier.value;
      }
    }

    final msgLocalMid = tileData.chatMsgMNotifier.value.localMid;
    final msgMid = tileData.chatMsgMNotifier.value.mid;
    final existingIndex = tileDataList.indexWhere((element) =>
        element.chatMsgMNotifier.value.localMid == msgLocalMid ||
        (msgMid > 0 && element.chatMsgMNotifier.value.mid == msgMid));

    if (_localMidSet.contains(msgLocalMid) || existingIndex >= 0) {
      // duplicated
      if (existingIndex >= 0) {
        _localMidSet.add(msgLocalMid);
        await checkAndUpdateTileData(existingIndex, tileData);
      }
    } else {
      final safeIndex = index.clamp(0, tileDataList.length);
      _localMidSet.add(msgLocalMid);
      tileDataList.insert(safeIndex, tileData);
      listKey.currentState?.insertItem(safeIndex);

      if (scroll && !_isDisposed) {
        notifyScrollToBottomListeners(jump: jump);
      }
    }
  }

  /// Remove the [tileData] at [index].
  ///
  /// Also updates the [_localMidSet]. [AnimatedList] will also be updated.
  void removeAt(int index) {
    final removedItem = tileDataList.removeAt(index);
    listKey.currentState?.removeItem(
        index,
        (context, animation) =>
            _buildRemovedItem(removedItem, context, animation));
  }

  Future<void> checkAndUpdateTileData(
      int index, MsgTileData newTileData) async {
    tileDataList[index].chatMsgMNotifier.value =
        newTileData.chatMsgMNotifier.value;
    tileDataList[index].userInfoM = newTileData.userInfoM;

    await tileDataList[index].primaryPrepare();
  }

  Widget _buildRemovedItem(
      MsgTileData item, BuildContext context, Animation<double> animation) {
    return VoceMsgTile(tileData: item, sizeFactor: animation);
  }

  // -- Subscriptions

  /// Handles all [chatMsgM] from [ChatService] via [onMessage] function.
  ///
  /// Includes all messages except *delete* type of *reaction* messages.
  Future<void> onMessage(ChatMsgM chatMsgM, bool afterReady,
      {bool? snippetOnly}) async {
    if (_isDisposed || (snippetOnly ?? false)) return;

    if (isChannel && chatMsgM.gid == groupInfoMNotifier!.value.gid ||
        isUser && chatMsgM.dmUid == userInfoMNotifier!.value.uid) {
      final tileData = await prepareTileData(chatMsgM);
      if (_isDisposed) return;
      taskQueue.add(() async {
        await insert(findInsertIndex(chatMsgM), tileData);
      });

      await updateReadIndex(chatMsgM.mid);
    }
  }

  Future<void> onReady({bool clearAll = false}) async {
    await refreshToLatest(clearAll: clearAll, fetchServerLatest: false);
  }

  Future<void> onUser(
      UserInfoM userInfoM, EventActions action, bool afterReady) async {
    switch (action) {
      case EventActions.create:
      case EventActions.update:
        _userInfoMap.addAll({userInfoM.uid: userInfoM});

        for (var each in tileDataList) {
          if (each.chatMsgMNotifier.value.fromUid == userInfoM.uid) {
            if (each.userInfoM.userInfo.avatarUpdatedAt <
                userInfoM.userInfo.avatarUpdatedAt) {
              each.avatarFile =
                  await UserAvatarHandler().readOrFetch(userInfoM);
              _avatarMap.addAll({userInfoM.uid: each.avatarFile!});
            }
            each.userInfoM = userInfoM;
          }
        }
        break;
      case EventActions.delete:
        _userInfoMap.remove(userInfoM.uid);
        for (var each in tileDataList) {
          if (each.chatMsgMNotifier.value.fromUid == userInfoM.uid) {
            each.userInfoM = UserInfoM.deleted();
            _avatarMap.remove(userInfoM.uid);
          }
        }
        break;
      default:
    }
  }

  int _compareNewestFirst(ChatMsgM a, ChatMsgM b) {
    final timeCompare = b.createdAt.compareTo(a.createdAt);
    if (timeCompare != 0) return timeCompare;
    return b.mid.compareTo(a.mid);
  }

  int findInsertIndex(ChatMsgM chatMsgM) {
    int index = 0;
    for (final tileData in tileDataList) {
      final existing = tileData.chatMsgMNotifier.value;
      if (_compareNewestFirst(existing, chatMsgM) < 0) {
        index++;
      } else {
        break;
      }
    }
    return index;
  }

  /// Only handles *delete* type of *reaction* messages.
  ///
  /// Any locally initiated deletion actions should not be handled here.
  Future<void> onDeleteWithMid(int targetMid) async {
    // Check if the message deleted is also replied in another message
    for (final localTileData in tileDataList) {
      if (localTileData.chatMsgMNotifier.value.isReplyMsg &&
          localTileData.repliedMsgMNotifier.value?.mid == targetMid) {
        localTileData.repliedMsgMNotifier.value = null;
      }
    }

    final index = tileDataList.indexWhere(
        (element) => element.chatMsgMNotifier.value.mid == targetMid);
    if (index >= 0) {
      removeAt(index);
    }
  }

  Future<void> onDeleteWithLocalMid(String localMid) async {
    for (final localTileData in tileDataList) {
      if (localTileData.chatMsgMNotifier.value.isReplyMsg &&
          localTileData.repliedMsgMNotifier.value?.localMid == localMid) {
        localTileData.repliedMsgMNotifier.value = null;
      }
    }

    final index = tileDataList.indexWhere(
        (element) => element.chatMsgMNotifier.value.localMid == localMid);
    if (index >= 0) {
      removeAt(index);
    }
  }

  void clearMsgsSelection() {
    for (final tileData in tileDataList) {
      tileData.selected.value = false;
    }
  }
}

typedef ScrollToBottomCallback = void Function({bool jump});

typedef RemovedItemBuilder<T> = Widget Function(
    T item, BuildContext context, Animation<double> animation);
