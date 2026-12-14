import '../models/channel_message.dart';
import '../models/contact.dart';

/// Travel times above this are clock drift, not a slow route: the sender's
/// clock moved between its advert and the packet.
const Duration maxMeasuredTravel = Duration(minutes: 15);

/// How far the sender's clock sits from the local clock, measured when its
/// advert was received. Null when no advert receipt is stored for the sender.
Duration? senderClockSkew(Contact? sender) {
  if (sender == null) return null;
  final advertReceivedAt = sender.advertReceivedAt;
  if (advertReceivedAt == null) return null;
  return advertReceivedAt.difference(sender.lastSeen);
}

/// How long a received channel packet took to arrive: the local arrival time
/// minus the sender timestamp, brought onto the local clock with
/// [senderClockSkew]. Both clocks are local-only when the skew is known, so a
/// sender with an unsynced clock still gets a usable measurement.
///
/// `travel` is null for outgoing messages, backlog syncs (no real arrival
/// time), senders with no advert receipt, and clocks that put the send after
/// the receipt. `unsynced` marks an estimate past [maxMeasuredTravel].
({Duration? travel, bool unsynced}) measureDeliveryLatency(
  ChannelMessage message,
  Contact? sender,
) {
  if (message.isOutgoing || !message.receivedLive) {
    return (travel: null, unsynced: false);
  }
  final skew = senderClockSkew(sender);
  if (skew == null) return (travel: null, unsynced: false);
  final travel = message.receivedAt.difference(message.timestamp.add(skew));
  if (travel.isNegative) return (travel: null, unsynced: false);
  return (travel: travel, unsynced: travel > maxMeasuredTravel);
}
