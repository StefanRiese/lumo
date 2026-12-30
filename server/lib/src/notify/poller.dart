import 'dart:async';

import '../caseda/caseda.dart';
import '../models/models.dart';
import '../sph/sph_service.dart';
import '../storage/portal_state.dart';
import '../storage/settings_store.dart';
import '../sync/sync_service.dart';
import 'change_detector.dart';
import 'notifier.dart';

/// What to watch.
enum WatchKind {
  substitutions,
  homework,
  grades;

  static WatchKind? parse(String s) {
    for (final k in values) {
      if (k.name == s.trim().toLowerCase()) return k;
    }
    return null;
  }
}

/// What to notify about; schedule and active hours come from [SyncConfig].
class PollerConfig {
  final Set<WatchKind> kinds;
  final bool includeGradeValues;

  /// Notify when a sync task keeps failing ([Poller.failureAlertAfter]
  /// times in a row), e.g. because the portal changed its pages.
  final bool alertOnFailures;

  /// Notify when the school meals balance falls below [balanceWarningCents].
  final bool alertOnLowBalance;
  final int balanceWarningCents;

  const PollerConfig({
    this.kinds = const {
      WatchKind.substitutions,
      WatchKind.homework,
      WatchKind.grades,
    },
    this.includeGradeValues = false,
    this.alertOnFailures = false,
    this.alertOnLowBalance = false,
    this.balanceWarningCents = 1000,
  });

  /// Something is to be notified about.
  bool get isActive => kinds.isNotEmpty || alertOnFailures || alertOnLowBalance;

  /// Names of everything that is notified about: the watched kinds, `balance`
  /// and `errors`.
  List<String> get names => [
    for (final k in kinds) k.name,
    if (alertOnLowBalance) 'balance',
    if (alertOnFailures) 'errors',
  ];

  /// The `NOTIFY` setting value.
  String get notifyValue => names.join(',');
}

/// Status of one watched kind (persisted in the database).
class PollStatus {
  final DateTime? lastRun;
  final DateTime? lastSuccess;
  final String? lastError;
  final int sent;
  final bool baseline;

  const PollStatus({
    this.lastRun,
    this.lastSuccess,
    this.lastError,
    this.sent = 0,
    this.baseline = false,
  });

  factory PollStatus.fromJson(Map<String, Object?>? j) {
    if (j == null) return const PollStatus();
    DateTime? d(Object? v) =>
        v is String ? DateTime.tryParse(v)?.toLocal() : null;
    return PollStatus(
      lastRun: d(j['lastRun']),
      lastSuccess: d(j['lastSuccess']),
      lastError: j['lastError'] as String?,
      sent: (j['sent'] as num?)?.toInt() ?? 0,
      baseline: j['baseline'] == true,
    );
  }

  Map<String, Object?> toJson() => {
    'lastRun': lastRun?.toUtc().toIso8601String(),
    'lastSuccess': lastSuccess?.toUtc().toIso8601String(),
    'lastError': lastError,
    'sent': sent,
    'baseline': baseline,
  };
}

/// Detects new items in the data of the [SyncService] and sends
/// notifications.
///
/// - the first successful run per kind only records the current state
/// - an item is marked as seen only after its notification was sent, so
///   failed deliveries are retried on the next run
class Poller {
  final SyncService sync;
  final PortalState db;
  final Notifier notifier;

  /// False while no device is registered: the notifications are only recorded
  /// (see [LoggingNotifier]), nothing is sent.
  bool get delivers => notifier.delivers;
  final PollerConfig config;
  final void Function(String message) log;
  final DateTime Function() _now;

  /// Permanent filter of the substitution plan (own classes); null = all.
  final SubstitutionFilter Function()? substitutionFilter;

  int _sentTotal = 0;

  /// Failing sync tasks whose alert was sent; cleared by the next success.
  final _alerted = <SyncTask>{};

  /// A sync task that failed this many times in a row is reported (the same
  /// point at which the status LED turns red).
  static const failureAlertAfter = 3;

  /// Forgotten fingerprints are pruned after this time.
  static const _retention = Duration(days: 90);

  Poller({
    required this.sync,
    required this.db,
    required this.notifier,
    this.config = const PollerConfig(),
    this.substitutionFilter,
    void Function(String message)? log,
    DateTime Function()? now,
  }) : log = log ?? ((_) {}),
       _now = now ?? DateTime.now {
    sync.addListener(_onData);
    sync.addFailureListener(_onFailure);
  }

  static SyncTask taskFor(WatchKind kind) => switch (kind) {
    WatchKind.substitutions => SyncTask.substitutions,
    WatchKind.homework => SyncTask.homework,
    WatchKind.grades => SyncTask.lessons,
  };

  static WatchKind? _kindFor(SyncTask task) => switch (task) {
    SyncTask.substitutions || SyncTask.untis => WatchKind.substitutions,
    SyncTask.homework => WatchKind.homework,
    SyncTask.lessons => WatchKind.grades,
    _ => null,
  };

  PollStatus status(WatchKind kind) =>
      PollStatus.fromJson(db.getJson('poll:${kind.name}'));

  /// Next scheduled check of [kind] (the sync of its data).
  DateTime nextRun(WatchKind kind) => sync.nextRun(taskFor(kind));

  /// Syncs the given kinds (all configured kinds by default) now and returns
  /// the number of notifications sent.
  Future<int> runNow([Iterable<WatchKind>? kinds]) async {
    final before = _sentTotal;
    await sync.refreshNow([
      for (final k in (kinds ?? config.kinds)) taskFor(k),
    ]);
    return _sentTotal - before;
  }

  Future<void> _onData(SyncTask task, Object? data) async {
    _alerted.remove(task); // the task works again
    if (data is MealsSnapshot) await _checkBalance(data.balanceCents);
    if (task == SyncTask.lessons &&
        data is LessonsSnapshot &&
        config.kinds.contains(WatchKind.homework)) {
      _sentTotal += await _processAllHomework(data.allHomework);
    }
    final kind = _kindFor(task);
    if (kind == null || !config.kinds.contains(kind)) return;
    // WebUntis task: null until the Schulportal plan is known.
    if (data == null) return;
    final seen = db.seen(kind.name);
    final detection = switch (kind) {
      WatchKind.substitutions => detectSubstitutions(
        data as List<SubstitutionDay>,
        seen,
        _now(),
        include: substitutionFilter?.call().matches,
        acceptLegacy: db.getJson(_fingerprintKey) == null,
      ),
      WatchKind.homework => detectHomework(data as List<Homework>, {
        ...seen,
        ...db.seen(_allHomeworkStore),
      }),
      WatchKind.grades => detectGrades(
        (data as LessonsSnapshot).grades,
        seen,
        includeValues: config.includeGradeValues,
      ),
    };
    _sentTotal += await _process(kind, detection);
    if (kind == WatchKind.substitutions &&
        db.getJson(_fingerprintKey) == null) {
      db.setJson(_fingerprintKey, {'version': 2});
    }
  }

  /// Set once all known substitutions have fingerprints with the class.
  static const _fingerprintKey = 'poll:substitutions:fingerprints';

  static const _balanceKey = 'poll:balance';

  /// One notification each time the balance falls below the limit; a balance
  /// at or above it re-arms the alert. While no device is registered it is
  /// only recorded, once, and sent when there is one. A failed delivery is
  /// tried again at the next sync.
  Future<void> _checkBalance(int? cents) async {
    if (cents == null) return; // not found on the page: nothing known
    final state = db.getJson(_balanceKey);
    if (!config.alertOnLowBalance || cents >= config.balanceWarningCents) {
      if (state?['low'] == true) db.setJson(_balanceKey, {'low': false});
      return;
    }
    final delivers = notifier.delivers;
    if (state?['low'] == true && (state?['delivered'] == true || !delivers)) {
      return;
    }
    try {
      await notifier.send(
        lowBalanceNotification(cents, config.balanceWarningCents),
      );
      db.setJson(_balanceKey, {'low': true, 'delivered': delivers});
      if (delivers) _sentTotal++;
      log('notify balance: below the limit');
    } on NotifyException catch (e) {
      log('notify balance failed: ${e.message}');
    }
  }

  /// Seen store of the full homework list (course page sync).
  static const _allHomeworkStore = 'homeworkall';

  /// The full homework list also reaches entries the overview does not show
  /// (older lesson entries, courses without a current entry). Own store and
  /// baseline; what the overview already announced is not announced again.
  Future<int> _processAllHomework(List<Homework> all) async {
    final started = _now();
    final statusKey = 'poll:$_allHomeworkStore';
    final previous = PollStatus.fromJson(db.getJson(statusKey));
    final detection = detectHomework(all, {
      ...db.seen(WatchKind.homework.name),
      ...db.seen(_allHomeworkStore),
    });
    var sent = 0;
    String? error;
    if (!previous.baseline) {
      db.markSeen(_allHomeworkStore, detection.current, started);
      log(
        'poll homework (all): baseline recorded '
        '(${detection.current.length} items, no notifications)',
      );
    } else {
      for (final p in detection.pending) {
        try {
          await notifier.send(p.notification);
          db.markSeen(_allHomeworkStore, p.fingerprints, started);
          sent++;
          log('notify homework: ${p.notification.title}');
        } on NotifyException catch (e) {
          error = 'Senden fehlgeschlagen: ${e.message}';
          log('notify homework failed: ${e.message}');
          break;
        }
      }
      final pendingFps = {for (final p in detection.pending) ...p.fingerprints};
      db.markSeen(
        _allHomeworkStore,
        detection.current.difference(pendingFps),
        started,
      );
    }
    db.pruneSeen(
      _allHomeworkStore,
      detection.current,
      started.subtract(_retention),
    );
    db.setJson(
      statusKey,
      PollStatus(
        lastRun: started,
        lastSuccess: started,
        lastError: error,
        sent: previous.sent + sent,
        baseline: true,
      ).toJson(),
    );
    if (sent > 0 || error != null) {
      final homework = status(WatchKind.homework);
      _save(
        WatchKind.homework,
        PollStatus(
          lastRun: homework.lastRun,
          lastSuccess: homework.lastSuccess,
          lastError: error ?? homework.lastError,
          sent: homework.sent + sent,
          baseline: homework.baseline,
        ),
      );
    }
    return sent;
  }

  static const _taskLabels = {
    SyncTask.account: 'Konto',
    SyncTask.timetable: 'Stundenplan',
    SyncTask.substitutions: 'Vertretungen',
    SyncTask.homework: 'Hausaufgaben',
    SyncTask.calendar: 'Kalender',
    SyncTask.lessons: 'Kurse und Noten',
    SyncTask.meals: 'Schulessen',
    SyncTask.untis: 'WebUntis',
  };

  /// Sends one notification when [task] has failed [failureAlertAfter] times
  /// in a row (not again for every further retry). A failed delivery is tried
  /// again at the next failure. A rejected login is reported at once: it is
  /// not tried again soon.
  Future<void> _alertFailure(SyncTask task, Object error) async {
    final failures = sync.status(task).failures;
    final rejected = sync.loginPaused(task);
    if (failures < failureAlertAfter && !rejected) return;
    if (!_alerted.add(task)) return;
    try {
      await notifier.send(
        AppNotification(
          title: 'Abgleich fehlgeschlagen: ${_taskLabels[task] ?? task.name}',
          message: rejected
              ? '${SyncService.describeError(error)}. Bitte die Zugangsdaten in '
                    'den Einstellungen prüfen.'
              : '${SyncService.describeError(error)} ($failures Versuche in '
                    'Folge). Details: Einstellungen → Entwickler.',
          priority: 4,
          clickPath: rejected
              ? '/einstellungen?tab=konto'
              : '/einstellungen?tab=entwickler',
        ),
      );
      log('notify errors: ${task.name} failed $failures times in a row');
    } on NotifyException catch (e) {
      _alerted.remove(task);
      log('notify errors failed: ${e.message}');
    }
  }

  void _onFailure(SyncTask task, Object error) {
    if (config.alertOnFailures) _alertFailure(task, error).ignore();
    final kind = _kindFor(task);
    if (kind == null || !config.kinds.contains(kind)) return;
    final previous = status(kind);
    _save(
      kind,
      PollStatus(
        lastRun: _now(),
        lastSuccess: previous.lastSuccess,
        lastError: SyncService.describeError(error),
        sent: previous.sent,
        baseline: previous.baseline,
      ),
    );
  }

  Future<int> _process(WatchKind kind, Detection detection) async {
    final started = _now();
    final previous = status(kind);
    var sent = 0;
    String? error;
    if (!previous.baseline) {
      db.markSeen(kind.name, detection.current, started);
      log(
        'poll ${kind.name}: baseline recorded '
        '(${detection.current.length} items, no notifications)',
      );
    } else {
      for (final p in detection.pending) {
        try {
          await notifier.send(p.notification);
          db.markSeen(kind.name, p.fingerprints, started);
          sent++;
          log('notify ${kind.name}: ${p.notification.title}');
        } on NotifyException catch (e) {
          error = 'Senden fehlgeschlagen: ${e.message}';
          log('notify ${kind.name} failed: ${e.message}');
          break; // retry the rest on the next run
        }
      }
      // Items that need no notification (e.g. homework already done).
      final pendingFps = {for (final p in detection.pending) ...p.fingerprints};
      db.markSeen(kind.name, detection.current.difference(pendingFps), started);
    }
    db.pruneSeen(kind.name, detection.current, started.subtract(_retention));

    _save(
      kind,
      PollStatus(
        lastRun: started,
        lastSuccess: started,
        lastError: error,
        sent: previous.sent + sent,
        baseline: true,
      ),
    );
    return sent;
  }

  void _save(WatchKind kind, PollStatus s) =>
      db.setJson('poll:${kind.name}', s.toJson());
}
