import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';
import '../connector/meshcore_protocol.dart';
import '../connector/raw_packet.dart';
import '../models/rx_log_entry.dart';
import '../review_mode/review_radio.dart';
import 'storage_service.dart';

class BleDebugLogEntry {
  final DateTime timestamp;
  final bool outgoing;
  final String description;
  final Uint8List payload;

  BleDebugLogEntry({
    required this.timestamp,
    required this.outgoing,
    required this.description,
    required this.payload,
  });

  String get hexPreview {
    const maxBytes = 64;
    final bytes = payload.length > maxBytes
        ? payload.sublist(0, maxBytes)
        : payload;
    final hex = bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join(' ');
    return payload.length > maxBytes ? '$hex …' : hex;
  }
}

/// RX log entries, under the name the copy-tracking UI knows them by.
typedef BleRawLogRxEntry = RxLogEntry;

class BleDebugLogService extends ChangeNotifier {
  static const int maxEntries = 500;
  final List<BleDebugLogEntry> _entries = [];
  final List<RxLogEntry> _rawLogRxEntries = [];
  final StorageService? _storage;

  /// Copies heard on this link of each packet still kept, with the newest.
  final Map<String, (int, RxLogEntry)> _copies = {};
  int _link = 0;
  bool _notifyScheduled = false;
  Timer? _persistTimer;

  /// [storage] saves RX log packets so they survive restarts; without it the
  /// log stays in memory only.
  BleDebugLogService([StorageService? storage]) : _storage = storage;

  /// Counts the links to a radio, so heard packets tell which one they came
  /// in on, whatever the clock says.
  int get link => _link;

  /// A new link, or another radio on the same one: packets heard from now
  /// on count their copies afresh.
  void startLink() {
    _link++;
    _copies.clear();
    _notifyListenersSafely();
  }

  List<BleDebugLogEntry> get entries => List.unmodifiable(_entries);
  List<RxLogEntry> get rawLogRxEntries => List.unmodifiable(_rawLogRxEntries);

  /// Restores the saved RX log for the storage's current scope.
  Future<void> loadPersisted() async {
    final storage = _storage;
    if (storage == null) return;
    final saved = await storage.loadRxLog();
    if (saved.isEmpty) return;
    _rawLogRxEntries
      ..clear()
      ..addAll(saved);
    if (_rawLogRxEntries.length > maxEntries) {
      _rawLogRxEntries.removeRange(0, _rawLogRxEntries.length - maxEntries);
    }
    // Copy counting continues over reloaded entries.
    _copies.clear();
    for (final e in _rawLogRxEntries) {
      final hash = e.packetHash;
      if (hash == null) continue;
      final best = _copies[hash];
      if (best == null || e.copy > best.$1) _copies[hash] = (e.copy, e);
    }
    _notifyListenersSafely();
  }

  @override
  void dispose() {
    // Don't drop a save that was already scheduled; let it land.
    final storage = _storage;
    if (_persistTimer != null && storage != null) {
      unawaited(storage.saveRxLog(_rawLogRxEntries));
    }
    _persistTimer?.cancel();
    super.dispose();
  }

  void logFrame(
    Uint8List frame, {
    required bool outgoing,
    String? note,
    int? noiseFloorDbm,
  }) {
    if (frame.isEmpty) return;
    final code = frame[0];
    final description = _describeFrame(code, frame, outgoing, note);
    _entries.add(
      BleDebugLogEntry(
        timestamp: DateTime.now(),
        outgoing: outgoing,
        description: description,
        payload: Uint8List.fromList(frame),
      ),
    );

    if (_entries.length > maxEntries) {
      _entries.removeRange(0, _entries.length - maxEntries);
    }

    if (!outgoing && code == pushCodeLogRxData && frame.length > 3) {
      final payload = Uint8List.fromList(frame.sublist(3));
      final hash = RawPacket.tryParse(payload)?.hash;
      final copy = hash == null ? 1 : (_copies[hash]?.$1 ?? 0) + 1;
      final entry = RxLogEntry(
        timestamp: DateTime.now(),
        payload: payload,
        snr: frame[1].toSigned(8) / 4.0,
        rssi: frame[2].toSigned(8),
        copy: copy,
        link: _link,
        noiseFloorDbm: noiseFloorDbm,
        packetHash: hash,
      );
      _rawLogRxEntries.add(entry);
      if (hash != null) _copies[hash] = (copy, entry);
      if (_rawLogRxEntries.length > maxEntries) {
        final dropped = _rawLogRxEntries.length - maxEntries;
        for (final old in _rawLogRxEntries.take(dropped)) {
          final hash = old.packetHash;
          if (identical(_copies[hash]?.$2, old)) _copies.remove(hash);
        }
        _rawLogRxEntries.removeRange(0, dropped);
      }
      _schedulePersist();
    }

    _notifyListenersSafely();
  }

  Future<void> clear() async {
    _entries.clear();
    _rawLogRxEntries.clear();
    _copies.clear();
    final storage = _storage;
    if (storage != null) await storage.clearRxLog();
    _notifyListenersSafely();
  }

  void _schedulePersist() {
    final storage = _storage;
    if (storage == null) return;
    // Review-mode scope: simulated logins leave nothing behind.
    if (storage.publicKeyHexScope == ReviewRadio.storagePrefix) return;
    _persistTimer?.cancel();
    // Packet bursts share one save; the tail of a burst is written once it
    // settles.
    _persistTimer = Timer(
      const Duration(seconds: 2),
      () => unawaited(storage.saveRxLog(_rawLogRxEntries)),
    );
  }

  void _notifyListenersSafely() {
    final phase = SchedulerBinding.instance.schedulerPhase;
    final canNotifyNow =
        phase == SchedulerPhase.idle ||
        phase == SchedulerPhase.postFrameCallbacks;
    if (canNotifyNow) {
      notifyListeners();
      return;
    }

    if (_notifyScheduled) return;
    _notifyScheduled = true;
    SchedulerBinding.instance.addPostFrameCallback((_) {
      _notifyScheduled = false;
      notifyListeners();
    });
  }

  String _describeFrame(
    int code,
    Uint8List frame,
    bool outgoing,
    String? note,
  ) {
    final label = _codeLabel(code, outgoing: outgoing);
    final prefix = outgoing ? 'TX' : 'RX';
    final extra = _frameDetail(code, frame);
    final noteText = note != null ? ' • $note' : '';
    return '$prefix $label$extra$noteText';
  }

  String _codeLabel(int code, {required bool outgoing}) {
    if (outgoing) {
      return _commandLabel(code) ?? 'CODE_$code';
    }

    final pushLabel = _pushLabel(code);
    if (pushLabel != null) return pushLabel;
    final responseLabel = _responseLabel(code);
    if (responseLabel != null) return responseLabel;
    return 'CODE_$code';
  }

  String? _commandLabel(int code) {
    switch (code) {
      case cmdAppStart:
        return 'CMD_APP_START';
      case cmdSendTxtMsg:
        return 'CMD_SEND_TXT_MSG';
      case cmdSendChannelTxtMsg:
        return 'CMD_SEND_CHANNEL_TXT_MSG';
      case cmdGetContacts:
        return 'CMD_GET_CONTACTS';
      case cmdGetDeviceTime:
        return 'CMD_GET_DEVICE_TIME';
      case cmdSetDeviceTime:
        return 'CMD_SET_DEVICE_TIME';
      case cmdSendSelfAdvert:
        return 'CMD_SEND_SELF_ADVERT';
      case cmdSetAdvertName:
        return 'CMD_SET_ADVERT_NAME';
      case cmdAddUpdateContact:
        return 'CMD_ADD_UPDATE_CONTACT';
      case cmdSyncNextMessage:
        return 'CMD_SYNC_NEXT_MESSAGE';
      case cmdSetRadioParams:
        return 'CMD_SET_RADIO_PARAMS';
      case cmdSetRadioTxPower:
        return 'CMD_SET_RADIO_TX_POWER';
      case cmdResetPath:
        return 'CMD_RESET_PATH';
      case cmdRemoveContact:
        return 'CMD_REMOVE_CONTACT';
      case cmdReboot:
        return 'CMD_REBOOT';
      case cmdGetBattAndStorage:
        return 'CMD_GET_BATT_AND_STORAGE';
      case cmdSendLogin:
        return 'CMD_SEND_LOGIN';
      case cmdGetChannel:
        return 'CMD_GET_CHANNEL';
      case cmdSetChannel:
        return 'CMD_SET_CHANNEL';
      case cmdSetCustomVar:
        return 'CMD_SET_CUSTOM_VAR';
      case cmdSendTracePath:
        return 'CMD_SEND_TRACE_PATH';
      case cmdSetFloodScope:
        return 'CMD_SET_FLOOD_SCOPE';
      default:
        return null;
    }
  }

  String? _responseLabel(int code) {
    switch (code) {
      case respCodeOk:
        return 'RESP_CODE_OK';
      case respCodeErr:
        return 'RESP_CODE_ERR';
      case respCodeContactsStart:
        return 'RESP_CODE_CONTACTS_START';
      case respCodeContact:
        return 'RESP_CODE_CONTACT';
      case respCodeEndOfContacts:
        return 'RESP_CODE_END_OF_CONTACTS';
      case respCodeSelfInfo:
        return 'RESP_CODE_SELF_INFO';
      case respCodeSent:
        return 'RESP_CODE_SENT';
      case respCodeContactMsgRecv:
        return 'RESP_CODE_CONTACT_MSG_RECV';
      case respCodeChannelMsgRecv:
        return 'RESP_CODE_CHANNEL_MSG_RECV';
      case respCodeCurrTime:
        return 'RESP_CODE_CURR_TIME';
      case respCodeNoMoreMessages:
        return 'RESP_CODE_NO_MORE_MESSAGES';
      case respCodeBattAndStorage:
        return 'RESP_CODE_BATT_AND_STORAGE';
      case respCodeContactMsgRecvV3:
        return 'RESP_CODE_CONTACT_MSG_RECV_V3';
      case respCodeChannelMsgRecvV3:
        return 'RESP_CODE_CHANNEL_MSG_RECV_V3';
      case respCodeChannelInfo:
        return 'RESP_CODE_CHANNEL_INFO';
      case respCodeAutoAddConfig:
        return 'RESP_CODE_AUTO_ADD_CONFIG';
      case pushCodeTraceData:
        return 'PUSH_CODE_TRACE_DATA';
      default:
        return null;
    }
  }

  String? _pushLabel(int code) {
    switch (code) {
      case pushCodeAdvert:
        return 'PUSH_CODE_ADVERT';
      case pushCodePathUpdated:
        return 'PUSH_CODE_PATH_UPDATED';
      case pushCodeSendConfirmed:
        return 'PUSH_CODE_SEND_CONFIRMED';
      case pushCodeMsgWaiting:
        return 'PUSH_CODE_MSG_WAITING';
      case pushCodeLoginSuccess:
        return 'PUSH_CODE_LOGIN_SUCCESS';
      case pushCodeLoginFail:
        return 'PUSH_CODE_LOGIN_FAIL';
      case pushCodeLogRxData:
        return 'PUSH_CODE_LOG_RX_DATA';
      case pushCodeNewAdvert:
        return 'PUSH_CODE_NEW_ADVERT';
      default:
        return null;
    }
  }

  String _frameDetail(int code, Uint8List frame) {
    switch (code) {
      case respCodeSent:
        if (frame.length >= 10) {
          final timeoutMs = readUint32LE(frame, 6);
          return ' • timeout=${timeoutMs}ms';
        }
        return '';
      case pushCodeSendConfirmed:
        if (frame.length >= 9) {
          final tripMs = readUint32LE(frame, 5);
          return ' • trip=${tripMs}ms';
        }
        return '';
      case pushCodeLoginSuccess:
        return ' • login ok';
      case pushCodeLoginFail:
        return ' • login fail';
      case respCodeBattAndStorage:
        if (frame.length >= 3) {
          final mv = readUint16LE(frame, 1);
          return ' • ${mv}mV';
        }
        return '';
      default:
        return '';
    }
  }
}
