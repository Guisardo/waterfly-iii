/// Tests for AppDatabase open retry and failure propagation.
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:isar_community/isar.dart';
import 'package:waterflyiii/data/local/database/app_database.dart';

void main() {
  setUp(() {
    AppDatabase.resetForTesting();
    AppDatabase.retryBaseDelay = Duration.zero;
  });
  tearDown(AppDatabase.resetForTesting);

  test('busy open is retried until a non-busy outcome', () async {
    int calls = 0;
    AppDatabase.openOverride = () {
      calls++;
      if (calls < 3) {
        return Future<Isar>.error(
          IsarError('Cannot open Environment: MdbxError (11): Try again'),
        );
      }
      return Future<Isar>.error(IsarError('schema mismatch'));
    };
    await expectLater(
      AppDatabase.instance,
      throwsA(isA<DatabaseUnavailableException>()),
    );
    expect(calls, 3);
  });

  test('persistent busy open fails every concurrent waiter', () async {
    int calls = 0;
    AppDatabase.openOverride = () {
      calls++;
      return Future<Isar>.error(
        IsarError('Cannot open Environment: MdbxError (11): Try again'),
      );
    };
    final Future<Isar> a = AppDatabase.instance;
    final Future<Isar> b = AppDatabase.instance;
    final Matcher matcher = throwsA(
      isA<DatabaseUnavailableException>().having(
        (DatabaseUnavailableException e) => e.message,
        'message',
        contains('attempts=5'),
      ),
    );
    await expectLater(a, matcher);
    await expectLater(b, matcher);
    expect(calls, 5);
  });

  test('non-busy error is not retried', () async {
    int calls = 0;
    AppDatabase.openOverride = () {
      calls++;
      return Future<Isar>.error(IsarError('schema mismatch'));
    };
    await expectLater(
      AppDatabase.instance,
      throwsA(isA<DatabaseUnavailableException>()),
    );
    expect(calls, 1);
  });

  test('failed open is forgotten so the next call retries', () async {
    int calls = 0;
    AppDatabase.openOverride = () {
      calls++;
      return Future<Isar>.error(IsarError('schema mismatch'));
    };
    await expectLater(
      AppDatabase.instance,
      throwsA(isA<DatabaseUnavailableException>()),
    );
    await Future<void>.delayed(Duration.zero);
    await expectLater(
      AppDatabase.instance,
      throwsA(isA<DatabaseUnavailableException>()),
    );
    expect(calls, 2);
  });
}
