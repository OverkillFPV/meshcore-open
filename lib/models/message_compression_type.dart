enum MessageCompressionType { none, smaz, smaz2 }

MessageCompressionType parseMessageCompressionType(Object? value) {
  if (value is MessageCompressionType) return value;
  if (value is! String) return MessageCompressionType.none;
  for (final type in MessageCompressionType.values) {
    if (type.name == value) return type;
  }
  return MessageCompressionType.none;
}

MessageCompressionType resolveMessageCompressionType({
  MessageCompressionType? type,
  bool? compressed,
}) {
  if (type != null) return type;
  return (compressed ?? false)
      ? MessageCompressionType.smaz
      : MessageCompressionType.none;
}
