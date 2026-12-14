import 'dart:async';
import 'dart:convert';
import 'dart:math' show max;

import 'package:flutter/foundation.dart';
import 'package:chopper/chopper.dart';
import 'package:intl/intl.dart' as intl;
import 'package:logging/logging.dart';
import 'package:isar_community/isar.dart';
import 'package:waterflyiii/auth.dart' show FireflyService;
import 'package:waterflyiii/data/local/database/tables/insights.dart';
import 'package:waterflyiii/data/local/database/tables/sync_metadata.dart';
import 'package:waterflyiii/data/repositories/account_repository.dart';
import 'package:waterflyiii/data/repositories/bill_repository.dart';
import 'package:waterflyiii/data/repositories/budget_repository.dart';
import 'package:waterflyiii/data/repositories/category_repository.dart';
import 'package:waterflyiii/data/repositories/currency_repository.dart';
import 'package:waterflyiii/data/repositories/insight_repository.dart';
import 'package:waterflyiii/data/repositories/piggy_bank_repository.dart';
import 'package:waterflyiii/data/repositories/tag_repository.dart';
import 'package:waterflyiii/data/repositories/transaction_repository.dart';
import 'package:waterflyiii/generated/swagger_fireflyiii_api/firefly_iii.swagger.dart';
import 'package:waterflyiii/data/local/database/tables/pending_changes.dart';
import 'package:waterflyiii/services/connectivity/connectivity_service.dart';
import 'package:waterflyiii/services/sync/conflict_resolver.dart'
    show ConflictResolver, ConflictType, ConflictResolution;
import 'package:waterflyiii/services/sync/retry_manager.dart';
import 'package:waterflyiii/services/sync/sync_error_classifier.dart';
import 'package:waterflyiii/services/sync/sync_notifications.dart';
import 'package:waterflyiii/settings.dart';
import 'package:waterflyiii/timezonehandler.dart';
import 'package:waterflyiii/extensions.dart';

final Logger log = Logger("Sync");
final Logger _diagSync = Logger('Diag.Sync');

/// Stale insights refreshed per run. Every upload marks all insights stale, so
/// the backlog can reach thousands; the most recent ones are refreshed first
/// and the rest wait for the next run.
const int defaultInsightRefreshBatch = 50;

/// Capabilities, announced by GET /v1/about, that the delta sync depends on.
const String _capabilityIncrementalTransactions = 'incremental.transactions';
const String _capabilityDeletedItems = 'deleted_items';

/// Entity name the server uses for deleted transactions.
const String _deletedTransactionsEntity = 'transactions';

/// Page size of the transaction and deleted item lists. Pages of 50 rows are
/// about 110 KB of JSON; answers that large were seen cut off on the way to
/// the phone, so pages stay well below that.
const int _syncPageSize = 20;

/// A delta read starts this long before the stored cursor, so changes that
/// were committed late or around a clock change are not missed.
const Duration _deltaOverlap = Duration(hours: 2);

/// A delta never reports rows that were purged on the server, so a full read
/// is repeated at least this often.
const Duration _fullReadInterval = Duration(days: 7);

/// An interrupted full read continues from its checkpoint for this long.
const Duration _fullReadCheckpointMaxAge = Duration(hours: 24);

/// A resumed full read starts this many pages before the checkpoint, because
/// rows deleted on the server meanwhile move later rows to earlier pages.
const int _fullReadResumeOverlapPages = 2;

/// The checkpoint is saved after every this many pages (and when a page fails).
const int _fullReadCheckpointEveryPages = 5;

/// Sort order of the full read: newest rows first, and stable while it runs
/// because new rows only get higher ids.
const String _sortNewestIdFirst = '-id';

/// How often the changed list is read again when it moved while it was read.
const int _deltaMaxReadAttempts = 3;

/// Sort order of the changed list: newest change first.
const String _sortNewestFirst = '-updated_at';

/// Upper bound for the capability probe, so a slow /v1/about cannot stall sync.
const Duration _capabilityProbeTimeout = Duration(seconds: 30);

/// Progress information for sync operations.
class SyncProgress {
  /// The type of entity being synced (e.g., 'transactions', 'accounts').
  final String entityType;

  /// Current number of items processed.
  final int current;

  /// Total number of items to process.
  final int total;

  /// Optional status message.
  final String? message;

  SyncProgress({
    required this.entityType,
    required this.current,
    required this.total,
    this.message,
  });
}

/// Service for downloading and synchronizing data from Firefly III API.
///
/// Handles background synchronization with exponential backoff retry logic,
/// conflict resolution, and offline support. Automatically pauses sync on
/// network errors, timeouts, or server errors, and resumes after backoff period.
///
/// Sync operations are idempotent and can be safely retried.
class SyncService extends ChangeNotifier {
  final Isar isar;
  final FireflyService fireflyService;
  final ConnectivityService connectivityService;
  final RetryManager retryManager;
  final ConflictResolver conflictResolver;
  final SyncNotifications notifications;
  final SettingsProvider? settingsProvider;

  bool _isSyncing = false;
  bool get isSyncing => _isSyncing;

  bool _isRefreshingInsights = false;
  bool get isRefreshingInsights => _isRefreshingInsights;

  int _insightsRefreshCurrent = 0;
  int _insightsRefreshTotal = 0;

  /// Insights refreshed so far in the running [refreshInsights], 0 when idle.
  int get insightsRefreshCurrent => _insightsRefreshCurrent;

  /// Insights the running [refreshInsights] will refresh, 0 when idle.
  int get insightsRefreshTotal => _insightsRefreshTotal;

  StreamController<SyncProgress>? _progressController;
  StreamSubscription<SyncProgress>? _notificationProgress;
  DateTime? _lastProgressNotice;
  int _lastProgressPercent = -1;
  Stream<SyncProgress>? get progressStream => _progressController?.stream;

  SyncService({
    required this.isar,
    required this.fireflyService,
    required this.connectivityService,
    required this.notifications,
    this.settingsProvider,
  }) : retryManager = RetryManager(isar),
       conflictResolver = ConflictResolver(isar) {
    // Set settings provider for notifications localization
    notifications.setSettingsProvider(settingsProvider);
  }

  Future<bool> validateCredentials() async {
    try {
      if (!fireflyService.signedIn) {
        await _updateSyncMetadata(
          'auth',
          credentialsValidated: false,
          credentialsInvalid: true,
        );
        return false;
      }

      // Credentials are considered valid when the user is signed in.
      // Token validity is confirmed implicitly during entity sync.
      // Calling /v1/about here is unreliable — some Firefly III instances
      // return 401 on this endpoint even with valid tokens, while all other
      // endpoints work correctly.
      await _updateSyncMetadata(
        'auth',
        credentialsValidated: true,
        credentialsInvalid: false,
      );

      return true;
    } catch (e) {
      log.warning("Credential check failed", e);
      return false;
    }
  }

  Future<void> sync({
    bool forceFullSync = false,
    String? entityType,
    bool forceRetry = false,
  }) async {
    if (_isSyncing) {
      log.config("Sync already in progress, skipping");
      return;
    }

    _isSyncing = true;
    _diagSync.info(
      () =>
          'sync start force=$forceFullSync entity=$entityType '
          'forceRetry=$forceRetry',
    );
    _progressController = StreamController<SyncProgress>.broadcast();
    _lastProgressNotice = null;
    _lastProgressPercent = -1;
    _notificationProgress = _progressController!.stream.listen(
      _showProgressNotice,
    );
    _notifyListenersIfNotDisposed();

    try {
      // Check connectivity first - if online, reset pause state
      if (!connectivityService.isOnline) {
        log.config("Device is offline, skipping sync");
        _isSyncing = false;
        _notifyListenersIfNotDisposed();
        return;
      }

      // Check if sync is paused
      final String syncEntityType = entityType ?? 'download';
      _diagSync.info('step isPaused begin');
      final bool isPaused = await retryManager.isPaused(syncEntityType);
      _diagSync.info('step isPaused done paused=$isPaused');

      // If forceRetry is true, reset pause state to allow sync to proceed
      // Don't clear errors here - they will be cleared after successful sync
      // This allows manual sync to bypass pause state while still recording new errors
      if (forceRetry) {
        log.config(
          "Force retry requested - resetting pause state for $syncEntityType",
        );
        await retryManager.resetRetry(syncEntityType);
        // Also clear stale credential flags so sync is not blocked by a
        // previous auth failure. forceRetry means the user explicitly asked
        // to retry, so we should re-validate credentials from scratch.
        await _updateSyncMetadata(
          'auth',
          credentialsValidated: false,
          credentialsInvalid: false,
        );
      } else if (isPaused && connectivityService.isOnline) {
        // If network is online and sync is paused, reset pause state to allow retry
        // This handles the case where network reconnected but pause state wasn't reset
        log.config(
          "Network is online but sync is paused - resetting pause state for $syncEntityType",
        );
        await retryManager.resetRetry(syncEntityType);
        // Also clear errors from all entity types to prevent stale error messages in UI
        // This ensures that when network reconnects, all entity-level errors are cleared
        final List<String> entityTypesToClear = entityType != null
            ? <String>[entityType]
            : <String>[
                'transactions',
                'accounts',
                'categories',
                'tags',
                'bills',
                'budgets',
                'currencies',
                'piggy_banks',
              ];
        for (final String type in entityTypesToClear) {
          await _updateSyncMetadata(type, clearError: true);
        }
      } else if (isPaused) {
        log.config("Sync is paused for $syncEntityType");
        _isSyncing = false;
        _notifyListenersIfNotDisposed();
        return;
      }

      // Check mobile data setting
      if (connectivityService.isMobile &&
          (settingsProvider?.syncUseMobileData ?? false) == false) {
        log.config("Mobile data sync disabled, skipping");
        _isSyncing = false;
        _notifyListenersIfNotDisposed();
        return;
      }

      // Validate credentials
      _diagSync.info('step authMetadata begin');
      SyncMetadata? authMetadata = await retryManager.getMetadata('auth');
      _diagSync.info(
        () =>
            'step authMetadata done validated=${authMetadata?.credentialsValidated}',
      );
      if (authMetadata == null || !authMetadata.credentialsValidated) {
        log.config("Validating credentials...");
        final bool valid = await validateCredentials();
        if (!valid) {
          log.warning("Credentials invalid, cannot sync");
          await notifications.showCredentialError();
          _isSyncing = false;
          _notifyListenersIfNotDisposed();
          return;
        }
        // Re-read auth metadata after validation to avoid stale reference —
        // validateCredentials() updates the DB, so the old object is outdated.
        authMetadata = await retryManager.getMetadata('auth');
      }

      if (authMetadata?.credentialsInvalid ?? false) {
        log.warning("Credentials marked as invalid, cannot sync");
        _isSyncing = false;
        _notifyListenersIfNotDisposed();
        return;
      }

      _diagSync.info('step showSyncStarted begin');
      await notifications.showSyncStarted();
      _diagSync.info('step startKeepAlive begin');
      final bool keepAlive = await notifications.startKeepAlive();
      _diagSync.info('step startKeepAlive done running=$keepAlive');

      // Sync entities
      final List<String> entityTypes = entityType != null
          ? <String>[entityType]
          : <String>[
              'transactions',
              'accounts',
              'categories',
              'tags',
              'bills',
              'budgets',
              'currencies',
              'piggy_banks',
            ];

      // Entities that failed without stopping the whole sync, by entity type.
      final Map<String, String> failures = <String, String>{};
      for (final String type in entityTypes) {
        try {
          _diagSync.info('entity start type=$type');
          await _syncEntityType(type, forceFullSync: forceFullSync);
          _diagSync.info('entity done type=$type');
        } catch (e, stackTrace) {
          _diagSync.info('entity failed type=$type error=$e');
          log.severe("Error syncing $type", e, stackTrace);
          // Record error in metadata even when sync fails
          await _updateSyncMetadata(
            type,
            lastError: e.toString(),
            syncPaused: false, // Don't pause individual entity types on error
          );
          // Re-throw network/timeout/server errors so they pause the entire sync
          // Other errors (like auth errors) should also bubble up
          if (SyncErrorClassifier.isNetworkError(e) ||
              SyncErrorClassifier.isTimeoutError(e) ||
              SyncErrorClassifier.isServerError(e) ||
              SyncErrorClassifier.isAuthError(e)) {
            rethrow;
          }
          // Continue with other entity types for non-critical errors, but
          // remember them: the sync must not be reported as a success.
          failures[type] = e.toString();
        }
      }

      if (failures.isNotEmpty) {
        await _recordSyncFailures(entityTypes, failures);
      }

      if (failures.isNotEmpty) {
        // Errors of the failed entities stay visible and the download sync is
        // neither marked as done nor announced as completed.
        _isSyncing = false;
        _notifyListenersIfNotDisposed();
        return;
      }

      // Update lastDownloadSync metadata after successful sync
      await _updateSyncMetadata(
        'download',
        lastDownloadSync: DateTime.now().toUtc(),
      );

      // Clear errors from all entity types after successful sync
      // This ensures stale errors are cleared only when sync actually succeeds
      final List<String> entityTypesToClear = entityType != null
          ? <String>[entityType]
          : <String>[
              'transactions',
              'accounts',
              'categories',
              'tags',
              'bills',
              'budgets',
              'currencies',
              'piggy_banks',
            ];
      for (final String type in entityTypesToClear) {
        await _updateSyncMetadata(type, clearError: true);
      }

      await retryManager.resetRetry('download');
      await notifications.stopKeepAlive();
      await notifications.showSyncCompleted();

      _isSyncing = false;
      _notifyListenersIfNotDisposed();
    } catch (e, stackTrace) {
      log.severe("Sync failed", e, stackTrace);
      await notifications.stopKeepAlive();

      // Handle errors
      if (SyncErrorClassifier.isNetworkError(e) ||
          SyncErrorClassifier.isTimeoutError(e) ||
          SyncErrorClassifier.isServerError(e)) {
        await retryManager.pauseWithBackoff(
          entityType ?? 'download',
          e.toString(),
        );
        await notifications.showSyncPaused(e.toString());
      } else if (SyncErrorClassifier.isAuthError(e)) {
        // Auth error from an entity endpoint — token is likely expired or revoked.
        // In Firefly III all endpoints share the same Bearer token auth, so a
        // 401 from any entity is a genuine credential failure.
        await _updateSyncMetadata(
          'auth',
          credentialsValidated: false,
          credentialsInvalid: true,
        );
        await notifications.showCredentialError();
      }

      _isSyncing = false;
      _notifyListenersIfNotDisposed();
    } finally {
      await notifications.stopKeepAlive();
      await _notificationProgress?.cancel();
      _notificationProgress = null;
      await _progressController?.close();
      _progressController = null;
    }
  }

  /// Mirrors the sync progress in the ongoing notification, at most every
  /// 1.5 seconds and only when the percentage moved.
  void _showProgressNotice(SyncProgress progress) {
    if (progress.total <= 0) {
      return;
    }
    final int percent = progress.current * 100 ~/ progress.total;
    final DateTime now = DateTime.now();
    final DateTime? last = _lastProgressNotice;
    if (percent == _lastProgressPercent ||
        (last != null &&
            now.difference(last) < const Duration(milliseconds: 1500))) {
      return;
    }
    _lastProgressNotice = now;
    _lastProgressPercent = percent;

    unawaited(
      notifications
          .showSyncProgress(
            entityType: progress.entityType,
            current: progress.current,
            total: progress.total,
            message: "${progress.current} / ${progress.total}",
          )
          .catchError((Object e, StackTrace stackTrace) {
            log.warning(
              "Could not update the sync notification",
              e,
              stackTrace,
            );
          }),
    );
  }

  /// Keeps the error of every failed entity visible and records on the
  /// download row that the sync was incomplete. Entities that did sync have
  /// their previous error cleared.
  Future<void> _recordSyncFailures(
    List<String> entityTypes,
    Map<String, String> failures,
  ) async {
    for (final String type in entityTypes) {
      if (!failures.containsKey(type)) {
        await _updateSyncMetadata(type, clearError: true);
      }
    }

    final String summary = failures.entries
        .map((MapEntry<String, String> failure) {
          return "${failure.key}: ${failure.value}";
        })
        .join("; ");
    log.warning(
      "Sync incomplete, ${failures.length} of ${entityTypes.length} "
      "entities failed: $summary",
    );
    await _updateSyncMetadata(
      'download',
      lastError:
          "Sync incomplete, ${failures.length} of ${entityTypes.length} "
          "failed ($summary)",
    );
    await notifications.stopKeepAlive();
    await notifications.showSyncPaused(summary);
  }

  Future<void> _syncEntityType(
    String entityType, {
    bool forceFullSync = false,
  }) async {
    log.config("Syncing $entityType");

    _progressController?.add(
      SyncProgress(
        entityType: entityType,
        current: 0,
        total: 0,
        message: "Starting sync...",
      ),
    );

    final SyncMetadata? metadata = await retryManager.getMetadata(entityType);
    final DateTime? lastSync = forceFullSync
        ? null
        : metadata?.lastDownloadSync;

    bool syncSuccess = false;
    try {
      switch (entityType) {
        case 'transactions':
          await _syncTransactions(
            lastSync,
            metadata: metadata,
            forceFullSync: forceFullSync,
          );
          break;
        case 'accounts':
          await _syncAccounts(lastSync);
          break;
        case 'categories':
          await _syncCategories(lastSync);
          break;
        case 'tags':
          await _syncTags(lastSync);
          break;
        case 'bills':
          await _syncBills(lastSync);
          break;
        case 'budgets':
          await _syncBudgets(lastSync);
          break;
        case 'budget_limits':
          await _syncBudgetLimits(lastSync);
          break;
        case 'currencies':
          await _syncCurrencies(lastSync);
          break;
        case 'piggy_banks':
          await _syncPiggyBanks(lastSync);
          break;
      }
      syncSuccess = true;
    } catch (e, stackTrace) {
      log.severe("Error syncing $entityType", e, stackTrace);
      // Record error in metadata even when sync fails
      try {
        await _updateSyncMetadata(
          entityType,
          lastError: e.toString(),
          syncPaused: false, // Don't pause individual entity types on error
        );
      } catch (metadataError) {
        log.severe(
          "Failed to record error in metadata for $entityType",
          metadataError,
        );
      }
      // Don't update lastDownloadSync on error - let it be handled by the caller
      rethrow;
    } finally {
      // Update last sync time only on success
      if (syncSuccess) {
        try {
          final DateTime syncTime = DateTime.now().toUtc();
          await _updateSyncMetadata(
            entityType,
            lastDownloadSync: syncTime,
            clearError: true, // Clear error on success
            syncPaused: false, // Ensure not paused on success
          );
          log.config("Updated metadata for $entityType: $syncTime");
        } catch (e, stackTrace) {
          log.severe(
            "Failed to update metadata for $entityType",
            e,
            stackTrace,
          );
        }
      }
    }
  }

  Future<void> _syncTransactions(
    DateTime? lastSync, {
    SyncMetadata? metadata,
    bool forceFullSync = false,
  }) async {
    final _IncrementalSupport support = await _probeIncrementalSupport();
    if (support == _IncrementalSupport.notAnnounced &&
        metadata?.deltaCursor != null) {
      log.config(
        "Server does not announce incremental sync (anymore), forgetting "
        "the transactions cursor",
      );
      await _updateSyncMetadata(
        'transactions',
        clearDeltaCursor: true,
        clearFullReadCheckpoint: true,
      );
    }

    final bool announced = support == _IncrementalSupport.announced;
    if (announced && !forceFullSync && _canReadDelta(metadata)) {
      await _syncTransactionsDelta(metadata!.deltaCursor!);
      return;
    }

    await _syncTransactionsFull(
      lastSync,
      recordCursor: announced,
      metadata: metadata,
      forceFullSync: forceFullSync,
    );
  }

  /// Asks the server which incremental features it announces.
  ///
  /// Any failure (401, timeout, unparsable answer) is "unknown": the caller
  /// then reads everything, exactly as before. The credential flags are
  /// deliberately not touched, some instances answer 401 on /v1/about while
  /// every other endpoint works (see [validateCredentials]).
  Future<_IncrementalSupport> _probeIncrementalSupport() async {
    try {
      final Response<SystemInfo> response = await fireflyService.api
          .v1AboutGet()
          .timeout(_capabilityProbeTimeout);
      final SystemInfo? body = response.body;
      if (!response.isSuccessful || body == null || body.data == null) {
        log.config(
          "Capability probe gave no usable answer "
          "(status=${response.statusCode}), reading everything",
        );
        return _IncrementalSupport.unknown;
      }

      final List<String> capabilities =
          body.data!.capabilities ?? const <String>[];
      return capabilities.contains(_capabilityIncrementalTransactions) &&
              capabilities.contains(_capabilityDeletedItems)
          ? _IncrementalSupport.announced
          : _IncrementalSupport.notAnnounced;
    } catch (e, stackTrace) {
      log.warning("Capability probe failed, reading everything", e, stackTrace);
      return _IncrementalSupport.unknown;
    }
  }

  /// A delta needs a cursor and a full read that is recent enough.
  bool _canReadDelta(SyncMetadata? metadata) {
    final DateTime? cursor = metadata?.deltaCursor;
    final DateTime? lastFullSync = metadata?.lastFullSync;
    if (cursor == null || lastFullSync == null) {
      return false;
    }
    return DateTime.now().toUtc().difference(lastFullSync) < _fullReadInterval;
  }

  /// Fetches one page of the transaction list. When the answer cannot be
  /// parsed (the converter then returns the raw text, which the generated
  /// client fails to cast) the error names the page instead of a type cast.
  Future<Response<TransactionArray>> _getTransactionsPage(
    FireflyIii api, {
    required int page,
    required int limit,
    String? updatedSince,
    String? sort,
  }) async {
    try {
      return await api.v1TransactionsGet(
        page: page,
        limit: limit,
        updatedSince: updatedSince,
        sort: sort,
      );
    } on TypeError catch (e, stackTrace) {
      log.severe(
        "Transactions page $page (limit=$limit, updatedSince=$updatedSince) "
        "could not be read",
        e,
        stackTrace,
      );
      throw Exception(
        "Transactions page $page could not be read: the answer from the "
        "server is cut off or not valid JSON (see log, ${e.runtimeType})",
      );
    }
  }

  Future<void> _syncTransactionsFull(
    DateTime? lastSync, {
    required bool recordCursor,
    SyncMetadata? metadata,
    bool forceFullSync = false,
  }) async {
    final TransactionRepository repo = TransactionRepository(isar);
    final FireflyIii api = fireflyService.api;

    // Only a server that announces the delta features lists by id, which keeps
    // pages stable enough to continue an interrupted read.
    final _FullReadCheckpoint? checkpoint = recordCursor && !forceFullSync
        ? _FullReadCheckpoint.from(metadata)
        : null;

    DateTime startedAt = DateTime.now().toUtc();
    _CursorTracker cursor = _CursorTracker();
    final Set<String> serverTransactionIds = <String>{};
    int page = 1;
    if (checkpoint != null &&
        startedAt.difference(checkpoint.startedAt) <=
            _fullReadCheckpointMaxAge) {
      page = max(1, checkpoint.nextPage - _fullReadResumeOverlapPages);
      startedAt = checkpoint.startedAt;
      cursor = checkpoint.tracker();
      serverTransactionIds.addAll(checkpoint.seenIds);
      log.config(
        "Resuming the full read of transactions at page $page "
        "(checkpoint at page ${checkpoint.nextPage}, "
        "${serverTransactionIds.length} rows already read)",
      );
    }

    bool hasMore = true;
    int totalSynced = 0;
    int? serverTotal;

    while (hasMore) {
      try {
        // Use Chopper API client so auth headers are properly preserved on
        // any server-side redirects (raw http.Client strips Authorization on redirect).
        // The Firefly III v1 API does not support order_by/order_direction, so we
        // paginate all pages and filter by updatedAt per-item for incremental sync.
        final Response<TransactionArray> response = await _getTransactionsPage(
          api,
          page: page,
          limit: _syncPageSize,
          sort: recordCursor ? _sortNewestIdFirst : null,
        );

        if (!response.isSuccessful || response.body == null) {
          throw Exception(
            "Failed to fetch transactions: ${response.statusCode} ${response.error}",
          );
        }

        final List<TransactionRead> transactions = response.body!.data;
        final int? totalPages = response.body!.meta.pagination?.totalPages;
        final String? nextPage = response.body!.links.next;
        serverTotal ??= response.body!.meta.pagination?.total;

        if (transactions.isEmpty) {
          hasMore = false;
          break;
        }

        for (final TransactionRead transaction in transactions) {
          serverTransactionIds.add(transaction.id);
          final DateTime? updatedAt = transaction.attributes.updatedAt;
          cursor.seen(updatedAt);

          // For incremental sync, skip transactions not modified since last sync.
          // We do NOT break early here because ordering is not guaranteed by the
          // API (no order_by=updated_at support), so older items may appear anywhere.
          if (lastSync != null &&
              updatedAt != null &&
              updatedAt.isBefore(lastSync)) {
            continue;
          }

          if (await _applyServerTransaction(repo, transaction, cursor)) {
            totalSynced++;
          }
        }

        // Rows read of the rows the server holds, not rows rewritten: rows that
        // did not change are read too, and that is where the time goes. Without
        // a total from the server the progress stays open-ended.
        final int rowsRead = serverTransactionIds.length;
        final int? knownTotal = serverTotal;
        _progressController?.add(
          SyncProgress(
            entityType: 'transactions',
            current: rowsRead,
            total: knownTotal == null
                ? 0
                : (knownTotal > rowsRead ? knownTotal : rowsRead),
          ),
        );

        // Check if there are more pages
        if (totalPages != null && page < totalPages) {
          page++;
        } else if (totalPages == null && nextPage != null) {
          page++;
        } else {
          hasMore = false;
        }

        if (recordCursor &&
            hasMore &&
            page % _fullReadCheckpointEveryPages == 0) {
          await _updateSyncMetadata(
            'transactions',
            fullReadCheckpoint: _FullReadCheckpoint.of(
              nextPage: page,
              startedAt: startedAt,
              tracker: cursor,
              seenIds: serverTransactionIds,
            ),
          );
        }
      } catch (e) {
        log.severe("Error syncing transactions page $page", e);
        if (recordCursor) {
          await _saveCheckpointAfterFailure(
            _FullReadCheckpoint.of(
              nextPage: page,
              startedAt: startedAt,
              tracker: cursor,
              seenIds: serverTransactionIds,
            ),
          );
        }
        rethrow;
      }
    }

    final int deletedCount = await repo.deleteSyncedMissingFromServer(
      serverTransactionIds,
    );
    if (deletedCount > 0) {
      log.config("Deleted $deletedCount transactions missing from server");
    }

    log.config("Synced $totalSynced transactions");

    // Only a server that announces the delta features can be read as a delta
    // later, so only then is there a cursor to remember.
    if (recordCursor) {
      final DateTime? newCursor = cursor.resolve();
      await _updateSyncMetadata(
        'transactions',
        lastFullSync: startedAt,
        deltaCursor: newCursor,
        clearFullReadCheckpoint: true,
      );
      log.config("Full read of transactions done, cursor=$newCursor");
    }
  }

  /// Saves where an interrupted full read stopped. A failure to save is logged
  /// but must not hide the error that interrupted the read, which the caller
  /// rethrows.
  Future<void> _saveCheckpointAfterFailure(
    _FullReadCheckpoint checkpoint,
  ) async {
    try {
      await _updateSyncMetadata('transactions', fullReadCheckpoint: checkpoint);
      log.config(
        "Saved the full read checkpoint at page ${checkpoint.nextPage} "
        "(${checkpoint.seenIds.length} rows read)",
      );
    } catch (e, stackTrace) {
      log.severe(
        "Could not save the full read checkpoint at page "
        "${checkpoint.nextPage}",
        e,
        stackTrace,
      );
    }
  }

  /// Reads only what changed since [previousCursor]: the changed transactions,
  /// then the deleted ones. Nothing is written before both reads succeeded, and
  /// the cursor only moves when the changed list held still while it was read.
  Future<void> _syncTransactionsDelta(DateTime previousCursor) async {
    final TransactionRepository repo = TransactionRepository(isar);
    final String since = previousCursor
        .subtract(_deltaOverlap)
        .toUtc()
        .toIso8601String();
    log.config("Reading transactions changed since $since");

    final _ChangedTransactions changed = await _readChangedTransactions(since);
    final List<DeletedItemRead> deleted = await _readDeletedTransactions(since);

    final _CursorTracker cursor = _CursorTracker();
    int totalSynced = 0;
    for (final TransactionRead transaction in changed.rows) {
      cursor.seen(transaction.attributes.updatedAt);
      if (await _applyServerTransaction(repo, transaction, cursor)) {
        totalSynced++;
      }
    }

    final Set<String> deletedIds = <String>{};
    for (final DeletedItemRead item in deleted) {
      cursor.seen(item.attributes.deletedAt);
      if (await _hasPendingChange('transactions', item.id)) {
        cursor.hold(item.attributes.deletedAt);
        continue;
      }
      deletedIds.add(item.id);
    }
    final int deletedCount = await repo.deleteSyncedByIds(deletedIds);

    _progressController?.add(
      SyncProgress(
        entityType: 'transactions',
        current: changed.rows.length + deleted.length,
        total: changed.rows.length + deleted.length,
      ),
    );
    log.config(
      "Delta synced $totalSynced changed and $deletedCount deleted "
      "transactions",
    );

    if (!changed.stable) {
      log.warning(
        "Changed transactions kept moving while they were read "
        "($_deltaMaxReadAttempts attempts), leaving the cursor at "
        "$previousCursor",
      );
      return;
    }

    final DateTime? newCursor = cursor.resolve(previous: previousCursor);
    if (newCursor != null && newCursor != previousCursor) {
      await _updateSyncMetadata('transactions', deltaCursor: newCursor);
    }
  }

  /// Reads every transaction changed since [since], newest first.
  ///
  /// The server list can change while its pages are read, which can push a row
  /// onto a page that was already read. After each read a one-row request on
  /// the same filter compares the total and the newest row; when they differ
  /// the read is repeated, up to [_deltaMaxReadAttempts] times.
  Future<_ChangedTransactions> _readChangedTransactions(String since) async {
    final FireflyIii api = fireflyService.api;

    late _ChangedTransactions read;
    for (int attempt = 1; attempt <= _deltaMaxReadAttempts; attempt++) {
      read = await _readChangedPages(api, since);

      final Response<TransactionArray> probe = await _getTransactionsPage(
        api,
        updatedSince: since,
        sort: _sortNewestFirst,
        limit: 1,
        page: 1,
      );
      if (!probe.isSuccessful || probe.body == null) {
        throw Exception(
          "Failed to check the changed transactions: "
          "${probe.statusCode} ${probe.error}",
        );
      }

      final TransactionRead? newestNow = probe.body!.data.firstOrNull;
      final bool sameTotal = probe.body!.meta.pagination?.total == read.total;
      final bool sameNewest =
          newestNow?.id == read.newest?.id &&
          newestNow?.attributes.updatedAt == read.newest?.attributes.updatedAt;
      if (sameTotal && sameNewest) {
        return read.asStable();
      }
      log.config(
        "Changed transactions moved while read (attempt $attempt of "
        "$_deltaMaxReadAttempts)",
      );
    }
    return read;
  }

  Future<_ChangedTransactions> _readChangedPages(
    FireflyIii api,
    String since,
  ) async {
    // A row that changes mid-read moves to the front of the list and pushes
    // others down, so it can show up on two pages: keep it once.
    final Map<String, TransactionRead> rows = <String, TransactionRead>{};
    TransactionRead? newest;
    int? total;
    int page = 1;
    bool hasMore = true;

    while (hasMore) {
      final Response<TransactionArray> response = await _getTransactionsPage(
        api,
        updatedSince: since,
        sort: _sortNewestFirst,
        limit: _syncPageSize,
        page: page,
      );
      if (!response.isSuccessful || response.body == null) {
        throw Exception(
          "Failed to fetch changed transactions: "
          "${response.statusCode} ${response.error}",
        );
      }

      final TransactionArray body = response.body!;
      if (page == 1) {
        total = body.meta.pagination?.total;
        newest = body.data.firstOrNull;
      }
      for (final TransactionRead transaction in body.data) {
        rows[transaction.id] = transaction;
      }

      hasMore =
          body.data.isNotEmpty && _hasNextPage(page, body.meta, body.links);
      page++;
    }

    return _ChangedTransactions(
      rows: rows.values.toList(),
      total: total,
      newest: newest,
    );
  }

  /// Reads every deleted transaction since [since], oldest first.
  Future<List<DeletedItemRead>> _readDeletedTransactions(String since) async {
    final FireflyIii api = fireflyService.api;
    final List<DeletedItemRead> items = <DeletedItemRead>[];
    int page = 1;
    bool hasMore = true;

    while (hasMore) {
      final Response<DeletedItemArray> response = await api.v1DataDeletedGet(
        since: since,
        types: _deletedTransactionsEntity,
        limit: _syncPageSize,
        page: page,
      );
      if (!response.isSuccessful || response.body == null) {
        throw Exception(
          "Failed to fetch deleted transactions: "
          "${response.statusCode} ${response.error}",
        );
      }

      final DeletedItemArray body = response.body!;
      items.addAll(
        body.data.where(
          (DeletedItemRead item) =>
              item.attributes.entity.value == _deletedTransactionsEntity,
        ),
      );

      hasMore =
          body.data.isNotEmpty && _hasNextPage(page, body.meta, body.links);
      page++;
    }

    return items;
  }

  bool _hasNextPage(int page, Meta meta, PageLink links) {
    final int? totalPages = meta.pagination?.totalPages;
    if (totalPages != null) {
      return page < totalPages;
    }
    return links.next != null;
  }

  /// Stores one transaction from the server unless a local change is waiting
  /// to be uploaded for it. Returns whether it was stored; a skipped row holds
  /// the cursor back so it is read again once the local change is gone.
  Future<bool> _applyServerTransaction(
    TransactionRepository repo,
    TransactionRead transaction,
    _CursorTracker cursor,
  ) async {
    final DateTime? updatedAt = transaction.attributes.updatedAt;

    // Check for conflicts
    final TransactionRead? local = await repo.getById(transaction.id);
    if (local != null) {
      final DateTime? localUpdatedAt = local.attributes.updatedAt;
      if (localUpdatedAt != null &&
          updatedAt != null &&
          localUpdatedAt.isAtSameMomentAs(updatedAt) &&
          jsonEncode(local.toJson()) != jsonEncode(transaction.toJson())) {
        // Concurrent modification conflict
        await conflictResolver.logConflict(
          entityType: 'transactions',
          entityId: transaction.id,
          conflictType: ConflictType.concurrent,
          localUpdatedAt: localUpdatedAt,
          serverUpdatedAt: updatedAt,
          resolution: ConflictResolution.serverWins,
        );
      }
    }

    if (await _hasPendingChange('transactions', transaction.id)) {
      cursor.hold(updatedAt);
      return false;
    }
    await repo.upsertFromSync(transaction);
    return true;
  }

  Future<void> _syncAccounts(DateTime? lastSync) async {
    final FireflyIii api = fireflyService.api;
    final AccountRepository repo = AccountRepository(isar);

    int page = 1;
    bool hasMore = true;

    while (hasMore) {
      final Response<AccountArray> response = await api.v1AccountsGet(
        page: page,
      );

      if (!response.isSuccessful || response.body == null) {
        throw Exception("Failed to fetch accounts: ${response.error}");
      }

      final List<AccountRead> accounts = response.body!.data;
      if (accounts.isEmpty) {
        hasMore = false;
        break;
      }

      for (final AccountRead account in accounts) {
        final DateTime? updatedAt = account.attributes.updatedAt;
        if (lastSync != null &&
            updatedAt != null &&
            updatedAt.isBefore(lastSync)) {
          continue;
        }

        if (await _hasPendingChange('accounts', account.id)) continue;
        await repo.upsertFromSync(account);
      }

      final int? totalPages = response.body!.meta.pagination?.totalPages;
      if (totalPages == null || page >= totalPages) {
        hasMore = false;
      } else {
        page++;
      }
    }
  }

  Future<void> _syncCategories(DateTime? lastSync) async {
    final FireflyIii api = fireflyService.api;
    final CategoryRepository repo = CategoryRepository(isar);

    int page = 1;
    bool hasMore = true;

    while (hasMore) {
      final Response<CategoryArray> response = await api.v1CategoriesGet(
        page: page,
      );

      if (!response.isSuccessful || response.body == null) {
        throw Exception("Failed to fetch categories: ${response.error}");
      }

      final List<CategoryRead> categories = response.body!.data;
      if (categories.isEmpty) {
        hasMore = false;
        break;
      }

      for (final CategoryRead category in categories) {
        final DateTime? updatedAt = category.attributes.updatedAt;
        if (lastSync != null &&
            updatedAt != null &&
            updatedAt.isBefore(lastSync)) {
          continue;
        }

        if (await _hasPendingChange('categories', category.id)) continue;
        await repo.upsertFromSync(category);
      }

      final int? totalPages = response.body!.meta.pagination?.totalPages;
      if (totalPages == null || page >= totalPages) {
        hasMore = false;
      } else {
        page++;
      }
    }
  }

  Future<void> _syncTags(DateTime? lastSync) async {
    final FireflyIii api = fireflyService.api;
    final TagRepository repo = TagRepository(isar);

    int page = 1;
    bool hasMore = true;

    while (hasMore) {
      final Response<TagArray> response = await api.v1TagsGet(page: page);

      if (!response.isSuccessful || response.body == null) {
        throw Exception("Failed to fetch tags: ${response.error}");
      }

      final List<TagRead> tags = response.body!.data;
      if (tags.isEmpty) {
        hasMore = false;
        break;
      }

      for (final TagRead tag in tags) {
        final DateTime? updatedAt = tag.attributes.updatedAt;
        if (lastSync != null &&
            updatedAt != null &&
            updatedAt.isBefore(lastSync)) {
          continue;
        }

        if (await _hasPendingChange('tags', tag.id)) continue;
        await repo.upsertFromSync(tag);
      }

      final int? totalPages = response.body!.meta.pagination?.totalPages;
      if (totalPages == null || page >= totalPages) {
        hasMore = false;
      } else {
        page++;
      }
    }
  }

  Future<void> _syncBills(DateTime? lastSync) async {
    final FireflyIii api = fireflyService.api;
    final BillRepository repo = BillRepository(isar);

    int page = 1;
    bool hasMore = true;

    while (hasMore) {
      final Response<BillArray> response = await api.v1BillsGet(page: page);

      if (!response.isSuccessful || response.body == null) {
        throw Exception("Failed to fetch bills: ${response.error}");
      }

      final List<BillRead> bills = response.body!.data;
      if (bills.isEmpty) {
        hasMore = false;
        break;
      }

      for (final BillRead bill in bills) {
        final DateTime? updatedAt = bill.attributes.updatedAt;
        if (lastSync != null &&
            updatedAt != null &&
            updatedAt.isBefore(lastSync)) {
          continue;
        }

        if (await _hasPendingChange('bills', bill.id)) continue;
        await repo.upsertFromSync(bill);
      }

      final int? totalPages = response.body!.meta.pagination?.totalPages;
      if (totalPages == null || page >= totalPages) {
        hasMore = false;
      } else {
        page++;
      }
    }
  }

  Future<void> _syncBudgets(DateTime? lastSync) async {
    final FireflyIii api = fireflyService.api;
    final BudgetRepository repo = BudgetRepository(isar);

    int page = 1;
    bool hasMore = true;

    while (hasMore) {
      final Response<BudgetArray> response = await api.v1BudgetsGet(page: page);

      if (!response.isSuccessful || response.body == null) {
        throw Exception("Failed to fetch budgets: ${response.error}");
      }

      final List<BudgetRead> budgets = response.body!.data;
      if (budgets.isEmpty) {
        hasMore = false;
        break;
      }

      for (final BudgetRead budget in budgets) {
        final DateTime? updatedAt = budget.attributes.updatedAt;
        if (lastSync != null &&
            updatedAt != null &&
            updatedAt.isBefore(lastSync)) {
          continue;
        }

        if (await _hasPendingChange('budgets', budget.id)) continue;
        await repo.upsertFromSync(budget);
      }

      final int? totalPages = response.body!.meta.pagination?.totalPages;
      if (totalPages == null || page >= totalPages) {
        hasMore = false;
      } else {
        page++;
      }
    }
  }

  Future<void> _syncBudgetLimits(DateTime? lastSync) async {
    final FireflyIii api = fireflyService.api;
    final BudgetRepository repo = BudgetRepository(isar);

    // Budget limits API requires date range
    // Sync last 3 months to current month + 1 month ahead
    final DateTime now = DateTime.now().toUtc();
    final DateTime start = now.subtract(const Duration(days: 90));
    final DateTime end = now.add(const Duration(days: 60));

    final Response<BudgetLimitArray> response = await api.v1BudgetLimitsGet(
      start: intl.DateFormat('yyyy-MM-dd').format(start),
      end: intl.DateFormat('yyyy-MM-dd').format(end),
    );

    if (!response.isSuccessful || response.body == null) {
      throw Exception("Failed to fetch budget limits: ${response.error}");
    }

    final List<BudgetLimitRead> budgetLimits = response.body!.data;

    for (final BudgetLimitRead budgetLimit in budgetLimits) {
      final DateTime? updatedAt = budgetLimit.attributes.updatedAt;
      if (lastSync != null &&
          updatedAt != null &&
          updatedAt.isBefore(lastSync)) {
        // Skip if already synced (incremental sync)
        continue;
      }

      // Check for conflicts
      final BudgetLimitRead? existing = await repo.getBudgetLimitById(
        budgetLimit.id,
      );
      if (existing != null) {
        final DateTime? localUpdatedAt = existing.attributes.updatedAt;
        if (localUpdatedAt != null &&
            updatedAt != null &&
            localUpdatedAt.isAfter(updatedAt)) {
          // Local is newer - log conflict
          await conflictResolver.logConflict(
            entityType: 'budget_limits',
            entityId: budgetLimit.id,
            conflictType: ConflictType.download,
            localUpdatedAt: localUpdatedAt,
            serverUpdatedAt: updatedAt,
            resolution: conflictResolver.resolveConflict(
              localUpdatedAt: localUpdatedAt,
              serverUpdatedAt: updatedAt,
            ),
          );
          // Server wins by default - continue with server data
        }
      }

      await repo.upsertBudgetLimitFromSync(budgetLimit);
    }

    final DateTime syncTime = DateTime.now().toUtc();
    await _updateSyncMetadata('budget_limits', lastDownloadSync: syncTime);
  }

  Future<void> _syncCurrencies(DateTime? lastSync) async {
    final FireflyIii api = fireflyService.api;
    final CurrencyRepository repo = CurrencyRepository(isar);

    final Response<CurrencyArray> response = await api.v1CurrenciesGet();

    if (!response.isSuccessful || response.body == null) {
      throw Exception("Failed to fetch currencies: ${response.error}");
    }

    for (final CurrencyRead currency in response.body!.data) {
      if (await _hasPendingChange('currencies', currency.id)) continue;
      await repo.upsertFromSync(currency);
    }
  }

  Future<void> _syncPiggyBanks(DateTime? lastSync) async {
    final FireflyIii api = fireflyService.api;
    final PiggyBankRepository repo = PiggyBankRepository(isar);

    int page = 1;
    bool hasMore = true;

    while (hasMore) {
      final Response<PiggyBankArray> response = await api.v1PiggyBanksGet(
        page: page,
      );

      if (!response.isSuccessful || response.body == null) {
        throw Exception("Failed to fetch piggy banks: ${response.error}");
      }

      final List<PiggyBankRead> piggyBanks = response.body!.data;
      if (piggyBanks.isEmpty) {
        hasMore = false;
        break;
      }

      for (final PiggyBankRead piggyBank in piggyBanks) {
        final DateTime? updatedAt = piggyBank.attributes.updatedAt;
        if (lastSync != null &&
            updatedAt != null &&
            updatedAt.isBefore(lastSync)) {
          continue;
        }

        if (await _hasPendingChange('piggy_banks', piggyBank.id)) continue;
        await repo.upsertFromSync(piggyBank);
      }

      final int? totalPages = response.body!.meta.pagination?.totalPages;
      if (totalPages == null || page >= totalPages) {
        hasMore = false;
      } else {
        page++;
      }
    }
  }

  /// Refreshes the cached insights without holding the download sync open.
  ///
  /// Runs on its own guard so it can overlap with [sync] and uploads. At most
  /// [maxStale] stale insights are refreshed, most recent first.
  Future<void> refreshInsights({
    int maxStale = defaultInsightRefreshBatch,
  }) async {
    if (_isRefreshingInsights) {
      log.config("Insight refresh already in progress, skipping");
      return;
    }
    if (!await _canRefreshInsights()) {
      return;
    }

    _isRefreshingInsights = true;
    _notifyListenersIfNotDisposed();
    try {
      _diagSync.info('stale insights start');
      final ({int attempted, int failed}) result = await _refreshStaleInsights(
        maxStale,
      );
      _diagSync.info('stale insights done');

      _diagSync.info('prefetch insights start');
      await _prefetchCommonInsights();
      _diagSync.info('prefetch insights done');

      await _recordInsightsRefresh(result);
    } catch (e) {
      await _updateSyncMetadata('insights', lastError: e.toString());
      rethrow;
    } finally {
      _isRefreshingInsights = false;
      _insightsRefreshCurrent = 0;
      _insightsRefreshTotal = 0;
      _notifyListenersIfNotDisposed();
    }
  }

  /// Keeps the outcome of a refresh on the `insights` row, next to the other
  /// entities, so the sync settings can show it.
  Future<void> _recordInsightsRefresh(
    ({int attempted, int failed}) result,
  ) async {
    if (result.failed > 0) {
      await _updateSyncMetadata(
        'insights',
        lastError:
            "${result.failed} of ${result.attempted} insights failed to refresh",
      );
      return;
    }
    await _updateSyncMetadata(
      'insights',
      lastDownloadSync: DateTime.now().toUtc(),
      clearError: true,
    );
  }

  /// The gates [sync] applies before it talks to the server. Credentials are
  /// not re-validated here: [sync] does that, and a refresh without a prior
  /// validated sync has nothing to refresh against.
  Future<bool> _canRefreshInsights() async {
    if (!fireflyService.signedIn) {
      log.config("Not signed in, skipping insight refresh");
      return false;
    }
    if (!connectivityService.isOnline) {
      log.config("Device is offline, skipping insight refresh");
      return false;
    }
    if (connectivityService.isMobile &&
        (settingsProvider?.syncUseMobileData ?? false) == false) {
      log.config("Mobile data sync disabled, skipping insight refresh");
      return false;
    }
    final SyncMetadata? authMetadata = await retryManager.getMetadata('auth');
    if (authMetadata == null ||
        !authMetadata.credentialsValidated ||
        authMetadata.credentialsInvalid) {
      log.config("Credentials not validated, skipping insight refresh");
      return false;
    }
    return true;
  }

  Future<({int attempted, int failed})> _refreshStaleInsights(
    int maxStale,
  ) async {
    final InsightRepository insightRepo = InsightRepository(isar);
    final List<Insights> allStale = await insightRepo.getStaleInsights();

    if (allStale.isEmpty) {
      return (attempted: 0, failed: 0);
    }

    final List<Insights> staleInsights =
        (allStale..sort(
              (Insights a, Insights b) => b.endDate.compareTo(a.endDate),
            ))
            .take(maxStale)
            .toList();

    final FireflyIii api = fireflyService.api;

    _diagSync.info(
      'stale insights count=${allStale.length} refreshing=${staleInsights.length}',
    );
    _insightsRefreshTotal = staleInsights.length;
    _insightsRefreshCurrent = 0;
    _notifyListenersIfNotDisposed();
    int failed = 0;
    for (final Insights insight in staleInsights) {
      _diagSync.info(
        'stale insight request ${insight.insightType}/${insight.insightSubtype} '
        '${insight.startDate}..${insight.endDate}',
      );
      try {
        dynamic data;

        if (insight.insightSubtype == 'total') {
          final Response<InsightTotal> response =
              insight.insightType == 'expense'
              ? await api.v1InsightExpenseTotalGet(
                  start: intl.DateFormat(
                    'yyyy-MM-dd',
                    'en_US',
                  ).format(insight.startDate),
                  end: intl.DateFormat(
                    'yyyy-MM-dd',
                    'en_US',
                  ).format(insight.endDate),
                )
              : insight.insightType == 'income'
              ? await api.v1InsightIncomeTotalGet(
                  start: intl.DateFormat(
                    'yyyy-MM-dd',
                    'en_US',
                  ).format(insight.startDate),
                  end: intl.DateFormat(
                    'yyyy-MM-dd',
                    'en_US',
                  ).format(insight.endDate),
                )
              : await api.v1InsightTransferTotalGet(
                  start: intl.DateFormat(
                    'yyyy-MM-dd',
                    'en_US',
                  ).format(insight.startDate),
                  end: intl.DateFormat(
                    'yyyy-MM-dd',
                    'en_US',
                  ).format(insight.endDate),
                );

          if (response.isSuccessful && response.body != null) {
            data = response.body!
                .map((InsightTotalEntry e) => e.toJson())
                .toList();
          }
        } else if (insight.insightSubtype.startsWith('no-')) {
          final String baseType = insight.insightSubtype.substring(3);
          final Response<InsightTotal> response =
              insight.insightType == 'expense'
              ? baseType == 'category'
                    ? await api.v1InsightExpenseNoCategoryGet(
                        start: intl.DateFormat(
                          'yyyy-MM-dd',
                          'en_US',
                        ).format(insight.startDate),
                        end: intl.DateFormat(
                          'yyyy-MM-dd',
                          'en_US',
                        ).format(insight.endDate),
                      )
                    : baseType == 'tag'
                    ? await api.v1InsightExpenseNoTagGet(
                        start: intl.DateFormat(
                          'yyyy-MM-dd',
                          'en_US',
                        ).format(insight.startDate),
                        end: intl.DateFormat(
                          'yyyy-MM-dd',
                          'en_US',
                        ).format(insight.endDate),
                      )
                    : await api.v1InsightExpenseNoBillGet(
                        start: intl.DateFormat(
                          'yyyy-MM-dd',
                          'en_US',
                        ).format(insight.startDate),
                        end: intl.DateFormat(
                          'yyyy-MM-dd',
                          'en_US',
                        ).format(insight.endDate),
                      )
              : await api.v1InsightIncomeNoCategoryGet(
                  start: intl.DateFormat(
                    'yyyy-MM-dd',
                    'en_US',
                  ).format(insight.startDate),
                  end: intl.DateFormat(
                    'yyyy-MM-dd',
                    'en_US',
                  ).format(insight.endDate),
                );

          if (response.isSuccessful && response.body != null) {
            data = response.body!
                .map((InsightTotalEntry e) => e.toJson())
                .toList();
          }
        } else {
          final Response<InsightGroup> response =
              insight.insightType == 'expense'
              ? insight.insightSubtype == 'category'
                    ? await api.v1InsightExpenseCategoryGet(
                        start: intl.DateFormat(
                          'yyyy-MM-dd',
                          'en_US',
                        ).format(insight.startDate),
                        end: intl.DateFormat(
                          'yyyy-MM-dd',
                          'en_US',
                        ).format(insight.endDate),
                      )
                    : insight.insightSubtype == 'tag'
                    ? await api.v1InsightExpenseTagGet(
                        start: intl.DateFormat(
                          'yyyy-MM-dd',
                          'en_US',
                        ).format(insight.startDate),
                        end: intl.DateFormat(
                          'yyyy-MM-dd',
                          'en_US',
                        ).format(insight.endDate),
                      )
                    : await api.v1InsightExpenseBillGet(
                        start: intl.DateFormat(
                          'yyyy-MM-dd',
                          'en_US',
                        ).format(insight.startDate),
                        end: intl.DateFormat(
                          'yyyy-MM-dd',
                          'en_US',
                        ).format(insight.endDate),
                      )
              : insight.insightSubtype == 'category'
              ? await api.v1InsightIncomeCategoryGet(
                  start: intl.DateFormat(
                    'yyyy-MM-dd',
                    'en_US',
                  ).format(insight.startDate),
                  end: intl.DateFormat(
                    'yyyy-MM-dd',
                    'en_US',
                  ).format(insight.endDate),
                )
              : await api.v1InsightIncomeTagGet(
                  start: intl.DateFormat(
                    'yyyy-MM-dd',
                    'en_US',
                  ).format(insight.startDate),
                  end: intl.DateFormat(
                    'yyyy-MM-dd',
                    'en_US',
                  ).format(insight.endDate),
                );

          if (response.isSuccessful && response.body != null) {
            data = response.body!
                .map((InsightGroupEntry e) => e.toJson())
                .toList();
          }
        }

        _diagSync.info(
          'stale insight response ${insight.insightType}/${insight.insightSubtype} '
          'hasData=${data != null}',
        );
        if (data != null) {
          await insightRepo.cacheInsight(
            insight.insightType,
            insight.insightSubtype,
            insight.startDate,
            insight.endDate,
            data,
          );
        } else {
          failed++;
        }
      } catch (e) {
        log.warning("Failed to refresh insight", e);
        failed++;
        // Continue with other insights
      }
      _insightsRefreshCurrent++;
      _notifyListenersIfNotDisposed();
    }

    await insightRepo.clearStale(staleInsights.map((Insights i) => i.id));
    return (attempted: staleInsights.length, failed: failed);
  }

  Future<void> _prefetchCommonInsights() async {
    final InsightRepository insightRepo = InsightRepository(isar);
    final FireflyIii api = fireflyService.api;
    final TimeZoneHandler tzHandler = fireflyService.tzHandler;

    final DateTime now = tzHandler.sNow().clearTime();

    try {
      // Prefetch current month category insights (for CategoryChart)
      final DateTime monthStart = now.copyWith(day: 1);
      final DateTime monthEnd = now;

      // Check if already cached
      final List<InsightGroupEntry> expenseCategories = await insightRepo
          .getGrouped('expense', 'category', monthStart, monthEnd);
      final List<InsightGroupEntry> incomeCategories = await insightRepo
          .getGrouped('income', 'category', monthStart, monthEnd);

      // Only fetch if not cached
      _diagSync.info(
        'prefetch categories cached expense=${expenseCategories.length} '
        'income=${incomeCategories.length}',
      );
      if (expenseCategories.isEmpty || incomeCategories.isEmpty) {
        try {
          // Fetch expense categories
          if (expenseCategories.isEmpty) {
            final Response<InsightGroup> response = await api
                .v1InsightExpenseCategoryGet(
                  start: intl.DateFormat(
                    'yyyy-MM-dd',
                    'en_US',
                  ).format(monthStart),
                  end: intl.DateFormat('yyyy-MM-dd', 'en_US').format(monthEnd),
                );
            if (response.isSuccessful && response.body != null) {
              await insightRepo.cacheInsight(
                'expense',
                'category',
                monthStart,
                monthEnd,
                response.body!
                    .map((InsightGroupEntry e) => e.toJson())
                    .toList(),
              );
            }
          }

          // Fetch income categories
          if (incomeCategories.isEmpty) {
            final Response<InsightGroup> response = await api
                .v1InsightIncomeCategoryGet(
                  start: intl.DateFormat(
                    'yyyy-MM-dd',
                    'en_US',
                  ).format(monthStart),
                  end: intl.DateFormat('yyyy-MM-dd', 'en_US').format(monthEnd),
                );
            if (response.isSuccessful && response.body != null) {
              await insightRepo.cacheInsight(
                'income',
                'category',
                monthStart,
                monthEnd,
                response.body!
                    .map((InsightGroupEntry e) => e.toJson())
                    .toList(),
              );
            }
          }
        } catch (e) {
          log.warning("Failed to prefetch category insights", e);
        }
      }

      // Prefetch last 3 months totals (for NetEarningsChart)
      final List<DateTime> lastMonths = <DateTime>[];
      for (int i = 0; i < 3; i++) {
        lastMonths.add(
          DateTime(now.year, now.month - i, (i == 0) ? now.day : 1),
        );
      }

      for (DateTime monthDate in lastMonths) {
        late DateTime start;
        late DateTime end;
        if (monthDate == lastMonths.first) {
          start = monthDate.copyWith(day: 1);
          end = monthDate;
        } else {
          start = monthDate;
          end = monthDate.copyWith(month: monthDate.month + 1, day: 0);
        }

        // Check if already cached
        final List<InsightTotalEntry> expenseTotal = await insightRepo.getTotal(
          'expense',
          start,
          end,
        );
        final List<InsightTotalEntry> incomeTotal = await insightRepo.getTotal(
          'income',
          start,
          end,
        );

        // Only fetch if not cached
        _diagSync.info(
          'prefetch totals $start..$end cached expense=${expenseTotal.length} '
          'income=${incomeTotal.length}',
        );
        if (expenseTotal.isEmpty || incomeTotal.isEmpty) {
          try {
            // Fetch expense total
            if (expenseTotal.isEmpty) {
              final Response<InsightTotal> response = await api
                  .v1InsightExpenseTotalGet(
                    start: intl.DateFormat('yyyy-MM-dd', 'en_US').format(start),
                    end: intl.DateFormat('yyyy-MM-dd', 'en_US').format(end),
                  );
              if (response.isSuccessful && response.body != null) {
                await insightRepo.cacheInsight(
                  'expense',
                  'total',
                  start,
                  end,
                  response.body!
                      .map((InsightTotalEntry e) => e.toJson())
                      .toList(),
                );
              }
            }

            // Fetch income total
            if (incomeTotal.isEmpty) {
              final Response<InsightTotal> response = await api
                  .v1InsightIncomeTotalGet(
                    start: intl.DateFormat('yyyy-MM-dd', 'en_US').format(start),
                    end: intl.DateFormat('yyyy-MM-dd', 'en_US').format(end),
                  );
              if (response.isSuccessful && response.body != null) {
                await insightRepo.cacheInsight(
                  'income',
                  'total',
                  start,
                  end,
                  response.body!
                      .map((InsightTotalEntry e) => e.toJson())
                      .toList(),
                );
              }
            }
          } catch (e) {
            log.warning(
              "Failed to prefetch monthly totals for ${start.toString()}",
              e,
            );
          }
        }
      }
    } catch (e) {
      log.warning("Failed to prefetch common insights", e);
      // Don't fail the entire sync if prefetch fails
    }
  }

  Future<void> _updateSyncMetadata(
    String entityType, {
    DateTime? lastDownloadSync,
    DateTime? lastUploadSync,
    DateTime? lastFullSync,
    DateTime? deltaCursor,
    bool? syncPaused,
    int? retryCount,
    DateTime? nextRetryAt,
    String? lastError,
    bool? credentialsValidated,
    bool? credentialsInvalid,
    bool clearError = false,
    bool clearDeltaCursor = false,
    _FullReadCheckpoint? fullReadCheckpoint,
    bool clearFullReadCheckpoint = false,
  }) async {
    final SyncMetadata? existing = await isar.syncMetadatas
        .filter()
        .entityTypeEqualTo(entityType)
        .findFirst();

    if (existing == null) {
      final SyncMetadata metadata = SyncMetadata()
        ..entityType = entityType
        ..lastDownloadSync = lastDownloadSync
        ..lastUploadSync = lastUploadSync
        ..lastFullSync = lastFullSync
        ..deltaCursor = clearDeltaCursor ? null : deltaCursor
        ..syncPaused = syncPaused ?? false
        ..retryCount = retryCount ?? 0
        ..nextRetryAt = nextRetryAt
        ..lastError = lastError
        ..credentialsValidated = credentialsValidated ?? false
        ..credentialsInvalid = credentialsInvalid ?? false;

      _applyCheckpoint(metadata, fullReadCheckpoint, clearFullReadCheckpoint);

      await isar.writeTxn(() async {
        await isar.syncMetadatas.put(metadata);
      });
    } else {
      if (lastDownloadSync != null) {
        existing.lastDownloadSync = lastDownloadSync;
      }
      if (lastUploadSync != null) {
        existing.lastUploadSync = lastUploadSync;
      }
      if (lastFullSync != null) {
        existing.lastFullSync = lastFullSync;
      }
      // Only an explicit flag clears the cursor, a null argument means "keep".
      if (clearDeltaCursor) {
        existing.deltaCursor = null;
      } else if (deltaCursor != null) {
        existing.deltaCursor = deltaCursor;
      }
      if (syncPaused != null) {
        existing.syncPaused = syncPaused;
      }
      if (retryCount != null) {
        existing.retryCount = retryCount;
      }
      if (nextRetryAt != null) {
        existing.nextRetryAt = nextRetryAt;
      }
      if (clearError || lastError != null) {
        existing.lastError = clearError ? null : lastError;
      }
      if (credentialsValidated != null) {
        existing.credentialsValidated = credentialsValidated;
      }
      if (credentialsInvalid != null) {
        existing.credentialsInvalid = credentialsInvalid;
      }
      _applyCheckpoint(existing, fullReadCheckpoint, clearFullReadCheckpoint);

      await isar.writeTxn(() async {
        await isar.syncMetadatas.put(existing);
      });
    }
  }

  /// Writes or clears the full read checkpoint on [metadata]; without either
  /// argument the stored checkpoint stays as it is.
  void _applyCheckpoint(
    SyncMetadata metadata,
    _FullReadCheckpoint? checkpoint,
    bool clear,
  ) {
    if (clear) {
      metadata
        ..fullReadNextPage = null
        ..fullReadStartedAt = null
        ..fullReadNewest = null
        ..fullReadHeldAt = null
        ..fullReadBlocked = false
        ..fullReadSeenIds = null;
    } else if (checkpoint != null) {
      metadata
        ..fullReadNextPage = checkpoint.nextPage
        ..fullReadStartedAt = checkpoint.startedAt
        ..fullReadNewest = checkpoint.newest
        ..fullReadHeldAt = checkpoint.heldAt
        ..fullReadBlocked = checkpoint.blocked
        ..fullReadSeenIds = checkpoint.seenIds.toList();
    }
  }

  /// Returns true if there is an unsynced pending change for this entity.
  /// Used to skip download overwrite when a local edit is queued.
  Future<bool> _hasPendingChange(String entityType, String entityId) async {
    final PendingChanges? pending = await isar.pendingChanges
        .filter()
        .entityTypeEqualTo(entityType)
        .entityIdEqualTo(entityId)
        .syncedEqualTo(false)
        .findFirst();
    return pending != null;
  }

  bool _disposed = false;

  @override
  void dispose() {
    if (_disposed) {
      return;
    }
    _disposed = true;
    _progressController?.close();
    super.dispose();
  }

  // Helper to check if disposed before notifying listeners
  // This prevents errors when async operations complete after disposal
  void _notifyListenersIfNotDisposed() {
    if (!_disposed) {
      notifyListeners();
    }
  }
}

/// What the server says about the delta sync, as far as it could be found out.
enum _IncrementalSupport {
  /// The server announced both features.
  announced,

  /// The server answered and does not announce both features.
  notAnnounced,

  /// The probe failed; nothing is known, so nothing may be concluded.
  unknown,
}

/// The transactions changed since a moment, as read from the server.
class _ChangedTransactions {
  const _ChangedTransactions({
    required this.rows,
    required this.total,
    required this.newest,
    this.stable = false,
  });

  final List<TransactionRead> rows;

  /// Total the server reported with the first page.
  final int? total;

  /// First (newest) row of the first page.
  final TransactionRead? newest;

  /// True when a follow-up request found the same total and newest row.
  final bool stable;

  _ChangedTransactions asStable() => _ChangedTransactions(
    rows: rows,
    total: total,
    newest: newest,
    stable: true,
  );
}

/// Works out where the delta cursor may move to after applying server changes.
///
/// The cursor is the newest server change that was applied, but it never moves
/// past a change that had to be skipped (a local edit is waiting to upload):
/// that change must be read again later.
class _CursorTracker {
  DateTime? _newest;
  DateTime? _heldAt;
  bool _blocked = false;

  _CursorTracker();

  _CursorTracker.restored({
    DateTime? newest,
    DateTime? heldAt,
    bool blocked = false,
  }) : _newest = newest,
       _heldAt = heldAt,
       _blocked = blocked;

  DateTime? get newest => _newest;
  DateTime? get heldAt => _heldAt;
  bool get blocked => _blocked;

  /// A server change (updated or deleted moment) that was read.
  void seen(DateTime? at) {
    if (at != null && (_newest == null || at.isAfter(_newest!))) {
      _newest = at;
    }
  }

  /// A server change that was not applied. Without a moment the cursor cannot
  /// be placed before it, so it must not move at all.
  void hold(DateTime? at) {
    if (at == null) {
      _blocked = true;
    } else if (_heldAt == null || at.isBefore(_heldAt!)) {
      _heldAt = at;
    }
  }

  /// The cursor to store, or [previous] when it must stay where it was.
  DateTime? resolve({DateTime? previous}) {
    if (_blocked) {
      return previous;
    }
    DateTime? candidate = _newest ?? previous;
    if (_heldAt != null &&
        (candidate == null || _heldAt!.isBefore(candidate))) {
      candidate = _heldAt;
    }
    return candidate;
  }
}

/// Where an interrupted full read of the transactions stopped.
class _FullReadCheckpoint {
  const _FullReadCheckpoint({
    required this.nextPage,
    required this.startedAt,
    required this.newest,
    required this.heldAt,
    required this.blocked,
    required this.seenIds,
  });

  factory _FullReadCheckpoint.of({
    required int nextPage,
    required DateTime startedAt,
    required _CursorTracker tracker,
    required Set<String> seenIds,
  }) => _FullReadCheckpoint(
    nextPage: nextPage,
    startedAt: startedAt,
    newest: tracker.newest,
    heldAt: tracker.heldAt,
    blocked: tracker.blocked,
    seenIds: seenIds,
  );

  /// The checkpoint stored in [metadata], or null when there is none.
  static _FullReadCheckpoint? from(SyncMetadata? metadata) {
    final int? nextPage = metadata?.fullReadNextPage;
    final DateTime? startedAt = metadata?.fullReadStartedAt;
    if (metadata == null || nextPage == null || startedAt == null) {
      return null;
    }
    return _FullReadCheckpoint(
      nextPage: nextPage,
      startedAt: startedAt.toUtc(),
      newest: metadata.fullReadNewest,
      heldAt: metadata.fullReadHeldAt,
      blocked: metadata.fullReadBlocked,
      seenIds: (metadata.fullReadSeenIds ?? const <String>[]).toSet(),
    );
  }

  final int nextPage;
  final DateTime startedAt;
  final DateTime? newest;
  final DateTime? heldAt;
  final bool blocked;
  final Set<String> seenIds;

  _CursorTracker tracker() =>
      _CursorTracker.restored(newest: newest, heldAt: heldAt, blocked: blocked);
}
