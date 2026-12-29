import 'dart:typed_data';

import '../connector/meshcore_protocol.dart';
import '../helpers/reaction_helper.dart';
import '../helpers/smaz.dart';
import '../helpers/smaz2.dart';
import 'channel_message.dart' show ChannelMessage;
import 'message_compression_type.dart';
import 'message_reply.dart';
import 'translation_support.dart';

enum MessageStatus { pending, sent, delivered, failed }

/// How far a sender timestamp may run ahead of the local receive time before
/// the UI flags it as a wrong clock.
const Duration futureTimestampTolerance = Duration(minutes: 5);

/// Receive time for a persisted message JSON record. Records written before
/// `receivedAt` existed fall back to the sender timestamp, capped at now so a
/// stored future-dated message stops sorting below everything received later.
DateTime legacyAwareReceivedAt(Map<String, dynamic> json) {
  final stored = json['receivedAt'];
  if (stored is int) return DateTime.fromMillisecondsSinceEpoch(stored);
  final timestamp = DateTime.fromMillisecondsSinceEpoch(
    json['timestamp'] as int,
  );
  final now = DateTime.now();
  return timestamp.isAfter(now) ? now : timestamp;
}

class Message {
  static const Object _unset = Object();

  final Uint8List senderKey; // For outgoing msgs, gets used as recipientKey

  /// The text as sent or received. A reply keeps its `@[name] ` prefix here:
  /// ACK hashes, retries and resends need exactly the sent text. Show
  /// [bodyText] instead.
  final String text;

  /// Set when this message quotes another one.
  final MessageReply? replyTo;
  final DateTime timestamp;

  /// Local clock time when this message was added (received or sent). Feeds
  /// are ordered by it so a sender clock running ahead cannot pin a message
  /// to the bottom; [timestamp] stays the sender's identity time.
  final DateTime receivedAt;

  /// True when the app received this message while connected to the radio, so
  /// [receivedAt] is the real arrival time and [displayTime] uses it. Backlog
  /// messages synced from the offline queue keep their packet timestamp.
  final bool receivedLive;
  final bool isOutgoing;
  final bool isBookmarked;
  final bool isCli;
  final bool isSmazCompressed;
  final MessageCompressionType compressionType;
  final MessageStatus status;
  final String? originalText;
  final String? translatedText;
  final String? translatedLanguageCode;
  final MessageTranslationStatus translationStatus;
  final String? translationModelId;

  // NEW: Retry logic fields
  final String messageId;
  final int retryCount;
  final int? estimatedTimeoutMs;
  final int? expectedAckHash;
  final DateTime? sentAt;
  final DateTime? deliveredAt;
  final int? tripTimeMs;
  final int? pathLength;
  final int? pathHashWidth;
  final Uint8List pathBytes;

  /// Times a repeater echo of this outgoing packet came back through the
  /// mesh (from the raw RX log). >0 proves the packet was repeated.
  final int repeatCount;

  /// SNR (dB) our radio measured for this received message, when the firmware
  /// reported it.
  final double? snrDb;

  /// RSSI (dBm) our radio measured for this received message, when reported.
  final int? rssiDbm;

  final Map<String, List<String?>> reactions;
  final Map<String, MessageStatus> reactionStatuses;
  final Uint8List fourByteRoomContactKey;

  Message({
    required this.senderKey,
    required this.text,
    this.replyTo,
    required this.timestamp,
    DateTime? receivedAt,
    this.receivedLive = false,
    required this.isOutgoing,
    this.isBookmarked = false,
    this.isCli = false,
    bool? isSmazCompressed,
    MessageCompressionType? compressionType,
    this.status = MessageStatus.pending,
    String? messageId,
    this.originalText,
    this.translatedText,
    this.translatedLanguageCode,
    this.translationStatus = MessageTranslationStatus.none,
    this.translationModelId,
    this.retryCount = 0,
    this.estimatedTimeoutMs,
    this.expectedAckHash,
    this.sentAt,
    this.deliveredAt,
    this.tripTimeMs,
    this.pathLength,
    this.pathHashWidth,
    Uint8List? pathBytes,
    this.repeatCount = 0,
    this.snrDb,
    this.rssiDbm,
    Uint8List? fourByteRoomContactKey,
    Map<String, List<String?>>? reactions,
    Map<String, MessageStatus>? reactionStatuses,
  }) : compressionType = resolveMessageCompressionType(
         type: compressionType,
         compressed: isSmazCompressed,
       ),
       isSmazCompressed =
           resolveMessageCompressionType(
             type: compressionType,
             compressed: isSmazCompressed,
           ) !=
           MessageCompressionType.none,
       messageId =
           messageId ??
           '${timestamp.millisecondsSinceEpoch}_${pubKeyToHex(senderKey)}_${text.hashCode}',
       receivedAt = receivedAt ?? timestamp,
       pathBytes = pathBytes ?? Uint8List(0),
       fourByteRoomContactKey = fourByteRoomContactKey ?? Uint8List(0),
       reactions = reactions ?? {},
       reactionStatuses = reactionStatuses ?? {};

  /// [text] without the reply prefix, which the quote stands for.
  late final String bodyText = _withoutReplyPrefix();

  String _withoutReplyPrefix() {
    final reply = replyTo;
    if (reply == null) return text;
    // The exact prefix first: a name may itself contain brackets.
    if (text.startsWith(reply.wirePrefix)) {
      return text.substring(reply.wirePrefix.length);
    }
    return ChannelMessage.parseReplyMention(text)?.actualMessage ?? text;
  }

  String get senderKeyHex => pubKeyToHex(senderKey);

  /// True when the UI should label this message with [receivedAt]: an
  /// incoming message that arrived while the app was connected.
  bool get showsReceiveTime => !isOutgoing && receivedLive;

  /// Time the UI labels this message with: the real arrival time for live
  /// receives, otherwise the sender's packet timestamp.
  DateTime get displayTime => showsReceiveTime ? receivedAt : timestamp;

  /// True when the sender's clock put [timestamp] clearly ahead of the time
  /// this device received the message. Live receives show [receivedAt], so
  /// the packet clock no longer affects what the user reads.
  bool get hasFutureTimestamp =>
      !showsReceiveTime &&
      timestamp.difference(receivedAt) > futureTimestampTolerance;

  Message copyWith({
    String? text,
    MessageStatus? status,
    int? retryCount,
    int? estimatedTimeoutMs,
    int? expectedAckHash,
    DateTime? sentAt,
    DateTime? deliveredAt,
    int? tripTimeMs,
    int? pathLength,
    int? pathHashWidth,
    Uint8List? pathBytes,
    int? repeatCount,
    double? snrDb,
    int? rssiDbm,
    bool? isCli,
    bool? isSmazCompressed,
    MessageCompressionType? compressionType,
    bool? isBookmarked,
    Object? originalText = _unset,
    Object? translatedText = _unset,
    Object? translatedLanguageCode = _unset,
    MessageTranslationStatus? translationStatus,
    Object? translationModelId = _unset,
    Map<String, List<String?>>? reactions,
    Map<String, MessageStatus>? reactionStatuses,
    Uint8List? fourByteRoomContactKey,
    bool? receivedLive,
    MessageReply? replyTo,
  }) {
    return Message(
      senderKey: senderKey,
      text: text ?? this.text,
      replyTo: replyTo ?? this.replyTo,
      timestamp: timestamp,
      receivedAt: receivedAt,
      isOutgoing: isOutgoing,
      isBookmarked: isBookmarked ?? this.isBookmarked,
      isCli: isCli ?? this.isCli,
      compressionType:
          compressionType ??
          (isSmazCompressed != null
              ? (isSmazCompressed == true
                    ? MessageCompressionType.smaz
                    : MessageCompressionType.none)
              : this.compressionType),
      status: status ?? this.status,
      messageId: messageId,
      originalText: originalText == _unset
          ? this.originalText
          : originalText as String?,
      translatedText: translatedText == _unset
          ? this.translatedText
          : translatedText as String?,
      translatedLanguageCode: translatedLanguageCode == _unset
          ? this.translatedLanguageCode
          : translatedLanguageCode as String?,
      translationStatus: translationStatus ?? this.translationStatus,
      translationModelId: translationModelId == _unset
          ? this.translationModelId
          : translationModelId as String?,
      retryCount: retryCount ?? this.retryCount,
      estimatedTimeoutMs: estimatedTimeoutMs ?? this.estimatedTimeoutMs,
      expectedAckHash: expectedAckHash ?? this.expectedAckHash,
      sentAt: sentAt ?? this.sentAt,
      deliveredAt: deliveredAt ?? this.deliveredAt,
      tripTimeMs: tripTimeMs ?? this.tripTimeMs,
      pathLength: pathLength ?? this.pathLength,
      pathHashWidth: pathHashWidth ?? this.pathHashWidth,
      pathBytes: pathBytes ?? this.pathBytes,
      repeatCount: repeatCount ?? this.repeatCount,
      snrDb: snrDb ?? this.snrDb,
      rssiDbm: rssiDbm ?? this.rssiDbm,
      reactions: reactions ?? this.reactions,
      reactionStatuses: reactionStatuses ?? this.reactionStatuses,
      fourByteRoomContactKey:
          fourByteRoomContactKey ?? this.fourByteRoomContactKey,
      receivedLive: receivedLive ?? this.receivedLive,
    );
  }

  static Message? fromFrame(Uint8List frame, Uint8List selfPubKey) {
    if (frame.length < msgTextOffset + 1) return null;
    final reader = BufferReader(frame);
    try {
      final code = reader.readByte();
      if (code != respCodeContactMsgRecv && code != respCodeContactMsgRecvV3) {
        return null;
      }

      final senderKey = reader.readBytes(pubKeySize);
      final timestampRaw = reader.readInt32LE();
      final flags = reader.readByte();
      if ((flags >> 2) != txtTypePlain) {
        return null;
      }
      final rawText = reader.readCString();
      final smazDecoded = Smaz.tryDecodePrefixed(rawText);
      final smaz2Decoded = smazDecoded ?? Smaz2.tryDecodePrefixed(rawText);
      final text = smaz2Decoded ?? rawText;

      return Message(
        senderKey: senderKey,
        text: text,
        timestamp: DateTime.fromMillisecondsSinceEpoch(timestampRaw * 1000),
        receivedAt: DateTime.now(),
        isOutgoing: false,
        isCli: false,
        compressionType: smazDecoded != null
            ? MessageCompressionType.smaz
            : (smaz2Decoded != null
                  ? MessageCompressionType.smaz2
                  : MessageCompressionType.none),
        status: MessageStatus.delivered,
        pathBytes: Uint8List(0),
      );
    } catch (e) {
      return null;
    }
  }

  static Message outgoing(
    Uint8List recipientKey,
    String text, {
    String? originalText,
    String? translatedLanguageCode,
    String? translationModelId,
    int? pathLength,
    Uint8List? pathBytes,
    bool isSmazCompressed = false,
    MessageCompressionType? compressionType,
    MessageReply? replyTo,
  }) {
    return Message(
      senderKey: recipientKey,
      text: text,
      replyTo: replyTo,
      originalText: originalText,
      translatedLanguageCode: translatedLanguageCode,
      translationModelId: translationModelId,
      timestamp: DateTime.now(),
      isOutgoing: true,
      isCli: false,
      isSmazCompressed: isSmazCompressed,
      compressionType: compressionType,
      status: MessageStatus.pending,
      pathLength: pathLength,
      pathBytes: pathBytes,
    );
  }

  static ReactionInfo? parseReaction(String text) {
    return ReactionHelper.parseReaction(text);
  }
}
