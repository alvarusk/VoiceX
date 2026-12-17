import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:voicex/db/app_db.dart';
import 'package:voicex/review/review_service.dart';
import 'package:voicex/review/windows_review_session.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'only confirmed Windows review intervals count toward the episode',
    () async {
      final db = AppDatabase(NativeDatabase.memory());
      addTearDown(db.close);
      for (final (id, start, end) in [
        ('closed', 1000, 2000),
        ('open', 3000, null),
      ]) {
        await db
            .into(db.sessionLogs)
            .insert(
              SessionLogsCompanion.insert(
                sessionId: id,
                projectId: 'episode',
                deviceId: 'pc',
                platform: 'windows',
                startedAtMs: start,
                endedAtMs: Value(end),
              ),
            );
      }

      late MockStreamHandlerEventSink events;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockStreamHandler(
            const EventChannel('voicex/review_activity'),
            MockStreamHandler.inline(onListen: (_, sink) => events = sink),
          );
      final service = ReviewService(db);
      final session = WindowsReviewSession(service, 'episode');

      events.success([true, 20000]);
      events.success([true, 25000]);
      final checkpoint = await service
          .watchSessionDurations('episode')
          .firstWhere((summary) => summary.totalMs == 6000);
      expect(checkpoint.byPlatform, {'windows': 6000});

      events.success([false, 27000]);
      events.success([true, 200000]);
      events.success([false, 203000]);
      final total = await service
          .watchSessionDurations('episode')
          .firstWhere((summary) => summary.totalMs == 11000);
      expect(total.byPlatform, {'windows': 11000});
      await session.close();

      final rows = await (db.select(
        db.sessionLogs,
      )..orderBy([(row) => OrderingTerm.asc(row.startedAtMs)])).get();
      expect(rows.skip(2).map((row) => (row.startedAtMs, row.endedAtMs)), [
        (20000, 27000),
        (200000, 203000),
      ]);
    },
  );
}
