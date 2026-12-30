import 'dart:convert';
import 'dart:typed_data';

import '../connector/meshcore_protocol.dart';
import '../helpers/reaction_helper.dart';
import '../helpers/smaz.dart';
import '../helpers/smaz2.dart';
import 'message.dart' show futureTimestampTolerance;
import 'message_compression_type.dart';
import 'translation_support.dart';
import '../utils/app_logger.dart';

enum ChannelMessageStatus { pending, sent, failed }

/// Signal our radio reported when it heard one copy of a packet. The final
/// repeater in the path (or the sender when there is none) transmitted the
/// copy we received, so these measurements describe that last leg.
class PathSignal {
  final double? snrDb;
  final int? rssiDbm;

  const PathSignal({this.snrDb, this.rssiDbm});

  bool get isEmpty => snrDb == null && rssiDbm == null;

  /// Compares signal strength: higher SNR wins, then higher RSSI. Missing
  /// measurements rank below present ones.
  int compareTo(PathSignal other) {
    final snr = (snrDb ?? double.negativeInfinity).compareTo(
      other.snrDb ?? double.negativeInfinity,
    );
    if (snr != 0) return snr;
    return (rssiDbm?.toDouble() ?? double.negativeInfinity).compareTo(
      other.rssiDbm?.toDouble() ?? double.negativeInfinity,
    );
  }

  /// The strongest signal in [signals], or null when it is empty.
  static PathSignal? strongest(Iterable<PathSignal> signals) {
    PathSignal? best;
    for (final signal in signals) {
      if (best == null || signal.compareTo(best) > 0) best = signal;
    }
    return best;
  }
}

class Repeat {
  final Uint8List? repeaterKey;
  final String repeaterName;
  final int tripTimeMs;
  final List<Uint8List>? path;

  Repeat({
    this.repeaterKey,
    required this.repeaterName,
    required this.tripTimeMs,
    this.path,
  });

  String? get repeaterKeyHex =>
      repeaterKey != null ? pubKeyToHex(repeaterKey!) : null;
}

class ChannelMessage {
  static const Object _unset = Object();

  final Uint8List? senderKey;
  final String senderName;
  final String text;
  final String? originalText;
  final String? translatedText;
  final String? translatedLanguageCode;
  final MessageTranslationStatus translationStatus;
  final String? translationModelId;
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
  final bool isSmazCompressed;
  final MessageCompressionType compressionType;
  final ChannelMessageStatus status;
  final List<Repeat> repeats;
  final int repeatCount;
  final int? pathLength;
  final int? pathHashWidth;
  final Uint8List pathBytes;
  final List<Uint8List> pathVariants;

  /// SNR (dB) our radio measured for the strongest copy heard. Until repeats
  /// merge it is the copy carried by [pathBytes].
  final double? snrDb;

  /// RSSI (dBm) our radio measured for the strongest copy heard, from the
  /// same copy as [snrDb].
  final int? rssiDbm;

  /// Signals keyed by base64 of each observed path's bytes, so every variant
  /// can show the strongest signal heard for that variant.
  final Map<String, PathSignal> pathSignals;

  final int? channelIndex;
  final String? region;
  final String messageId;
  final String? packetHash;
  final String? replyToMessageId;
  final String? replyToSenderName;
  final String? replyToText;
  final Map<String, List<String?>> reactions;

  /// Set when the message filter hid this message (a FilterReason JSON name).
  final String? filterReason;

  /// Extra context for [filterReason], e.g. the matching rule pattern.
  final String? filterDetail;

  /// How the app got this message: `'mesh'` normally, `'via_backup'` when it
  /// was delivered through the backup companion.
  final String egress;

  /// True when a raw packet with this message's hash was heard on the backup
  /// companion, confirming it reached the wider mesh.
  final bool heardViaBackup;

  /// Heard-source tags for [heardSources] and [pathSources]: which radio
  /// heard a copy. [sourceMain] is the primary radio, [sourceBackup] the
  /// backup companion.
  static const String sourceMain = 'main';
  static const String sourceBackup = 'backup';

  /// Which radios have heard a copy of this message: tags from [sourceMain]
  /// and [sourceBackup]. Empty for messages stored before source tracking.
  final List<String> heardSources;

  /// Heard-source tags per observed path, keyed like [pathSignals].
  final Map<String, List<String>> pathSources;

  ChannelMessage({
    this.senderKey,
    required this.senderName,
    required this.text,
    this.originalText,
    this.translatedText,
    this.translatedLanguageCode,
    this.translationStatus = MessageTranslationStatus.none,
    this.translationModelId,
    required this.timestamp,
    DateTime? receivedAt,
    this.receivedLive = false,
    required this.isOutgoing,
    this.isBookmarked = false,
    bool? isSmazCompressed,
    MessageCompressionType? compressionType,
    this.status = ChannelMessageStatus.pending,
    this.repeats = const [],
    this.repeatCount = 0,
    this.pathLength,
    this.pathHashWidth,
    Uint8List? pathBytes,
    List<Uint8List>? pathVariants,
    this.snrDb,
    this.rssiDbm,
    Map<String, PathSignal>? pathSignals,
    this.channelIndex,
    this.region,
    String? messageId,
    this.packetHash,
    this.replyToMessageId,
    this.replyToSenderName,
    this.replyToText,
    Map<String, List<String?>>? reactions,
    this.filterReason,
    this.filterDetail,
    String? egress,
    bool? heardViaBackup,
    List<String>? heardSources,
    Map<String, List<String>>? pathSources,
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
           '${timestamp.millisecondsSinceEpoch}_${senderName.hashCode}_${text.hashCode}',
       receivedAt = receivedAt ?? timestamp,
       reactions = reactions ?? {},
       pathBytes = pathBytes ?? Uint8List(0),
       pathVariants = _mergePathVariants(
         pathBytes ?? Uint8List(0),
         pathVariants,
       ),
       pathSignals = _withPrimarySignal(
         pathBytes ?? Uint8List(0),
         snrDb,
         rssiDbm,
         pathSignals,
       ),
       egress = egress ?? 'mesh',
       heardViaBackup = heardViaBackup ?? false,
       heardSources = heardSources ?? const [],
       pathSources = pathSources ?? const {};

  bool get isFiltered => filterReason != null;

  bool get viaBackupDelivery => egress == 'via_backup';

  bool get heardByBackupRadio => heardSources.contains(sourceBackup);

  /// The backup radio heard this message and this radio never heard a copy
  /// of its own: the case the chat shows as the emphasized via-backup badge.
  bool get backupOnlyHeard =>
      !isOutgoing && heardByBackupRadio && !heardSources.contains(sourceMain);

  /// Both radios heard a copy of this message: this radio heard its own copy
  /// and the backup companion confirmed it.
  bool get dualHeardViaBackup =>
      heardByBackupRadio && heardSources.contains(sourceMain);

  /// Union of two heard-source tag lists.
  static List<String> mergeSources(List<String> a, List<String> b) {
    final merged = List<String>.of(a);
    for (final source in b) {
      if (!merged.contains(source)) merged.add(source);
    }
    return merged;
  }

  /// Per-key union of two path-source tag maps.
  static Map<String, List<String>> mergePathSources(
    Map<String, List<String>> a,
    Map<String, List<String>> b,
  ) {
    if (a.isEmpty && b.isEmpty) return const {};
    final merged = Map<String, List<String>>.from(a);
    for (final entry in b.entries) {
      merged[entry.key] = mergeSources(
        merged[entry.key] ?? const [],
        entry.value,
      );
    }
    return merged;
  }

  /// Tag this copy as heard on [source]: records it in [heardSources] and
  /// tags the paths it carried in [pathSources].
  ChannelMessage withHeardSource(String source) {
    final sources = heardSources.contains(source)
        ? heardSources
        : [...heardSources, source];
    var tagged = pathSources;
    for (final variant in pathVariants) {
      final key = pathKey(variant);
      final existing = tagged[key];
      if (existing == null) {
        tagged = {
          ...tagged,
          key: [source],
        };
      } else if (!existing.contains(source)) {
        tagged = {
          ...tagged,
          key: [...existing, source],
        };
      }
    }
    if (sources == heardSources && identical(tagged, pathSources)) {
      return this;
    }
    return copyWith(heardSources: sources, pathSources: tagged);
  }

  /// Full wire/sent text, restoring the `@[sender] ` reply prefix when it
  /// was split into [replyToSenderName] on storage.
  String get fullText {
    if (replyToMessageId != null &&
        replyToSenderName != null &&
        replyToSenderName!.isNotEmpty) {
      return '@[$replyToSenderName] $text';
    }
    return text;
  }

  /// True when this message came in a packet too big for the radio to pass on
  /// whole (`PUSH_CODE_LOG_RX_DATA` adds 3 bytes to it), which is the only
  /// place its hops are listed. False when the packet size is not known:
  /// compressed messages, and messages that came in two packets.
  bool get isTooLongForRoute {
    final hops = pathLength ?? 0;
    if (isOutgoing || isSmazCompressed || hops <= 0) return false;
    final textBytes = utf8.encode('$senderName: $fullText').length;
    if (textBytes > maxTextPayloadBytes) return false;
    // Timestamp and type, then the text, encrypted in 16-byte blocks.
    final encrypted = ((5 + textBytes) / 16).ceil() * 16;
    // Header, path length, path, channel hash and MAC come before it.
    final packet = 1 + 1 + hops * (pathHashWidth ?? 1) + 1 + 2 + encrypted;
    return packet + 3 > maxRxFrameSize;
  }

  String? get senderKeyHex =>
      senderKey != null ? pubKeyToHex(senderKey!) : null;

  static String pathKey(List<int> pathBytes) => base64Encode(pathBytes);

  PathSignal? signalFor(List<int> pathBytes) => pathSignals[pathKey(pathBytes)];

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

  ChannelMessage copyWith({
    ChannelMessageStatus? status,
    bool? isBookmarked,
    bool? isSmazCompressed,
    MessageCompressionType? compressionType,
    List<Repeat>? repeats,
    int? repeatCount,
    int? pathLength,
    int? pathHashWidth,
    Uint8List? pathBytes,
    List<Uint8List>? pathVariants,
    double? snrDb,
    int? rssiDbm,
    Map<String, PathSignal>? pathSignals,
    Object? region = _unset,
    String? packetHash,
    String? replyToMessageId,
    String? replyToSenderName,
    String? replyToText,
    Object? originalText = _unset,
    Object? translatedText = _unset,
    Object? translatedLanguageCode = _unset,
    MessageTranslationStatus? translationStatus,
    Object? translationModelId = _unset,
    Map<String, List<String?>>? reactions,
    int? channelIndex,
    String? filterReason,
    String? filterDetail,
    String? egress,
    bool? heardViaBackup,
    List<String>? heardSources,
    Map<String, List<String>>? pathSources,
    bool clearFilter = false,
  }) {
    return ChannelMessage(
      senderKey: senderKey,
      senderName: senderName,
      text: text,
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
      timestamp: timestamp,
      receivedAt: receivedAt,
      receivedLive: receivedLive,
      isOutgoing: isOutgoing,
      isBookmarked: isBookmarked ?? this.isBookmarked,
      compressionType:
          compressionType ??
          (isSmazCompressed != null
              ? (isSmazCompressed == true
                    ? MessageCompressionType.smaz
                    : MessageCompressionType.none)
              : this.compressionType),
      status: status ?? this.status,
      repeats: repeats ?? this.repeats,
      repeatCount: repeatCount ?? this.repeatCount,
      pathLength: pathLength ?? this.pathLength,
      pathHashWidth: pathHashWidth ?? this.pathHashWidth,
      pathBytes: pathBytes ?? this.pathBytes,
      pathVariants: pathVariants ?? this.pathVariants,
      snrDb: snrDb ?? this.snrDb,
      rssiDbm: rssiDbm ?? this.rssiDbm,
      pathSignals: pathSignals ?? this.pathSignals,
      channelIndex: channelIndex ?? this.channelIndex,
      region: region == _unset ? this.region : region as String?,
      messageId: messageId,
      packetHash: packetHash ?? this.packetHash,
      replyToMessageId: replyToMessageId ?? this.replyToMessageId,
      replyToSenderName: replyToSenderName ?? this.replyToSenderName,
      replyToText: replyToText ?? this.replyToText,
      reactions: reactions ?? this.reactions,
      filterReason: clearFilter ? null : (filterReason ?? this.filterReason),
      filterDetail: clearFilter ? null : (filterDetail ?? this.filterDetail),
      egress: egress ?? this.egress,
      heardViaBackup: heardViaBackup ?? this.heardViaBackup,
      heardSources: heardSources ?? this.heardSources,
      pathSources: pathSources ?? this.pathSources,
    );
  }

  static ChannelMessage? fromFrame(Uint8List frame, {bool live = false}) {
    // CHANNEL_MSG_RECV format varies by version:
    // V3: [0]=code [1]=SNR [2]=rsv1 [3]=rsv2 [4]=channel_idx [5]=path_len [path... optional] [txt_type] [timestamp x4] [text...]
    // Non-V3: [0]=code [1]=channel_idx [2]=path_len [3]=txt_type [4-7]=timestamp [8+]=text
    if (frame.length < 8) return null;
    try {
      final reader = BufferReader(frame);
      final code = reader.readByte();
      if (code != respCodeChannelMsgRecv && code != respCodeChannelMsgRecvV3) {
        return null;
      }

      int? pathLen;
      int txtType;
      int? packetPathHashWidth;
      double? packetSnrDb;
      Uint8List pathBytes = Uint8List(0);
      int channelIdx;
      if (code == respCodeChannelMsgRecvV3) {
        packetSnrDb = reader.readInt8() / 4.0;
        final flags = reader.readByte();
        final hasPath = (flags & 0x01) != 0;
        reader.skipBytes(1); // Skip reserved byte
        channelIdx = reader.readByte();
        final pathByte = reader.readUInt8();
        // 0xFF = direct-routed; hop count is not reported.
        if (pathByte != 0xFF) {
          // pathByte packs: top 2 bits = hash width mode, low 6 bits = hop count
          packetPathHashWidth = ((pathByte & 0xC0) >> 6) + 1;
          final hopCount = pathByte & 0x3F;
          pathLen = hopCount;
          // If a path is present, read hopCount * width bytes
          if (hasPath && hopCount > 0) {
            final totalPathBytes = hopCount * packetPathHashWidth;
            pathBytes = reader.readBytes(totalPathBytes);
          }
        }
        // After consuming optional path bytes, read the text type byte.
        txtType = reader.readByte();
      } else {
        channelIdx = reader.readByte();
        final pathByte = reader.readUInt8();
        pathLen = pathByte == 0xFF ? null : pathByte & 0x3F;
        txtType = reader.readByte();
      }
      final timestampRaw = reader.readUInt32LE();

      if (txtType != txtTypePlain) {
        return null;
      }

      final text = reader.readCString();

      // Extract sender name and actual message from "name: msg" format
      String senderName = 'Unknown';
      String actualText = text;

      final colonIndex = text.indexOf(':');
      if (colonIndex > 0 && colonIndex < text.length - 1 && colonIndex < 50) {
        final potentialSender = text.substring(0, colonIndex);
        if (!RegExp(r'[:\[\]]').hasMatch(potentialSender)) {
          senderName = potentialSender;
          final offset =
              (colonIndex + 1 < text.length && text[colonIndex + 1] == ' ')
              ? colonIndex + 2
              : colonIndex + 1;
          actualText = text.substring(offset);
        }
      }

      final smazDecoded = Smaz.tryDecodePrefixed(actualText);
      final smaz2Decoded = smazDecoded ?? Smaz2.tryDecodePrefixed(actualText);
      final decodedText = smaz2Decoded ?? actualText;

      return ChannelMessage(
        senderKey: null,
        senderName: senderName,
        text: decodedText,
        timestamp: DateTime.fromMillisecondsSinceEpoch(timestampRaw * 1000),
        receivedAt: DateTime.now(),
        receivedLive: live,
        isOutgoing: false,
        compressionType: smazDecoded != null
            ? MessageCompressionType.smaz
            : (smaz2Decoded != null
                  ? MessageCompressionType.smaz2
                  : MessageCompressionType.none),
        status: ChannelMessageStatus.sent,
        pathLength: pathLen,
        pathHashWidth: packetPathHashWidth,
        pathBytes: pathBytes,
        snrDb: packetSnrDb,
        channelIndex: channelIdx,
      );
    } catch (e) {
      appLogger.error('Error parsing channel message frame: $e');
      // If parsing fails, return null to avoid crashes
      return null;
    }
  }

  static ChannelMessage outgoing(
    String text,
    String senderName,
    int channelIndex, {
    String? originalText,
    String? translatedLanguageCode,
    String? translationModelId,
    String? region,
    ChannelMessage? replyTo,
    bool isSmazCompressed = false,
    MessageCompressionType? compressionType,
  }) {
    return ChannelMessage(
      senderKey: null,
      senderName: senderName,
      text: text,
      originalText: originalText,
      translatedLanguageCode: translatedLanguageCode,
      translationModelId: translationModelId,
      replyToMessageId: replyTo?.messageId,
      replyToSenderName: replyTo?.senderName,
      replyToText: replyTo?.text,
      timestamp: DateTime.now(),
      isOutgoing: true,
      isSmazCompressed: isSmazCompressed,
      compressionType: compressionType,
      status: ChannelMessageStatus.pending,
      pathLength: null,
      pathBytes: Uint8List(0),
      pathVariants: const [],
      channelIndex: channelIndex,
      region: region,
    );
  }

  static Map<String, PathSignal> _withPrimarySignal(
    Uint8List pathBytes,
    double? snrDb,
    int? rssiDbm,
    Map<String, PathSignal>? pathSignals,
  ) {
    if (pathBytes.isEmpty || (snrDb == null && rssiDbm == null)) {
      return pathSignals ?? const {};
    }
    final merged = Map<String, PathSignal>.from(pathSignals ?? const {});
    merged.putIfAbsent(
      pathKey(pathBytes),
      () => PathSignal(snrDb: snrDb, rssiDbm: rssiDbm),
    );
    return merged;
  }

  static List<Uint8List> _mergePathVariants(
    Uint8List pathBytes,
    List<Uint8List>? pathVariants,
  ) {
    final merged = <Uint8List>[];

    void addPath(Uint8List bytes) {
      if (bytes.isEmpty) return;
      for (final existing in merged) {
        if (_pathsEqual(existing, bytes)) return;
      }
      merged.add(bytes);
    }

    if (pathVariants != null) {
      for (final variant in pathVariants) {
        addPath(variant);
      }
    }
    addPath(pathBytes);
    return merged;
  }

  static bool _pathsEqual(Uint8List a, Uint8List b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  static ReplyInfo? parseReplyMention(String text) {
    final regex = RegExp(r'^@\[([^\]]+)\]\s+(.+)$', dotAll: true);
    final match = regex.firstMatch(text);
    if (match == null) return null;
    final actualMessage = match.group(2)!;
    // A second leading mention makes this a multi-mention post, not a reply
    // to one node. Keep the full text so every `@[name]` renders individually.
    if (RegExp(r'^@\[([^\]]+)\]\s').hasMatch(actualMessage)) return null;
    return ReplyInfo(
      mentionedNode: match.group(1)!,
      actualMessage: actualMessage,
    );
  }

  ReactionInfo? parseReaction() {
    final reactionInfo = ReactionHelper.parseReaction(text);
    reactionInfo?.senderName = senderName;
    return reactionInfo;
  }

  String computeReactionHash() {
    return ReactionHelper.computeReactionHash(
      timestamp.millisecondsSinceEpoch ~/ 1000,
      senderName,
      text,
    );
  }

  List<ReactionInfo> reactionList() {
    final String hash = computeReactionHash();
    List<ReactionInfo> reactionList = [];
    for (final entry in reactions.entries) {
      final emoji = entry.key;
      for (final senderName in entry.value) {
        reactionList.add(
          ReactionInfo(
            targetHash: hash, // won't be used for anything
            emoji: emoji,
            senderName: senderName,
            hashType: HashType.ours, // also not used for anything
          ),
        );
      }
    }
    return reactionList;
  }
}

class ReplyInfo {
  final String mentionedNode;
  final String actualMessage;

  ReplyInfo({required this.mentionedNode, required this.actualMessage});
}
