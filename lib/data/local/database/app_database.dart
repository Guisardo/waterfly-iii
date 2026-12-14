import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/foundation.dart';
import 'package:isar_community/isar.dart';
import 'package:logging/logging.dart';
import 'package:path_provider/path_provider.dart';
import 'package:waterflyiii/data/local/database/tables/transactions.dart';
import 'package:waterflyiii/data/local/database/tables/accounts.dart';
import 'package:waterflyiii/data/local/database/tables/categories.dart';
import 'package:waterflyiii/data/local/database/tables/tags.dart';
import 'package:waterflyiii/data/local/database/tables/bills.dart';
import 'package:waterflyiii/data/local/database/tables/budget_limits.dart';
import 'package:waterflyiii/data/local/database/tables/budgets.dart';
import 'package:waterflyiii/data/local/database/tables/currencies.dart';
import 'package:waterflyiii/data/local/database/tables/piggy_banks.dart';
import 'package:waterflyiii/data/local/database/tables/attachments.dart';
import 'package:waterflyiii/data/local/database/tables/insights.dart';
import 'package:waterflyiii/data/local/database/tables/sync_metadata.dart';
import 'package:waterflyiii/data/local/database/tables/pending_changes.dart';
import 'package:waterflyiii/data/local/database/tables/sync_conflicts.dart';

/// Raised when the local Isar database cannot be opened after all retries.
class DatabaseUnavailableException implements Exception {
  DatabaseUnavailableException(this.message, {this.cause});

  final String message;
  final Object? cause;

  @override
  String toString() => 'DatabaseUnavailableException: $message';
}

final Logger _diagDb = Logger('Diag.Db');

/// MDBX reports `EAGAIN` (errno 11, "Try again") when the environment is
/// momentarily busy, for example while another isolate is opening it.
const String _mdbxBusyMarker = 'MdbxError (11)';

const int _maxOpenAttempts = 5;
const Duration _defaultRetryBaseDelay = Duration(milliseconds: 200);

class AppDatabase {
  /// The in-flight or completed open. Every caller shares this one future, so a
  /// failed open is delivered to all of them instead of leaving some waiting.
  static Future<Isar>? _opening;

  @visibleForTesting
  static Future<Isar> Function()? openOverride;

  @visibleForTesting
  static Duration retryBaseDelay = _defaultRetryBaseDelay;

  static Future<Isar> get instance {
    final Future<Isar>? existing = _opening;
    if (existing != null) {
      return existing;
    }
    final Future<Isar> opening = _openWithRetry();
    _opening = opening;
    // Forget a failed open so the next caller starts a fresh attempt.
    unawaited(
      opening.then<void>(
        (Isar _) {},
        onError: (Object _, StackTrace _) {
          if (identical(_opening, opening)) {
            _opening = null;
          }
        },
      ),
    );
    return opening;
  }

  static Future<Isar> _openWithRetry() async {
    final String isolateName = Isolate.current.debugName ?? 'unnamed';
    Object? lastError;
    for (int attempt = 1; attempt <= _maxOpenAttempts; attempt++) {
      final Stopwatch watch = Stopwatch()..start();
      try {
        _diagDb.info(() => 'open start isolate=$isolateName attempt=$attempt');
        final Isar isar = await (openOverride ?? _open)();
        _diagDb.info(
          () =>
              'open ok isolate=$isolateName attempt=$attempt '
              'ms=${watch.elapsedMilliseconds}',
        );
        return isar;
      } on IsarError catch (e) {
        lastError = e;
        final bool busy = e.message.contains(_mdbxBusyMarker);
        _diagDb.warning(
          'open failed isolate=$isolateName attempt=$attempt busy=$busy '
          'ms=${watch.elapsedMilliseconds} error=${e.message}',
        );
        if (!busy || attempt == _maxOpenAttempts) {
          break;
        }
        await Future<void>.delayed(retryBaseDelay * (1 << (attempt - 1)));
      }
    }
    final String detail = lastError is IsarError
        ? lastError.message
        : '$lastError';
    _diagDb.severe(
      'open gave up isolate=$isolateName attempts=$_maxOpenAttempts',
      lastError,
    );
    throw DatabaseUnavailableException(
      'AppDatabase.instance: could not open local database '
      '(isolate=$isolateName, attempts=$_maxOpenAttempts, error=$detail)',
      cause: lastError,
    );
  }

  static Future<Isar> _open() async {
    final Directory dbFolder = await getApplicationDocumentsDirectory();
    return Isar.open(
      <CollectionSchema<dynamic>>[
        TransactionsSchema,
        AccountsSchema,
        CategoriesSchema,
        TagsSchema,
        BillsSchema,
        BudgetsSchema,
        BudgetLimitsSchema,
        CurrenciesSchema,
        PiggyBanksSchema,
        AttachmentsSchema,
        InsightsSchema,
        SyncMetadataSchema,
        PendingChangesSchema,
        SyncConflictsSchema,
      ],
      directory: dbFolder.path,
      name: 'waterflyiii',
    );
  }

  static Future<void> close() async {
    final Future<Isar>? opening = _opening;
    if (opening == null) {
      return;
    }
    final Isar isar = await opening;
    await isar.close();
    _opening = null;
  }

  @visibleForTesting
  static void setTestInstance(Isar isar) {
    _opening = Future<Isar>.value(isar);
  }

  @visibleForTesting
  static void resetForTesting() {
    _opening = null;
    openOverride = null;
    retryBaseDelay = _defaultRetryBaseDelay;
  }
}
