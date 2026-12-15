import 'dart:async';

import 'package:adfoot/services/feature_flag_service.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'concurrent requests share a read and back off after a failure',
    () async {
      var now = DateTime.utc(2026);
      var reads = 0;
      final service = FeatureFlagService.forTesting(() async {
        reads++;
        if (reads == 2) throw StateError('offline');
        return {'adaptiveEnabled': reads == 1, 'rolloutPercent': 100};
      }, () => now);
      final results = await Future.wait([
        service.fetchConfig(),
        service.fetchConfig(),
      ]);
      expect(reads, 1);
      expect(results.last.adaptiveEnabled, isTrue);
      now = now.add(const Duration(minutes: 5));
      expect((await service.fetchConfig()).adaptiveEnabled, isTrue);
      await service.fetchConfig();
      expect(reads, 2);
      now = now.add(const Duration(seconds: 30));
      expect((await service.fetchConfig()).adaptiveEnabled, isFalse);
      expect(reads, 3);
    },
  );

  testWidgets('a hanging read falls back without a late override', (
    tester,
  ) async {
    final request = Completer<Map<String, dynamic>>();
    final service = FeatureFlagService.forTesting(
      () => request.future,
      DateTime.now,
    );
    final pending = service.fetchConfig();
    await tester.pump(const Duration(seconds: 5));
    expect((await pending).adaptiveEnabled, isFalse);
    request.complete({'adaptiveEnabled': true});
    await tester.pump();
    expect(service.cached.adaptiveEnabled, isFalse);
  });
}
