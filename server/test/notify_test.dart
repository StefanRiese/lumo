import 'dart:convert';
import 'dart:io';

import 'package:liblanis/liblanis.dart' as lanis;
import 'package:lumo_server/lumo_server.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import 'support/fake_gateway.dart';

class RecordingNotifier implements Notifier {
  final sent = <AppNotification>[];
  int failNext = 0;

  @override
  String get description => 'test';

  @override
  bool delivers = true;

  @override
  Future<void> send(AppNotification n) async {
    if (failNext > 0) {
      failNext--;
      throw const NotifyException('down');
    }
    sent.add(n);
  }
}

Substitution sub(String period, {String? type = 'Vertretung', String? room}) =>
    Substitution(period: period, type: type, subject: 'Mathe', room: room);

void main() {
  final now = DateTime(2026, 11, 9, 10);

  group('AppDatabase', () {
    test('seen, prune, meta and sessions', () {
      final db = AppDatabase.inMemory();
      db.markSeen('k', {'a', 'b'}, DateTime(2026, 1, 1));
      db.markSeen('k', {'b', 'c'}, now);
      expect(db.seen('k'), {'a', 'b', 'c'});
      expect(db.seen('other'), isEmpty);

      db.pruneSeen('k', {'b'}, DateTime(2026, 6, 1));
      expect(db.seen('k'), {'b', 'c'}, reason: 'a is old and gone');

      db.setJson('x', {'n': 1});
      expect(db.getJson('x'), {'n': 1});
      expect(db.getMeta('missing'), isNull);

      db.saveSession('tok', DateTime(2026, 12, 1));
      expect(db.sessionExpiry('tok'), DateTime(2026, 12, 1));
      db.purgeSessions(DateTime(2027, 1, 1));
      expect(db.sessionExpiry('tok'), isNull);
      db.close();
    });

    test('survives reopening a file', () {
      final dir = Directory.systemTemp.createTempSync('sph_db_');
      try {
        var db = AppDatabase.open('${dir.path}/t.db');
        db.markSeen('k', {'x'}, now);
        db.close();
        db = AppDatabase.open('${dir.path}/t.db');
        expect(db.seen('k'), {'x'});
        db.close();
      } finally {
        dir.deleteSync(recursive: true);
      }
    });
  });

  test('SessionStore with database survives restart, stores hashed token', () {
    final db = AppDatabase.inMemory();
    var t = now;
    final first = SessionStore(database: db, now: () => t);
    final token = first.create();
    expect(db.sessionExpiry(token), isNotNull);

    final second = SessionStore(database: db, now: () => t); // "restart"
    expect(second.validate(token), isTrue);
    second.revoke(token);
    expect(SessionStore(database: db, now: () => t).validate(token), isFalse);

    final expiring = SessionStore(
      database: db,
      ttl: const Duration(days: 1),
      now: () => t,
    );
    final tok2 = expiring.create();
    t = t.add(const Duration(days: 2));
    expect(SessionStore(database: db, now: () => t).validate(tok2), isFalse);
  });

  group('change detection', () {
    final days = [
      SubstitutionDay(
        date: DateTime(2026, 11, 8),
        entries: [sub('1')],
        notices: const [],
      ),
      SubstitutionDay(
        date: DateTime(2026, 11, 10),
        entries: [
          sub('3 - 4', room: 'A1'),
          sub('6', type: 'Entfall'),
        ],
        notices: const [],
      ),
    ];

    test('substitutions: one notification per day, past days ignored', () {
      final d = detectSubstitutions(days, {}, now);
      expect(d.current, hasLength(2));
      final n = d.pending.single.notification;
      expect(n.title, '2 Vertretungen morgen (Di, 10.11.)');
      expect(
        n.message,
        '3–4. Std. Mathe: Vertretung · Raum A1\n6. Std. Mathe: Entfall',
      );
      expect(n.priority, 4);
      expect(n.clickPath, '/vertretungen');
    });

    test('substitutions: seen entries are not reported, changes are', () {
      final first = detectSubstitutions(days, {}, now);
      expect(detectSubstitutions(days, first.current, now).pending, isEmpty);

      final changed = [
        SubstitutionDay(
          date: DateTime(2026, 11, 10),
          entries: [
            sub('3 - 4', room: 'B2'),
            sub('6', type: 'Entfall'),
          ],
          notices: const [],
        ),
      ];
      final d = detectSubstitutions(changed, first.current, now);
      expect(d.pending.single.notification.message, contains('Raum B2'));
      expect(d.pending.single.fingerprints, hasLength(1));
    });

    test('substitutions: only included entries are notified', () {
      final day = SubstitutionDay(
        date: DateTime(2026, 11, 10),
        entries: [
          const Substitution(period: '1', subject: 'M', className: '05eG'),
          const Substitution(period: '2', subject: 'D', className: '07aG'),
        ],
        notices: const [],
      );
      const filter = SubstitutionFilter(classes: ['05eG']);
      final d = detectSubstitutions([day], {}, now, include: filter.matches);
      expect(d.current, hasLength(2), reason: 'both are recorded as seen');
      expect(d.pending.single.notification.title, contains('Vertretung'));
      expect(d.pending.single.fingerprints, hasLength(1));
    });

    test('substitutions: the same line of another class is its own entry', () {
      List<SubstitutionDay> plan(List<String> classes) => [
        SubstitutionDay(
          date: DateTime(2026, 11, 10),
          entries: [
            for (final c in classes)
              Substitution(period: '1', type: 'Entfall', className: c),
          ],
          notices: const [],
        ),
      ];
      const filter = SubstitutionFilter(classes: ['05eG']);
      final first = detectSubstitutions(
        plan(['07aG']),
        {},
        now,
        include: filter.matches,
      );
      expect(first.pending, isEmpty);
      final d = detectSubstitutions(
        plan(['07aG', '05eG']),
        first.current,
        now,
        include: filter.matches,
      );
      expect(d.pending, hasLength(1));
      // Only written differently: nothing new.
      expect(
        detectSubstitutions(plan(['5eG']), d.current, now).pending,
        isEmpty,
      );
    });

    test('substitutions: old fingerprints count only when asked for', () {
      final old = {
        for (final s in days.last.entries)
          fingerprint([
            'sub', '2026-11-10', s.period, s.subject, s.previousSubject, //
            s.type, s.substitute, s.room, s.note,
          ]),
      };
      final update = detectSubstitutions(days, old, now, acceptLegacy: true);
      expect(update.pending, isEmpty);
      expect(update.current, hasLength(2));
      expect(detectSubstitutions(days, old, now).pending, isNotEmpty);
    });

    test('days are counted by the calendar when the clock changes', () {
      // Europe: 29.03.2026 has 23 hours, 25.10.2026 has 25.
      for (final (d, t) in [
        (DateTime(2026, 3, 29), DateTime(2026, 3, 30)),
        (DateTime(2026, 10, 25), DateTime(2026, 10, 26)),
      ]) {
        expect(daysBetween(d, t), 1);
        expect(daysBetween(t, d), -1);
        expect(addDays(d, 1), t);
        final n = detectSubstitutions(
          [
            SubstitutionDay(date: t, entries: [sub('1')], notices: const []),
          ],
          {},
          d.add(const Duration(hours: 12)),
        ).pending.single.notification;
        expect(n.title, startsWith('Vertretung morgen'));
      }
    });

    test('SubstitutionFilter matching', () {
      Substitution s(String? klasse, [String? type]) =>
          Substitution(period: '1', className: klasse, type: type);
      const f = SubstitutionFilter(classes: ['05eG']);
      expect(SubstitutionFilter.classesOf('05kF?05aG, 05eG'), [
        '05kF',
        '05aG',
        '05eG',
      ]);
      expect(f.matches(s('05aG, 05eG')), isTrue);
      expect(f.matches(s('05kF?05eg')), isTrue);
      expect(f.matches(s('5eG')), isTrue, reason: 'as in WebUntis');
      expect(
        const SubstitutionFilter(classes: ['5eG']).matches(s('05eG')),
        isTrue,
      );
      expect(f.matches(s('05e')), isFalse);
      expect(f.matches(s(null, 'Pausenaufsicht')), isFalse);
      expect(
        const SubstitutionFilter(
          classes: ['05eG'],
          showUnassigned: true,
        ).matches(s(null)),
        isTrue,
      );
      const types = SubstitutionFilter(hiddenTypes: ['Betreuung']);
      expect(types.matches(s('07aG', 'betreuung')), isFalse);
      expect(types.matches(s('07aG', 'Vertretung')), isTrue);
      expect(const SubstitutionFilter().isActive, isFalse);
    });

    test('plainText strips markup and decodes entities', () {
      expect(
        plainText('Aufgabe&nbsp;1 &amp; 2<br>S. 12<br/><b>bis Freitag</b>'),
        'Aufgabe 1 & 2\nS. 12\nbis Freitag',
      );
      final d = detectHomework([
        const Homework(
          courseId: 'c',
          courseName: 'Deutsch',
          entryId: 'x',
          date: null,
          topic: null,
          description: 'Lesen &amp; zusammenfassen<br>S. 3',
          done: false,
        ),
      ], {});
      expect(
        d.pending.single.notification.message,
        'Lesen & zusammenfassen\nS. 3',
      );
    });

    test('homework: new open items only, done flag ignored', () {
      Homework hw(String id, {bool done = false}) => Homework(
        courseId: 'c1',
        courseName: 'Mathe',
        entryId: id,
        date: null,
        topic: 'Brüche',
        description: 'S. 12',
        done: done,
      );
      final d = detectHomework([hw('1'), hw('2', done: true)], {});
      expect(d.pending.single.notification.title, 'Hausaufgabe Mathe');
      expect(d.pending.single.notification.message, 'Brüche:\nS. 12');
      expect(d.pending.single.notification.clickPath, '/hausaufgaben');

      final again = detectHomework([hw('1', done: true)], d.current);
      expect(again.pending, isEmpty, reason: 'marking as done is no news');
    });

    CourseGrades course(String id, List<Grade> grades) => CourseGrades(
      course: Course(id: id, name: 'Kurs $id', teachers: const []),
      grades: grades,
      exams: const [],
    );

    test('grades: mark hidden by default, shown when enabled', () {
      final c = [
        course('1', [
          const Grade(name: 'Test', date: '01.10.2026', mark: '2+'),
        ]),
      ];
      final hidden = detectGrades(c, {}).pending.single.notification;
      expect(hidden.title, 'Neue Note: Kurs 1');
      expect(hidden.message, 'Test (01.10.2026)');
      expect(hidden.message, isNot(contains('2+')));

      final shown = detectGrades(
        c,
        {},
        includeValues: true,
      ).pending.single.notification;
      expect(shown.message, 'Test (01.10.2026) → 2+');
    });

    test('many new grades → ONE notification with all of them', () {
      final many = [
        course('1', [
          for (var i = 0; i < 6; i++)
            Grade(name: 'T$i', date: '0$i.10.2026', mark: '1'),
        ]),
        course('2', [
          for (var i = 0; i < 4; i++) Grade(name: 'K$i', date: '', mark: '2'),
        ]),
      ];
      final d = detectGrades(many, {});
      final n = d.pending.single.notification;
      expect(n.title, '10 neue Noten');
      expect(d.pending.single.fingerprints, hasLength(10));
      expect(
        n.message,
        startsWith('Kurs 1:\nT0 (00.10.2026)\nT1 (01.10.2026)'),
      );
      expect(n.message, contains('T5 (05.10.2026)\n\nKurs 2:\nK0\nK1'));
      expect(n.message, endsWith('K3'));
      expect(n.message, isNot(contains('Details in der App')));
      expect(n.message, isNot(contains('→')), reason: 'marks stay hidden');
      // ...and the marks only when enabled.
      final shown = detectGrades(many, {}, includeValues: true);
      expect(shown.pending.single.notification.message, contains('K3 → 2'));
    });

    test('many new homework entries → ONE notification with all of them', () {
      final items = [
        for (var i = 0; i < 9; i++)
          Homework(
            courseId: 'c$i',
            courseName: 'Fach $i',
            entryId: 'e$i',
            date: null,
            topic: 'Thema $i',
            description: '<p>Aufgabe <b>$i</b></p>',
            done: false,
          ),
      ];
      final d = detectHomework(items, {});
      final n = d.pending.single.notification;
      expect(n.title, '9 neue Hausaufgaben');
      expect(d.pending.single.fingerprints, hasLength(9));
      for (var i = 0; i < 9; i++) {
        expect(n.message, contains('Fach $i\nThema $i:\nAufgabe $i'));
      }
      expect(n.clickPath, '/hausaufgaben');
    });

    test('many new substitutions → ONE notification, grouped by day', () {
      final many = [
        SubstitutionDay(
          date: DateTime(2026, 11, 9),
          entries: [for (var i = 1; i <= 5; i++) sub('$i', room: 'R$i')],
          notices: const [],
        ),
        SubstitutionDay(
          date: DateTime(2026, 11, 10),
          entries: [for (var i = 1; i <= 4; i++) sub('$i', type: 'Entfall')],
          notices: const [],
        ),
      ];
      final d = detectSubstitutions(many, {}, now);
      final n = d.pending.single.notification;
      expect(n.title, '9 neue Vertretungen');
      expect(d.pending.single.fingerprints, hasLength(9));
      expect(n.message, startsWith('heute (Mo, 09.11.):\n1. Std. Mathe'));
      expect(
        n.message,
        contains(
          '5. Std. Mathe: Vertretung · Raum R5\n\nmorgen (Di, 10.11.):\n1. Std. Mathe: Entfall',
        ),
      );
      expect(n.priority, 4);
      expect(n.message, isNot(contains('Details in der App')));
    });

    test('up to the limit the notifications stay separate', () {
      final eight = [
        course('1', [
          for (var i = 0; i < maxNotificationsPerRun; i++)
            Grade(name: 'T$i', date: '', mark: '1'),
        ]),
      ];
      expect(
        detectGrades(eight, {}).pending.single.notification.title,
        '8 neue Noten: Kurs 1',
      );
    });

    test('a combined message stays below the size limit of push services', () {
      final items = [
        for (var i = 0; i < 20; i++)
          Homework(
            courseId: 'c$i',
            courseName: 'Fach $i',
            entryId: 'e$i',
            date: null,
            topic: null,
            description: 'ä' * 600,
            done: false,
          ),
      ];
      final d = detectHomework(items, {});
      final n = d.pending.single.notification;
      expect(utf8.encode(n.message).length, lessThanOrEqualTo(3500));
      expect(n.message, startsWith('Fach 0\n'));
      expect(
        n.message,
        matches(RegExp(r'… und \d+ weitere, Details in der App\.$')),
      );
      expect(
        d.pending.single.fingerprints,
        hasLength(20),
        reason: 'all count as notified',
      );
    });
  });

  group('Poller', () {
    late FakeGateway gw;
    late SphService service;
    late AppDatabase db;
    late RecordingNotifier notifier;
    late SyncService sync;
    late Poller poller;
    late DateTime clock;

    setUp(() {
      clock = now;
      gw = FakeGateway();
      service = SphService(gw, now: () => clock);
      db = AppDatabase.inMemory();
      notifier = RecordingNotifier();
      sync = SyncService(
        service: service,
        cache: Api.createCache(now: () => clock),
        db: db,
        config: const SyncConfig(pause: Duration.zero),
        now: () => clock,
      );
      poller = Poller(sync: sync, db: db, notifier: notifier, now: () => clock);
    });

    tearDown(() async {
      await sync.stop();
      await service.dispose();
      db.close();
    });

    test('first run records baseline without notifications', () async {
      expect(await poller.runNow(), 0);
      expect(notifier.sent, isEmpty);
      for (final k in WatchKind.values) {
        expect(poller.status(k).baseline, isTrue);
        expect(poller.status(k).lastError, isNull);
      }
    });

    test('the update to fingerprints with class announces nothing', () async {
      await poller.runNow([WatchKind.substitutions]);
      const marker = 'poll:substitutions:fingerprints';
      expect(db.getJson(marker), isNotNull);

      // State of version 0.32: old fingerprints, no marker.
      final days = await service.substitutions();
      final old = AppDatabase.inMemory()
        ..setJson('poll:substitutions', db.getJson('poll:substitutions')!)
        ..markSeen('substitutions', [
          for (final d in days)
            for (final s in d.entries)
              fingerprint([
                'sub', d.date.toIso8601String().substring(0, 10), //
                s.period, s.subject, s.previousSubject, s.type,
                s.substitute, s.room, s.note,
              ]),
        ], clock);
      final sync2 = SyncService(
        service: service,
        cache: Api.createCache(now: () => clock),
        db: old,
        config: const SyncConfig(pause: Duration.zero),
        now: () => clock,
      );
      final updated = Poller(
        sync: sync2,
        db: old,
        notifier: notifier,
        now: () => clock,
      );
      expect(await updated.runNow([WatchKind.substitutions]), 0);
      expect(await updated.runNow([WatchKind.substitutions]), 0);
      expect(old.getJson(marker), isNotNull);
      await sync2.stop();
      old.close();
    });

    test('new homework and grades are notified once', () async {
      await poller.runNow();
      gw.lessonsData.first.currentEntry!.homework =
          sampleLessons().first.currentEntry!.homework!
            ..description = 'Neu: S. 99';
      expect(await poller.runNow([WatchKind.homework]), 1);
      expect(notifier.sent.single.message, contains('S. 99'));

      expect(await poller.runNow([WatchKind.homework]), 0, reason: 'seen');
    });

    test('homework only in the course history is notified once', () async {
      await poller.runNow();
      await sync.refreshNow([SyncTask.lessons]); // baseline of the full list
      expect(notifier.sent, isEmpty);

      gw.olderEntries['100'] = [
        lanis.CurrentEntry(
          entryID: 'old1',
          files: [],
          uploads: [],
          topicTitle: 'Alt',
          topicDate: DateTime(2026, 11, 5),
          homework: lanis.Homework(
            description: 'Nachtrag S. 7',
            homeWorkDone: false,
          ),
        ),
      ];
      await sync.refreshNow([SyncTask.lessons]);
      expect(notifier.sent, hasLength(1));
      expect(notifier.sent.single.message, contains('Nachtrag S. 7'));
      expect(poller.status(WatchKind.homework).sent, 1);

      await sync.refreshNow([SyncTask.lessons]);
      await sync.refreshNow([SyncTask.homework]);
      expect(notifier.sent, hasLength(1), reason: 'announced once');
    });

    test('homework the overview announced is not announced again', () async {
      await poller.runNow();
      await sync.refreshNow([SyncTask.lessons]);
      gw.lessonsData.first.currentEntry!.homework!.description = 'Neu';
      await sync.refreshNow([SyncTask.homework]);
      expect(notifier.sent, hasLength(1));
      await sync.refreshNow([SyncTask.lessons]);
      expect(notifier.sent, hasLength(1));
    });

    test('also notifies for data synced in the background', () async {
      await poller.runNow();
      gw.lessonsData.first.currentEntry!.homework!.description = 'Neu';
      await sync.refreshNow([SyncTask.homework]);
      expect(notifier.sent, hasLength(1));
    });

    test('failed delivery is retried on the next run', () async {
      await poller.runNow();
      gw.lessonsData.first.currentEntry!.homework!.description = 'Neu';
      notifier.failNext = 1;
      expect(await poller.runNow([WatchKind.homework]), 0);
      expect(
        poller.status(WatchKind.homework).lastError,
        'Senden fehlgeschlagen: down',
      );
      expect(await poller.runNow([WatchKind.homework]), 1);
      expect(poller.status(WatchKind.homework).lastError, isNull);
    });

    test('portal errors are recorded, no notifications', () async {
      await poller.runNow();
      await service.logout();
      gw.loginErrors.add(const SphUnavailableException('down'));
      expect(await poller.runNow([WatchKind.substitutions]), 0);
      expect(
        poller.status(WatchKind.substitutions).lastError,
        'Schulportal nicht erreichbar',
      );
    });

    test('next check follows the sync schedule', () async {
      await poller.runNow();
      expect(
        poller.nextRun(WatchKind.homework),
        now.add(const Duration(minutes: 15)),
      );
      expect(
        poller.nextRun(WatchKind.grades),
        now.add(const Duration(hours: 2)),
      );
    });
  });

  group('failure alerts', () {
    late FakeGateway gw;
    late SphService service;
    late AppDatabase db;
    late RecordingNotifier notifier;
    late SyncService sync;

    Poller create({required bool alert}) => Poller(
      sync: sync,
      db: db,
      notifier: notifier,
      config: PollerConfig(kinds: const {}, alertOnFailures: alert),
      now: () => now,
    );

    /// Lets the homework sync fail [times] times (the portal is down).
    Future<void> fail(int times) async {
      await service.logout();
      gw.loginErrors.addAll(
        List.filled(times, const SphUnavailableException('down')),
      );
      for (var i = 0; i < times; i++) {
        await sync.refreshNow([SyncTask.homework]);
      }
      await Future<void>.delayed(Duration.zero); // the alert is sent unawaited
    }

    setUp(() {
      gw = FakeGateway();
      service = SphService(gw, now: () => now);
      db = AppDatabase.inMemory();
      notifier = RecordingNotifier();
      sync = SyncService(
        service: service,
        cache: Api.createCache(now: () => now),
        db: db,
        config: const SyncConfig(pause: Duration.zero),
        now: () => now,
      );
    });

    tearDown(() async {
      await sync.stop();
      await service.dispose();
      db.close();
    });

    test(
      'one alert after three failures in a row, again after a recovery',
      () async {
        create(alert: true);
        await fail(2);
        expect(notifier.sent, isEmpty);

        await fail(1); // the third failure in a row
        final n = notifier.sent.single;
        expect(n.title, 'Abgleich fehlgeschlagen: Hausaufgaben');
        expect(n.message, contains('Schulportal nicht erreichbar'));
        expect(n.message, contains('3 Versuche'));
        expect(n.priority, 4);
        expect(n.clickPath, '/einstellungen?tab=entwickler');

        await fail(2); // more failures of the same streak: no second alert
        expect(notifier.sent, hasLength(1));

        await sync.refreshNow([SyncTask.homework]); // works again
        await fail(3); // a new streak
        expect(notifier.sent, hasLength(2));
      },
    );

    test('a failed delivery is tried again at the next failure', () async {
      create(alert: true);
      notifier.failNext = 1;
      await fail(3);
      expect(notifier.sent, isEmpty);
      await fail(1);
      expect(notifier.sent, hasLength(1));
    });

    test('no alerts unless switched on', () async {
      create(alert: false);
      await fail(4);
      expect(notifier.sent, isEmpty);
    });
  });

  group('low school meals balance', () {
    late AppDatabase db;
    late SphService service;
    late RecordingNotifier notifier;
    late SyncService sync;
    late _Balance meals;

    void create({bool alert = true, int limit = 1000}) {
      sync = SyncService(
        service: service,
        cache: Api.createCache(now: () => now),
        db: db,
        meals: meals,
        config: const SyncConfig(pause: Duration.zero),
        now: () => now,
      );
      Poller(
        sync: sync,
        db: db,
        notifier: notifier,
        config: PollerConfig(
          kinds: const {},
          alertOnLowBalance: alert,
          balanceWarningCents: limit,
        ),
        now: () => now,
      );
    }

    Future<int> balance(int? cents) async {
      meals.cents = cents;
      await sync.refreshNow([SyncTask.meals]);
      return notifier.sent.length;
    }

    setUp(() {
      service = SphService(FakeGateway(), now: () => now);
      db = AppDatabase.inMemory();
      notifier = RecordingNotifier();
      meals = _Balance();
      create();
    });

    tearDown(() async {
      await sync.stop();
      await service.dispose();
      db.close();
    });

    test('once each time it falls below the limit', () async {
      expect(await balance(1000), 0, reason: 'at the limit');
      expect(await balance(840), 1);
      final n = notifier.sent.single;
      expect(n.title, 'Guthaben niedrig: 8,40 €');
      expect(n.message, contains('unter 10,00 €'));
      expect(n.clickPath, '/schulessen');
      expect(await balance(450), 1, reason: 'still low');
      expect(await balance(null), 1, reason: 'unknown');
      create(); // restart
      expect(await balance(60), 1);
      expect(await balance(5060), 1, reason: 'topped up');
      expect(await balance(-305), 2);
      expect(notifier.sent.last.title, 'Guthaben niedrig: -3,05 €');
    });

    test('a failed delivery is tried again at the next sync', () async {
      notifier.failNext = 1;
      expect(await balance(500), 0);
      expect(await balance(500), 1);
      expect(await balance(500), 1);
    });

    test('off: nothing; switched on while low: one message', () async {
      create(alert: false);
      expect(await balance(500), 0);
      create();
      expect(await balance(500), 1);
      create(alert: false);
      expect(await balance(500), 1);
      create();
      expect(await balance(500), 2);
    });

    test('without a device recorded once, sent when there is one', () async {
      notifier.delivers = false;
      expect(await balance(500), 1);
      expect(await balance(500), 1);
      notifier.delivers = true;
      expect(await balance(500), 2);
      expect(await balance(500), 2);
    });
  });

  group('SyncService', () {
    late FakeGateway gw;
    late SphService service;
    late AppDatabase db;
    late ResponseCache cache;
    late SyncService sync;
    late DateTime clock;

    SyncService create({SyncConfig config = const SyncConfig()}) => SyncService(
      service: service,
      cache: cache,
      db: db,
      config: SyncConfig(
        enabled: config.enabled,
        activeFromHour: config.activeFromHour,
        activeToHour: config.activeToHour,
        pause: Duration.zero,
      ),
      now: () => clock,
    );

    setUp(() {
      clock = now;
      gw = FakeGateway();
      service = SphService(gw, now: () => clock);
      db = AppDatabase.inMemory();
      cache = Api.createCache(now: () => clock);
      sync = create();
    });

    tearDown(() async {
      await sync.stop();
      await service.dispose();
      db.close();
    });

    test('fills all cache entries; course pages loaded once each', () async {
      await sync.refreshNow();
      for (final key in [
        CacheKeys.account,
        CacheKeys.timetable,
        CacheKeys.substitutions,
        CacheKeys.homework,
        CacheKeys.allHomework,
        CacheKeys.courses,
        CacheKeys.grades,
        CacheKeys.calendar(DateTime(2026, 11, 9), DateTime(2027, 1, 8)),
      ]) {
        expect(cache.fetchedAt(key), clock, reason: key);
      }
      final courses = (await cache.read<List<Course>>(
        CacheKeys.courses,
        const Duration(hours: 1),
        () => throw StateError('not loaded'),
      )).value;
      expect(courses, isNotEmpty);
      for (final c in courses) {
        expect(cache.fetchedAt(CacheKeys.course(c.id)), clock);
      }
      expect(gw.lessonDetailCalls, courses.length);
      for (final t in sync.tasks) {
        expect(sync.status(t).lastSuccess, clock, reason: t.name);
      }
    });

    test(
      'new homework from the overview is merged into the full list',
      () async {
        await sync.refreshNow();
        final before = gw.lessonDetailCalls;
        gw.lessonsData.first.currentEntry!.homework!.description = 'Brandneu';
        await sync.refreshNow([SyncTask.homework]);
        final all = (await cache.read<List<Homework>>(
          CacheKeys.allHomework,
          const Duration(hours: 1),
          () => throw StateError('not loaded'),
        )).value;
        expect(
          all.where((h) => h.description.contains('Brandneu')),
          hasLength(1),
        );
        expect(gw.lessonDetailCalls, before, reason: 'no course page requests');
      },
    );

    test('reports running state and notifies listeners', () async {
      final states = <bool>[];
      sync.runningChanges.listen(states.add);
      final tasks = <SyncTask>[];
      sync.addListener((t, _) async => tasks.add(t));
      await sync.refreshNow([SyncTask.timetable, SyncTask.substitutions]);
      expect(states, [true, false]);
      expect(tasks, [SyncTask.timetable, SyncTask.substitutions]);
      expect(sync.running, isFalse);
    });

    test('schedule: intervals, active hours, never-run tasks', () async {
      expect(sync.dueTasks(now), sync.tasks);
      expect(sync.tasks, isNot(contains(SyncTask.meals)), reason: 'no Caseda');
      expect(sync.dueTasks(DateTime(2026, 11, 9, 23)), isEmpty);
      await sync.refreshNow();
      expect(sync.dueTasks(now.add(const Duration(minutes: 14))), isEmpty);
      expect(sync.dueTasks(now.add(const Duration(minutes: 15))), [
        SyncTask.substitutions,
        SyncTask.homework,
      ]);
      expect(
        sync.nextRun(SyncTask.calendar),
        now.add(const Duration(hours: 1)),
      );
      expect(sync.nextRun(SyncTask.lessons), now.add(const Duration(hours: 2)));
      expect(
        sync.nextRun(SyncTask.timetable),
        now.add(const Duration(hours: 6)),
      );

      const c = SyncConfig(activeFromHour: 6, activeToHour: 22);
      expect(c.isActive(DateTime(2026, 1, 1, 5, 59)), isFalse);
      expect(c.isActive(DateTime(2026, 1, 1, 6)), isTrue);
      expect(c.isActive(DateTime(2026, 1, 1, 21, 59)), isTrue);
      expect(c.isActive(DateTime(2026, 1, 1, 22)), isFalse);
      const night = SyncConfig(activeFromHour: 20, activeToHour: 2);
      expect(night.isActive(DateTime(2026, 1, 1, 23)), isTrue);
      expect(night.isActive(DateTime(2026, 1, 1, 12)), isFalse);
    });

    test(
      'untis task: merges into the plan listeners and the poller see',
      () async {
        final fake = _Untis();
        final withUntis = SyncService(
          service: service,
          cache: cache,
          db: db,
          untis: fake,
          config: const SyncConfig(pause: Duration.zero),
          now: () => clock,
        );
        expect(withUntis.tasks, contains(SyncTask.untis));
        expect(
          sync.tasks,
          isNot(contains(SyncTask.untis)),
          reason: 'not set up',
        );
        final seen = <(SyncTask, Object?)>[];
        withUntis.addListener((t, d) async => seen.add((t, d)));

        // Before the Schulportal plan is known there is nothing to compare.
        await withUntis.refreshNow([SyncTask.untis]);
        expect(seen.single, (SyncTask.untis, null));
        expect(cache.peek<UntisSnapshot>(CacheKeys.untis), isNotNull);
        expect(withUntis.status(SyncTask.untis).lastSuccess, clock);

        seen.clear();
        await withUntis.refreshNow([SyncTask.substitutions, SyncTask.untis]);
        for (final (_, data) in seen) {
          final days = data as List<SubstitutionDay>;
          final extra = [
            for (final d in days)
              for (final e in d.entries)
                if (e.source == 'WebUntis') e,
          ];
          expect(extra.single.period, '1');
        }
        expect(seen.map((e) => e.$1), [SyncTask.substitutions, SyncTask.untis]);

        fake.error = const UntisException('x', isAuth: true);
        await withUntis.refreshNow([SyncTask.untis]);
        expect(
          withUntis.status(SyncTask.untis).lastError,
          'Anmeldung bei WebUntis fehlgeschlagen',
        );
        expect(SyncService.taskFor(CacheKeys.untis), SyncTask.untis);
        expect(
          SyncService.describeError(const UntisException('x')),
          'WebUntis nicht erreichbar',
        );
      },
    );

    test('a rejected login is not tried again before the next day', () async {
      final fake = _Untis()..error = const UntisException('x', isAuth: true);
      SyncService create() => SyncService(
        service: service,
        cache: cache,
        db: db,
        untis: fake,
        config: const SyncConfig(pause: Duration.zero),
        now: () => clock,
      );
      final s = create();
      await s.refreshNow([SyncTask.untis]);
      expect(s.loginPaused(SyncTask.untis), isTrue);
      expect(
        s.nextRun(SyncTask.untis),
        clock.add(const Duration(days: 1)),
        reason: 'also after a restart: ${create().nextRun(SyncTask.untis)}',
      );
      expect(s.freshFor(CacheKeys.untis)!.inDays, greaterThan(300));

      // Changed login data: due at once.
      SyncService.clearLoginPause(db, SyncTask.untis);
      expect(create().dueTasks(clock), contains(SyncTask.untis));

      // Other errors are retried after five minutes as before.
      fake.error = const UntisException('offline');
      await s.refreshNow([SyncTask.untis]);
      expect(s.loginPaused(SyncTask.untis), isFalse);
      expect(s.nextRun(SyncTask.untis), clock.add(const Duration(minutes: 5)));
    });

    test('meals task only with Caseda; fills the meals entry', () async {
      final withMeals = SyncService(
        service: service,
        cache: cache,
        db: db,
        meals: _Meals(),
        config: const SyncConfig(pause: Duration.zero),
        now: () => clock,
      );
      expect(withMeals.tasks, contains(SyncTask.meals));
      await withMeals.refreshNow([SyncTask.meals]);
      final r = await cache.read<MealsSnapshot>(
        CacheKeys.meals,
        const Duration(hours: 2),
        () => throw StateError('not loaded'),
      );
      expect(r.value.balanceCents, 500);
      expect(withMeals.status(SyncTask.meals).lastSuccess, clock);
      expect(SyncService.taskFor(CacheKeys.meals), SyncTask.meals);
      expect(
        SyncService.describeError(const CasedaException('x', isAuth: true)),
        'Anmeldung bei Caseda fehlgeschlagen',
      );
      await withMeals.stop();
    });

    test('never-run tasks are due even with a ticking clock', () {
      final ticking = SyncService(
        service: service,
        cache: cache,
        db: db,
        // Every call returns a later time, like the real clock.
        now: () => clock = clock.add(const Duration(microseconds: 1)),
      );
      expect(ticking.dueTasks(clock), ticking.tasks);
    });

    test('failures are retried with backoff, capped at the interval', () async {
      await service.logout();
      gw.loginErrors.addAll(
        List.filled(3, const SphUnavailableException('down')),
      );
      await sync.refreshNow([SyncTask.homework]);
      var s = sync.status(SyncTask.homework);
      expect(s.lastError, 'Schulportal nicht erreichbar');
      expect(s.failures, 1);
      expect(
        sync.nextRun(SyncTask.homework),
        now.add(const Duration(minutes: 5)),
      );

      await sync.refreshNow([SyncTask.homework]);
      expect(
        sync.nextRun(SyncTask.homework),
        now.add(const Duration(minutes: 10)),
      );
      await sync.refreshNow([SyncTask.homework]);
      expect(
        sync.nextRun(SyncTask.homework),
        now.add(const Duration(minutes: 15)),
        reason: 'capped at the interval',
      );

      await sync.refreshNow([SyncTask.homework]);
      s = sync.status(SyncTask.homework);
      expect((s.failures, s.lastError), (0, null));
    });

    test('freshFor: covered keys only while the sync is active', () {
      expect(
        sync.freshFor(CacheKeys.substitutions),
        const Duration(minutes: 20),
      );
      expect(
        sync.freshFor(CacheKeys.course('x')),
        const Duration(hours: 2, minutes: 5),
      );
      expect(sync.freshFor('calendar:2020-01-01:2020-02-01'), isNotNull);
      expect(sync.freshFor('unknown'), isNull);
      clock = DateTime(2026, 11, 9, 23);
      expect(sync.freshFor(CacheKeys.substitutions), isNull);
      expect(
        create(
          config: const SyncConfig(enabled: false),
        ).freshFor(CacheKeys.homework),
        isNull,
      );
    });
  });

  group('AppConfig notifications', () {
    final base = {
      'APP_PASSWORD_HASH': PasswordHasher.hash('geheim123', iterations: 10),
    };

    test('defaults', () {
      final c = AppConfig.fromEnv(base);
      expect(c.dataDir, '.');
      expect(c.poller.kinds, WatchKind.values.toSet());
      expect(c.sync.enabled, isTrue);
      expect(c.sync.interval, const Duration(minutes: 15));
      expect(c.sync.detailsInterval, const Duration(hours: 2));
      expect(c.poller.includeGradeValues, isFalse);
    });

    test('parses polling settings; old ntfy settings are ignored', () {
      final c = AppConfig.fromEnv({
        ...base,
        'NTFY_TOPIC': 'not a valid topic',
        'NTFY_URL': 'ntfy',
        'APP_URL': 'x',
        'NOTIFY': 'homework, grades',
        'POLL_INTERVAL_MINUTES': '15',
        'GRADES_INTERVAL_MINUTES': '60',
        'ACTIVE_HOURS': '7-21',
        'NOTIFY_GRADE_VALUES': 'true',
        'DATA_DIR': '/var/lib/x',
        'SYNC': 'false',
      });
      expect(c.poller.kinds, {WatchKind.homework, WatchKind.grades});
      expect(c.sync.enabled, isFalse);
      expect(c.sync.interval, const Duration(minutes: 15));
      expect(c.sync.detailsInterval, const Duration(minutes: 60));
      expect((c.sync.activeFromHour, c.sync.activeToHour), (7, 21));
      expect(c.poller.includeGradeValues, isTrue);
      expect(c.databasePath, '/var/lib/x/lumo.db');
    });

    test(
      'every sync interval is adjustable, with the old values as defaults',
      () {
        final d = AppConfig.fromEnv(base).sync;
        expect(
          [for (final t in SyncTask.values) d.intervalFor(t).inMinutes],
          [360, 360, 15, 15, 60, 120, 120, 15],
          reason:
              'account, timetable, substitutions, homework, calendar, '
              'lessons, meals, untis',
        );
        final c = AppConfig.fromEnv({
          ...base,
          'POLL_INTERVAL_MINUTES': '10',
          'GRADES_INTERVAL_MINUTES': '90',
          'CALENDAR_INTERVAL_MINUTES': '30',
          'TIMETABLE_INTERVAL_MINUTES': '720',
          'MEALS_INTERVAL_MINUTES': '45',
        }).sync;
        expect(c.intervalFor(SyncTask.substitutions).inMinutes, 10);
        expect(c.intervalFor(SyncTask.untis).inMinutes, 10);
        expect(c.intervalFor(SyncTask.lessons).inMinutes, 90);
        expect(c.intervalFor(SyncTask.calendar).inMinutes, 30);
        expect(c.intervalFor(SyncTask.account).inMinutes, 720);
        expect(c.intervalFor(SyncTask.timetable).inMinutes, 720);
        expect(c.intervalFor(SyncTask.meals).inMinutes, 45);
      },
    );

    test('too short or invalid intervals are reported by key', () {
      expect(
        () => AppConfig.fromEnv({
          ...base,
          'CALENDAR_INTERVAL_MINUTES': '5',
          'TIMETABLE_INTERVAL_MINUTES': '30',
          'MEALS_INTERVAL_MINUTES': 'oft',
        }),
        throwsA(
          isA<ConfigException>().having((e) => e.problems, 'problems', [
            contains('CALENDAR_INTERVAL_MINUTES'),
            contains('TIMETABLE_INTERVAL_MINUTES'),
            contains('MEALS_INTERVAL_MINUTES'),
          ]),
        ),
      );
    });

    test('errors in NOTIFY switches the failure alert on (default: on)', () {
      expect(AppConfig.fromEnv(base).poller.alertOnFailures, isTrue);
      expect(
        AppConfig.fromEnv({
          ...base,
          'NOTIFY': 'homework',
        }).poller.alertOnFailures,
        isFalse,
      );
      final only = AppConfig.fromEnv({...base, 'NOTIFY': 'errors'}).poller;
      expect(only.alertOnFailures, isTrue);
      expect(only.kinds, isEmpty);
      expect(only.isActive, isTrue);
      expect(only.notifyValue, 'errors');
      expect(
        AppConfig.fromEnv({
          ...base,
          'NOTIFY': 'grades, errors',
        }).poller.notifyValue,
        'grades,errors',
      );
    });

    test('balance in NOTIFY switches the balance alert on (default: on)', () {
      final byDefault = AppConfig.fromEnv({
        ...base,
        'CASEDA_BALANCE_WARNING': '7,50',
      }).poller;
      expect(byDefault.alertOnLowBalance, isTrue);
      expect(byDefault.balanceWarningCents, 750);
      final only = AppConfig.fromEnv({...base, 'NOTIFY': 'balance'}).poller;
      expect(only.isActive, isTrue);
      expect(only.notifyValue, 'balance');
      expect(
        AppConfig.fromEnv({
          ...base,
          'NOTIFY': 'grades',
        }).poller.alertOnLowBalance,
        isFalse,
      );
    });

    test('rejects invalid values', () {
      expect(
        () => AppConfig.fromEnv({
          ...base,
          'POLL_INTERVAL_MINUTES': '1',
          'ACTIVE_HOURS': '22',
          'NOTIFY': 'grades,news',
        }),
        throwsA(
          isA<ConfigException>().having((e) => e.problems, 'problems', [
            contains('POLL_INTERVAL_MINUTES'),
            contains('ACTIVE_HOURS'),
            contains('news'),
          ]),
        ),
      );
    });
  });

  group('notification API', () {
    late FakeGateway gw;
    late SphService service;
    late AppDatabase db;
    late RecordingNotifier notifier;
    late SyncService sync;
    late Poller poller;
    final hash = PasswordHasher.hash('richtig123', iterations: 100);

    setUp(() {
      gw = FakeGateway();
      service = SphService(gw, now: () => now);
      db = AppDatabase.inMemory();
      notifier = RecordingNotifier();
      sync = SyncService(
        service: service,
        cache: Api.createCache(now: () => now),
        db: db,
        config: const SyncConfig(pause: Duration.zero),
        now: () => now,
      );
      poller = Poller(sync: sync, db: db, notifier: notifier, now: () => now);
    });

    tearDown(() async {
      await sync.stop();
      await service.dispose();
      db.close();
    });

    Future<(Handler, String)> loggedIn(Poller? p) async {
      final handler = Api(
        service: service,
        passwordHash: hash,
        poller: p,
        now: () => now,
      ).handler;
      final r = await handler(
        Request(
          'POST',
          Uri.parse('http://localhost/api/auth/login'),
          body: '{"password":"richtig123"}',
          headers: {'content-type': 'application/json'},
        ),
      );
      return (handler, r.headers['set-cookie']!.split(';').first);
    }

    Future<Response> call(
      Handler h,
      String method,
      String path,
      String c,
    ) async => await h(
      Request(
        method,
        Uri.parse('http://localhost$path'),
        headers: {'cookie': c},
      ),
    );

    test('disabled without poller', () async {
      final (h, c) = await loggedIn(null);
      final r = await call(h, 'GET', '/api/notifications', c);
      expect(jsonDecode(await r.readAsString()), {'enabled': false});
      expect(
        (await call(h, 'POST', '/api/notifications/test', c)).statusCode,
        409,
      );
    });

    test('status, test message and manual check', () async {
      final (h, c) = await loggedIn(poller);
      var r = await call(h, 'POST', '/api/notifications/test', c);
      expect(r.statusCode, 204);
      expect(notifier.sent.single.title, 'Lumo: Test');

      r = await call(h, 'POST', '/api/notifications/check', c);
      expect(jsonDecode(await r.readAsString()), {'sent': 0});

      r = await call(h, 'GET', '/api/notifications', c);
      final b = jsonDecode(await r.readAsString()) as Map<String, dynamic>;
      expect(b['enabled'], isTrue);
      expect(b['target'], 'test');
      expect(b['status']['homework']['baseline'], isTrue);

      notifier.failNext = 1;
      r = await call(h, 'POST', '/api/notifications/test', c);
      expect(r.statusCode, 502);
    });

    test('requires login', () async {
      final (h, _) = await loggedIn(poller);
      final r = await call(h, 'GET', '/api/notifications', 'x=y');
      expect(r.statusCode, 401);
    });
  });
}

class _Meals implements MealsGateway {
  @override
  Uri? get orderUrl => null;

  @override
  Future<MealsSnapshot> load(DateTime today) async =>
      const MealsSnapshot(balanceCents: 500, orders: []);
}

class _Untis implements UntisGateway {
  Object? error;

  @override
  Future<UntisSnapshot> load(DateTime today) async {
    if (error != null) throw error!;
    return UntisSnapshot(
      className: '5eG',
      changes: [
        UntisChange(
          date: DateTime(2026, 11, 19),
          period: '1',
          start: '08:00',
          end: '08:45',
          type: 'Entfall',
        ),
      ],
    );
  }
}

class _Balance implements MealsGateway {
  int? cents;

  @override
  Uri? get orderUrl => null;

  @override
  Future<MealsSnapshot> load(DateTime today) async =>
      MealsSnapshot(balanceCents: cents, orders: const []);
}
