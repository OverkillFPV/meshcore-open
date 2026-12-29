import 'package:flutter_test/flutter_test.dart';
import 'package:meshcore_open/models/channel_message.dart';
import 'package:meshcore_open/storage/channel_message_store.dart';
import 'package:meshcore_open/storage/history_store.dart';
import 'package:meshcore_open/storage/prefs_manager.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _deviceScope = 'abcdef012345';
const _channelId = '0123456789abcdef';

ChannelMessage _message(
  String text, {
  String? egress,
  bool? heardViaBackup,
  bool isOutgoing = true,
}) {
  return ChannelMessage(
    senderName: 'Me',
    text: text,
    timestamp: DateTime.fromMillisecondsSinceEpoch(1700000000000),
    isOutgoing: isOutgoing,
    channelIndex: 0,
    egress: egress,
    heardViaBackup: heardViaBackup,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    PrefsManager.reset();
    await PrefsManager.initialize();
    HistoryStore.reset();
    ChannelMessageStore().forgetArchive();
  });

  test(
    'egress and heardViaBackup survive a store save/load round-trip',
    () async {
      final store = ChannelMessageStore()..setPublicKeyHex = _deviceScope;
      final viaBackup = _message(
        'came over the backup radio',
        egress: 'via_backup',
        heardViaBackup: true,
      );

      await store.saveChannelMessages(_channelId, [viaBackup]);
      final loaded = await store.loadChannelMessages(_channelId);

      expect(loaded, hasLength(1));
      expect(loaded.first.egress, 'via_backup');
      expect(loaded.first.heardViaBackup, isTrue);
      expect(loaded.first.viaBackupDelivery, isTrue);
    },
  );

  test(
    'an ordinary message reloads with mesh egress and no backup tick',
    () async {
      final store = ChannelMessageStore()..setPublicKeyHex = _deviceScope;
      final plain = _message('ordinary send');

      await store.saveChannelMessages(_channelId, [plain]);
      final loaded = await store.loadChannelMessages(_channelId);

      expect(loaded, hasLength(1));
      expect(loaded.first.egress, 'mesh');
      expect(loaded.first.heardViaBackup, isFalse);
      expect(loaded.first.viaBackupDelivery, isFalse);
    },
  );

  test(
    'the tick flag and the egress persist independently of each other',
    () async {
      final store = ChannelMessageStore()..setPublicKeyHex = _deviceScope;
      final tickOnly = _message(
        'mesh send ticked by backup',
        heardViaBackup: true,
      );
      final egressOnly = _message('backup delivery', egress: 'via_backup');

      await store.saveChannelMessages(_channelId, [tickOnly, egressOnly]);
      final loaded = await store.loadChannelMessages(_channelId);

      expect(loaded, hasLength(2));
      expect(loaded[0].egress, 'mesh');
      expect(loaded[0].heardViaBackup, isTrue);
      expect(loaded[1].egress, 'via_backup');
      expect(loaded[1].heardViaBackup, isFalse);
    },
  );

  test(
    'a stored incoming backup delivery keeps its egress after a reply tick',
    () async {
      final store = ChannelMessageStore()..setPublicKeyHex = _deviceScope;
      final received = _message(
        'heard on the backup radio',
        egress: 'via_backup',
        isOutgoing: false,
      );

      await store.saveChannelMessages(_channelId, [
        received.copyWith(heardViaBackup: true),
      ]);
      final loaded = await store.loadChannelMessages(_channelId);

      expect(loaded.single.egress, 'via_backup');
      expect(loaded.single.heardViaBackup, isTrue);
    },
  );
}
