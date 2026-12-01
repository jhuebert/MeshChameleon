import 'dart:async';
import 'dart:typed_data';

import 'package:companion_server/companion_server.dart';
import 'package:device_link/device_link.dart';
import 'package:mesh_node/mesh_node.dart';
import 'package:mesh_protocol/mesh_protocol.dart';
import 'package:test/test.dart';

class _TestClock {
  _TestClock({int wall = 1000, Duration mono = Duration.zero})
      : _wall = wall,
        _mono = mono;

  final int _wall;
  Duration _mono;

  late final VirtualClock clock = VirtualClock(
    hostWallClock: () => DateTime.fromMillisecondsSinceEpoch(_wall * 1000),
    monotonicClock: () => _mono,
  );

  void advance(Duration duration) => _mono += duration;
}

Uint8List _key(int value) => Uint8List(32)..[0] = value;

Contact _contact(
  int value, {
  String name = '',
  int flags = 0,
  int lastmod = 0,
  int syncSince = 0,
  Uint8List? rawAdvert,
  double lat = 0,
  double lon = 0,
}) =>
    Contact(
      publicKey: _key(value),
      name: name,
      flags: flags,
      lastmod: lastmod,
      syncSince: syncSince,
      rawAdvert: rawAdvert,
      gpsLat: lat,
      gpsLon: lon,
    );

QueuedMessage _message(String text) =>
    QueuedMessage(senderKey: Uint8List(32), text: text);

class _FakeScheduler implements MeshScheduler {
  final List<({Duration delay, void Function() action})> jobs = [];

  @override
  CancelScheduled schedule(Duration delay, void Function() action) {
    final job = (delay: delay, action: action);
    jobs.add(job);
    return () => jobs.remove(job);
  }

  void runAll() {
    for (final job in List.of(jobs)) {
      jobs.remove(job);
      job.action();
    }
  }
}

class _BlockingStore implements NodeStore {
  final saveGate = Completer<void>();
  bool saveStarted = false;
  bool saveFinished = false;
  bool flushed = false;

  @override
  Future<NodeState?> load() async => null;

  @override
  Future<void> save(NodeState state) async {
    saveStarted = true;
    await saveGate.future;
    saveFinished = true;
  }

  @override
  Future<void> flush() async {
    flushed = true;
  }
}

void main() {
  group('SerialQueue', () {
    test('runs in order and continues after an error', () async {
      final queue = SerialQueue();
      final events = <String>[];

      final first = queue.run(() async {
        await Future<void>.delayed(Duration.zero);
        events.add('first');
        return 1;
      });
      final failing = queue.run<int>(() async {
        events.add('fail');
        throw StateError('boom');
      });
      final last = queue.run(() async {
        events.add('last');
        return 3;
      });

      expect(await first, 1);
      await expectLater(failing, throwsStateError);
      expect(await last, 3);
      expect(events, ['first', 'fail', 'last']);
      await queue.idle;
    });
  });

  group('RuntimeGuard', () {
    test('tracks generation and blocking transitions', () {
      final guard = RuntimeGuard();
      expect(guard.generation, 0);
      expect(guard.retired, isFalse);
      expect(guard.poweredOff, isFalse);
      expect(guard.resetting, isFalse);
      expect(guard.swapping, isFalse);
      expect(guard.paused, isFalse);
      expect(guard.identityBlocked, isFalse);
      expect(guard.blocked, isFalse);
      expect(guard.isCurrent(0), isTrue);

      guard.powerOff();
      expect(guard.poweredOff, isTrue);
      expect(guard.isCurrent(0), isFalse);
      guard.powerOn();

      guard.pause();
      expect(guard.paused, isTrue);
      expect(guard.identityBlocked, isTrue);
      expect(guard.isCurrent(0), isFalse);
      guard.resume();

      guard.beginSwap();
      expect(guard.swapping, isTrue);
      expect(guard.blocked, isTrue);
      guard.endSwap();

      guard.beginReset();
      expect(guard.resetting, isTrue);
      expect(guard.isCurrent(0), isFalse);
      guard.endReset();

      expect(guard.bumpGeneration(), 1);
      expect(guard.isCurrent(0), isFalse);
      expect(guard.isCurrent(1), isTrue);

      guard.retire();
      expect(guard.retired, isTrue);
      expect(guard.isCurrent(1), isFalse);
    });
  });

  group('FloodScope', () {
    test('override, default, unscoped, zero keys, and clear', () {
      final prefs = NodePrefs(defaultScopeKey: Uint8List(16)..[0] = 1);
      final scope = FloodScope();

      expect(scope.effective(prefs)?[0], 1);

      scope.setKey(Uint8List(16)..[0] = 2);
      expect(scope.effective(prefs)?[0], 2);

      scope.setUnscoped();
      expect(scope.effective(prefs), isNull);

      scope.setKey(Uint8List(16)..[0] = 3);
      expect(scope.effective(prefs)?[0], 3);

      scope.setKey(Uint8List(16));
      expect(scope.effective(prefs)?[0], 1,
          reason: 'a zero override falls back to the default scope');

      scope.clear();
      expect(scope.effective(prefs)?[0], 1);
    });

    test('ignores a default key with the wrong length', () {
      final prefs = NodePrefs(defaultScopeKey: Uint8List(15)..[0] = 1);
      expect(FloodScope().effective(prefs), isNull);
    });
  });

  group('PacketDeduper', () {
    test('suppresses duplicates for the TTL and then forgets them', () {
      final testClock = _TestClock();
      final deduper = PacketDeduper(clock: testClock.clock);
      final hash = Uint8List.fromList([1, 2, 3]);

      expect(deduper.isDuplicate(hash), isFalse);
      expect(deduper.isDuplicate(hash), isTrue);

      testClock.advance(const Duration(seconds: 301));
      expect(deduper.isDuplicate(hash), isFalse);
    });

    test('consumes sent-group echoes individually', () {
      final testClock = _TestClock();
      final deduper = PacketDeduper(clock: testClock.clock);
      final hash = Uint8List.fromList([9]);

      deduper.noteSentGroup(hash);
      deduper.noteSentGroup(hash);

      expect(deduper.consumeSentGroup(hash), isTrue);
      expect(deduper.consumeSentGroup(hash), isTrue);
      expect(deduper.consumeSentGroup(hash), isFalse);
    });

    test('clear resets both tables', () {
      final testClock = _TestClock();
      final deduper = PacketDeduper(clock: testClock.clock);
      final hash = Uint8List.fromList([4]);

      deduper.noteSentGroup(hash);
      deduper.isDuplicate(hash);
      deduper.clear();

      expect(deduper.isDuplicate(hash), isFalse);
      expect(deduper.consumeSentGroup(hash), isFalse);
    });

    test('bounds the seen and sent-group tables', () {
      final deduper = PacketDeduper(clock: _TestClock().clock);
      for (var i = 0; i < 1100; i++) {
        final hash = Uint8List.fromList([i & 0xFF, (i >> 8) & 0xFF]);
        expect(deduper.isDuplicate(hash), isFalse);
        deduper.noteSentGroup(hash);
        deduper.markSent(hash);
      }
    });
  });

  group('RequestTracker', () {
    test('generates monotonically increasing timestamps', () {
      final testClock = _TestClock(wall: 100);
      final tracker = RequestTracker(clock: testClock.clock);

      expect(tracker.nextTimestamp(), 100);
      expect(tracker.nextTimestamp(), 101);

      tracker.noteTimestamp(200);
      expect(tracker.nextTimestamp(), 201);
    });

    test('a persisted high-water mark survives a reset wall clock', () {
      final testClock = _TestClock(wall: 100);
      final advanced = <int>[];
      final tracker = RequestTracker(
        clock: testClock.clock,
        initialTimestamp: 5000,
        onTimestampAdvanced: advanced.add,
      );

      // Wall time is far behind the value a peer already recorded.
      expect(tracker.nextTimestamp(), 5001);
      expect(tracker.nextTag(), 5002);
      expect(advanced, [5001, 5002]);

      tracker.noteTimestamp(8000);
      expect(advanced.last, 8000);

      // Simulate a later load of the persisted mark.
      tracker.seedTimestamp(9000);
      expect(tracker.nextTag(), 9001);
    });

    test('reply timestamps advance past the request and last packet', () {
      final testClock = _TestClock(wall: 100);
      final tracker = RequestTracker(clock: testClock.clock);

      expect(tracker.replyTimestamp(300), 301);
      expect(tracker.replyTimestamp(300), 302);
    });

    test('request tags avoid every in-flight tag', () {
      final testClock = _TestClock(wall: 100);
      final tracker = RequestTracker(clock: testClock.clock);
      final target = _key(1);

      tracker.registerBinary(100, target);
      tracker.registerDiscovery(101, target);
      tracker.registerTelemetry(102, target);

      expect(tracker.nextTag(), 103);
    });

    test('login/status matching and contact cleanup', () {
      final testClock = _TestClock();
      final tracker = RequestTracker(clock: testClock.clock);
      final pubkey = _key(7);
      final prefix = Uint8List.fromList(pubkey.sublist(0, 4));

      tracker.setPendingLogin(prefix);
      expect(tracker.takeLogin(prefix), isTrue);
      expect(tracker.hasPendingLogin, isFalse);

      tracker.setPendingStatus(prefix);
      expect(
        tracker.takeStatus(Uint8List.fromList(_key(99).sublist(0, 4))),
        isFalse,
        reason: 'a mismatching prefix must not consume it',
      );
      expect(tracker.hasPendingStatus, isTrue);

      tracker.registerTelemetry(1, pubkey);
      tracker.registerBinary(2, pubkey);
      tracker.registerDiscovery(3, pubkey);
      tracker.removeForContact(pubkey);

      expect(tracker.telemetryTarget(1), isNull);
      expect(tracker.binaryTarget(2), isNull);
      expect(tracker.discoveryTarget(3), isNull);
    });

    test('clear resets pending state and the tag cursor', () {
      final testClock = _TestClock(wall: 50);
      final tracker = RequestTracker(clock: testClock.clock);
      tracker.registerBinary(10, _key(1));
      tracker.setPendingLogin(Uint8List(4));

      tracker.clear();

      expect(tracker.binaryTarget(10), isNull);
      expect(tracker.hasPendingLogin, isFalse);
      expect(tracker.nextTag(), 50);
    });
  });

  group('MessageQueue', () {
    test('replace reports length, max size, and direct/channel counts', () {
      final queue = MessageQueue(maxQueueSize: 2)
        ..replace([
          _message('one'),
          QueuedMessage(senderKey: Uint8List(32), isChannel: true),
        ]);

      expect(queue.length, 2);
      expect(queue.maxQueueSize, 2);
      expect(queue.messages.first.text, 'one');
      expect(queue.directCount, 1);
      expect(queue.channelCount, 1);

      queue.replace([_message('replacement')]);
      expect(queue.length, 1);
      expect(queue.directCount, 1);
      expect(queue.channelCount, 0);
    });

    test('replace enforces the cap by keeping the newest messages', () {
      final queue = MessageQueue(maxQueueSize: 2)
        ..replace([_message('one'), _message('two'), _message('three')]);

      expect(queue.messages.map((m) => m.text), ['two', 'three']);
    });
  });

  group('ContactTable', () {
    test('upsert preserves sync cursor, advert, and GPS when requested', () {
      final table = ContactTable(clock: _TestClock().clock);
      final old = _contact(
        1,
        syncSince: 5,
        rawAdvert: Uint8List.fromList([1, 2]),
        lat: 10,
        lon: 20,
      );
      table.replacePersistent([old]);

      final result = table.upsert(
        _contact(1, name: 'new'),
        hasGps: false,
        prefs: NodePrefs(),
        maxContacts: virtualMaxContacts,
      );

      final updated = result.candidate.single;
      expect(updated.name, 'new');
      expect(updated.syncSince, 5);
      expect(updated.rawAdvert, [1, 2]);
      expect(updated.gpsLat, 10);
      expect(updated.gpsLon, 20);
    });

    test('upsert reports full or evicts the oldest non-favourite', () {
      final table = ContactTable(clock: _TestClock().clock);
      table.replacePersistent([
        _contact(1, lastmod: 10, flags: 0x01),
        _contact(2, lastmod: 5),
      ]);

      final noOverwrite = table.upsert(
        _contact(3),
        hasGps: true,
        prefs: NodePrefs(),
        maxContacts: 2,
      );
      expect(noOverwrite.full, isTrue);

      final overwrite = table.upsert(
        _contact(3),
        hasGps: true,
        prefs: NodePrefs(autoaddConfig: autoAddOverwriteOldest),
        maxContacts: 2,
      );
      expect(overwrite.full, isFalse);
      expect(overwrite.evicted?.publicKeyHex, _contact(2).publicKeyHex);
      expect(overwrite.candidate.map((c) => c.publicKeyHex),
          contains(_contact(3).publicKeyHex));
    });

    test('upsert refuses to evict favourites', () {
      final table = ContactTable(clock: _TestClock().clock);
      table.replacePersistent([_contact(1, flags: 0x01)]);

      final result = table.upsert(
        _contact(2),
        hasGps: true,
        prefs: NodePrefs(autoaddConfig: autoAddOverwriteOldest),
        maxContacts: 1,
      );
      expect(result.full, isTrue);
    });

    test('anonymous slots are bounded and replace the oldest', () {
      final testClock = _TestClock();
      final table = ContactTable(clock: testClock.clock);

      for (var i = 0; i < maxTransientContacts + 1; i++) {
        table.ensureAnon(_key(i));
        testClock.advance(const Duration(seconds: 1));
      }

      expect(table.transient, hasLength(maxTransientContacts));
      expect(table.transientIndex(_key(0)), isNull);
      expect(table.transientIndex(_key(maxTransientContacts)), isNotNull);
    });

    test('resetPath handles persistent and transient contacts', () {
      final table = ContactTable(clock: _TestClock().clock);
      final persistent = _contact(1, lastmod: 1);
      persistent
        ..outPath = Uint8List.fromList([1, 2])
        ..outPathLen = 1;
      table.replacePersistent([persistent]);
      final anon = table.ensureAnon(_key(2));
      anon
        ..outPath = Uint8List.fromList([3])
        ..outPathLen = 1;

      final candidate = table.resetPath(_key(1));
      expect(candidate?.single.outPathLen, -1);
      expect(candidate?.single.outPath, isEmpty);

      expect(table.resetPath(_key(2)), isNull);
      expect(anon.outPathLen, -1);
      expect(table.resetPath(_key(3)), isNull);
    });

    test('auto-add policy and hop limit', () {
      final table = ContactTable(clock: _TestClock().clock);
      final manual = NodePrefs(
        manualAddContacts: 1,
        autoaddConfig: autoAddChat,
        autoaddMaxHops: 2,
      );

      expect(table.shouldAutoAddType(advTypeChat, manual), isTrue);
      expect(table.shouldAutoAddType(advTypeRepeater, manual), isFalse);
      expect(table.hopAllowed(1, manual), isTrue);
      expect(table.hopAllowed(2, manual), isFalse);
    });
  });

  group('AdvertPathCache', () {
    test('records paths, bounds the cache, and looks up prefixes', () {
      final cache = AdvertPathCache();
      final packet = Packet()
        ..pathLenByte = 1
        ..path = Uint8List.fromList([1, 2]);

      for (var i = 0; i < maxAdvertPathCacheEntries + 1; i++) {
        final pubkey = _key(i);
        cache.replace(
          cache.candidate(packet, pubkey, 'n$i', i),
        );
      }

      expect(cache.length, maxAdvertPathCacheEntries);
      final newest =
          Uint8List.fromList(_key(maxAdvertPathCacheEntries).sublist(0, 7));
      expect(
          cache.paths[bytesToHex(newest)]?.name, 'n$maxAdvertPathCacheEntries');
      final oldest = Uint8List.fromList(_key(0).sublist(0, 7));
      expect(cache.paths[bytesToHex(oldest)], isNull);
    });
  });

  group('ConnectionSessions', () {
    test('tracks activity, consumes keep-alive ACKs, and stops', () async {
      final testClock = _TestClock();
      final sent = <ConnectionSession>[];
      final sessions = ConnectionSessions(
        clock: testClock.clock,
        onKeepAlive: (connection) async => sent.add(connection),
      );
      addTearDown(sessions.clear);

      final pubkey = _key(1);
      sessions.start(pubkey, 60);
      expect(sessions.contains(pubkey), isTrue);
      expect(sessions.length, 1);

      final connection = sessions.values.single;
      connection.expectedAck = 0x1234;
      expect(sessions.acceptAck(0x1234), isTrue);
      expect(connection.expectedAck, isNull);

      sessions.markActive(pubkey);
      await sessions.sendAllNow();
      expect(sent.single, same(connection));

      sessions.stop(pubkey);
      expect(sessions.contains(pubkey), isFalse);
    });

    test('ignores zero keep-alive intervals and removes by hex', () {
      final sessions = ConnectionSessions(
        clock: _TestClock().clock,
        onKeepAlive: (_) async {},
      );
      addTearDown(sessions.clear);

      sessions.start(_key(1), 0);
      expect(sessions.length, 0);

      sessions.start(_key(2), 60);
      sessions.removeByHex(bytesToHex(_key(2)));
      expect(sessions.length, 0);
    });

    test('contains keep-alive failures and removes a session', () async {
      final sessions = ConnectionSessions(
        clock: _TestClock().clock,
        onKeepAlive: (_) async => throw StateError('link gone'),
      );
      addTearDown(sessions.clear);

      final pubkey = _key(3);
      sessions.start(pubkey, 1);
      await Future<void>.delayed(const Duration(milliseconds: 1100));
      expect(sessions.contains(pubkey), isTrue);

      sessions.remove(sessions.values.single);
      expect(sessions.length, 0);
    });
  });

  group('AckTracker', () {
    test('schedules only for the identity generation that created work', () {
      final scheduler = _FakeScheduler();
      var generation = 1;
      var fired = 0;
      final tracker = AckTracker(
        scheduler: scheduler,
        clock: _TestClock().clock,
        generation: () => generation,
        isCurrent: (value) => value == generation,
        onConfirmed: (_, __) {},
      );

      tracker.schedule(const Duration(milliseconds: 200), () => fired++);
      generation = 2;
      scheduler.runAll();
      expect(fired, 0);

      tracker.schedule(const Duration(milliseconds: 200), () => fired++);
      scheduler.runAll();
      expect(fired, 1);
    });

    test('confirms a pending send and reports trip time', () {
      final testClock = _TestClock(mono: const Duration(seconds: 1));
      final confirmed = <(int, int)>[];
      final tracker = AckTracker(
        scheduler: _FakeScheduler(),
        clock: testClock.clock,
        generation: () => 1,
        isCurrent: (_) => true,
        onConfirmed: (crc, trip) => confirmed.add((crc, trip)),
      );
      addTearDown(tracker.clearPending);

      final pending =
          tracker.register(0xCAFE, _key(1), const Duration(seconds: 10));
      testClock.advance(const Duration(milliseconds: 5));

      expect(tracker.confirm(0xCAFE), isTrue);
      expect(confirmed.single, (0xCAFE, 5));

      tracker.cancel(pending);
      expect(tracker.confirm(0xCAFE), isFalse);
    });

    test('drops pending sends for a removed contact', () {
      final tracker = AckTracker(
        scheduler: _FakeScheduler(),
        clock: _TestClock().clock,
        generation: () => 1,
        isCurrent: (_) => true,
        onConfirmed: (_, __) {},
      );
      addTearDown(tracker.clearPending);

      tracker.register(1, _key(1), const Duration(seconds: 10));
      tracker.register(2, _key(2), const Duration(seconds: 10));

      tracker.removeForContact(_key(1));

      expect(tracker.confirm(1), isFalse);
      expect(tracker.confirm(2), isTrue);
    });
  });

  group('StatePersistence', () {
    NodeState stateWithText(String text) => NodeState(
          prefs: NodePrefs(nodeName: 'node'),
          queue: [QueuedMessage(senderKey: Uint8List(32), text: text)],
        );

    test('commits, saves, publishes, and reports storage', () async {
      final store = InMemoryNodeStore();
      var current = stateWithText('');
      var published = 0;
      final persistence = StatePersistence(
        store: store,
        storageQuotaBytes: virtualStorageQuotaBytes,
        snapshot: () => current,
        publish: (_, state, {bool replace = false}) {
          current = state;
          published++;
        },
        guard: RuntimeGuard(),
        onStateChanged: () {},
      );

      final candidate = stateWithText('hello');
      await persistence.commit((_) => candidate);

      expect(published, 1);
      expect(current.queue.single.text, 'hello');
      expect((await store.load())?.queue.single.text, 'hello');
      expect(persistence.storageUsedBytes, current.storageBytes);
    });

    test('flush waits for queued saves before flushing the store', () async {
      final store = _BlockingStore();
      var current = stateWithText('');
      final persistence = StatePersistence(
        store: store,
        storageQuotaBytes: virtualStorageQuotaBytes,
        snapshot: () => current,
        publish: (_, state, {bool replace = false}) => current = state,
        guard: RuntimeGuard(),
        onStateChanged: () {},
      );

      final commit = persistence.commit((_) => stateWithText('blocked'));
      await Future<void>.delayed(Duration.zero);
      expect(store.saveStarted, isTrue);
      expect(store.saveFinished, isFalse);

      var flushDone = false;
      final flush = persistence.flush().then((_) => flushDone = true);
      await Future<void>.delayed(Duration.zero);
      expect(flushDone, isFalse);
      expect(store.flushed, isFalse);

      store.saveGate.complete();
      await commit;
      await flush;
      expect(store.saveFinished, isTrue);
      expect(store.flushed, isTrue);
    });

    test('queued mutations read the previously published state', () async {
      final store = _BlockingStore();
      var current = stateWithText('');
      final persistence = StatePersistence(
        store: store,
        storageQuotaBytes: virtualStorageQuotaBytes,
        snapshot: () => current,
        publish: (_, state, {bool replace = false}) => current = state,
        guard: RuntimeGuard(),
        onStateChanged: () {},
      );

      final first = persistence.commit((_) => stateWithText('one'));
      await Future<void>.delayed(Duration.zero);
      expect(store.saveStarted, isTrue);

      var seen = '';
      final second = persistence.commit((queued) {
        seen = queued.queue.single.text;
        return queued.copyWith(
          queue: [QueuedMessage(senderKey: Uint8List(32), text: 'two')],
        );
      });
      await Future<void>.delayed(Duration.zero);
      expect(seen, isEmpty, reason: 'the first save is still blocked');

      store.saveGate.complete();
      await first;
      await second;
      expect(seen, 'one');
      expect(current.queue.single.text, 'two');
    });

    test('rejects retired, resetting, and stale-generation commits', () async {
      StatePersistence make(
        RuntimeGuard guard, {
        void Function()? onPublish,
      }) =>
          StatePersistence(
            store: InMemoryNodeStore(),
            storageQuotaBytes: virtualStorageQuotaBytes,
            snapshot: () => stateWithText(''),
            publish: (_, __, {bool replace = false}) => onPublish?.call(),
            guard: guard,
            onStateChanged: () {},
          );

      final retired = RuntimeGuard()..retire();
      await expectLater(
        make(retired).commit((_) => stateWithText('x')),
        throwsA(isA<CompanionOperationError>()
            .having((e) => e.code, 'code', errCodeBadState)),
      );

      final resetting = RuntimeGuard()..beginReset();
      await expectLater(
        make(resetting).commit((_) => stateWithText('x')),
        throwsA(isA<CompanionOperationError>()
            .having((e) => e.code, 'code', errCodeBadState)),
      );

      var published = 0;
      final stale = RuntimeGuard()..bumpGeneration();
      await make(stale, onPublish: () => published++)
          .commit((_) => stateWithText('x'), identityGeneration: 0);
      expect(published, 0);
    });

    test('enforces the storage quota for growing mutations', () async {
      final persistence = StatePersistence(
        store: InMemoryNodeStore(),
        storageQuotaBytes: 400,
        snapshot: () => stateWithText(''),
        publish: (_, __, {bool replace = false}) {},
        guard: RuntimeGuard(),
        onStateChanged: () {},
      );

      await expectLater(
        persistence.commit((_) => stateWithText('x' * 2000)),
        throwsA(isA<CompanionOperationError>()
            .having((e) => e.code, 'code', errCodeTableFull)),
      );
    });

    test('replace flushes, publishes, and notifies', () async {
      final store = InMemoryNodeStore();
      var current = stateWithText('');
      var notified = 0;
      final persistence = StatePersistence(
        store: store,
        storageQuotaBytes: virtualStorageQuotaBytes,
        snapshot: () => current,
        publish: (_, state, {bool replace = false}) => current = state,
        guard: RuntimeGuard(),
        onStateChanged: () => notified++,
      );

      await persistence.replace(stateWithText('fresh'));

      expect(current.queue.single.text, 'fresh');
      expect((await store.load())?.queue.single.text, 'fresh');
      expect(notified, 1);
    });

    test('replace rejects retired and non-reset callers', () async {
      StatePersistence make(RuntimeGuard guard) => StatePersistence(
            store: InMemoryNodeStore(),
            storageQuotaBytes: virtualStorageQuotaBytes,
            snapshot: () => stateWithText(''),
            publish: (_, __, {bool replace = false}) {},
            guard: guard,
            onStateChanged: () {},
          );

      final retired = RuntimeGuard()..retire();
      await expectLater(
        make(retired).replace(stateWithText('x')),
        throwsA(isA<CompanionOperationError>()
            .having((e) => e.code, 'code', errCodeBadState)),
      );

      final resetting = RuntimeGuard()..beginReset();
      await expectLater(
        make(resetting).replace(stateWithText('x')),
        throwsA(isA<CompanionOperationError>()
            .having((e) => e.code, 'code', errCodeBadState)),
      );

      await make(resetting)
          .replace(stateWithText('reset'), allowResetting: true);
      resetting.endReset();
      await make(resetting).replace(stateWithText('done'));
    });
  });

  group('PacketTransport', () {
    test('transmits, accounts stats, and reports airtime', () async {
      final link = FakeDeviceLink(
        radioParams_: const RadioParams(
          frequencyHz: 915000000,
          bandwidthHz: 250000,
          spreadingFactor: 10,
          codingRate: 5,
        ),
      );
      await link.connect();
      final prefs = NodePrefs(
        frequencyHz: 915000000,
        bandwidthHz: 250000,
        spreadingFactor: 10,
        codingRate: 5,
      );
      final transport = PacketTransport(
        link: link,
        prefs: prefs,
        clock: VirtualClock(),
        localRouter: null,
        guard: RuntimeGuard(),
        effectiveFloodScope: () => null,
        publicKey: () => _key(1),
      );

      final packet = Packet()
        ..header = Packet.createHeader(payloadTypeTxtMsg, routeTypeFlood)
        ..payload = Uint8List.fromList([1, 2, 3]);

      await transport.transmit(packet, flood: true, scoped: true);
      expect(link.transmitted, hasLength(1));
      expect(transport.stats['sent'], 1);
      expect(transport.stats['flood_tx'], 1);
      expect(transport.airtimeMicrosFor(10), greaterThan(0));
      expect(
        transport.sendTimeoutMillisFor(packet, flood: true, scoped: true),
        greaterThan(0),
      );

      transport.addRxAirtime(10);
      transport.recordFrame(Packet()
        ..header = Packet.createHeader(payloadTypeTxtMsg, routeTypeDirect)
        ..payload = Uint8List.fromList([1]));
      expect(transport.stats['recv'], 1);
      expect(transport.stats['direct_rx'], 1);

      transport.recordMalformedFrame();
      expect(transport.stats['recv_errors'], 1);

      transport.resetCounters();
      expect(transport.stats['sent'], 0);
      expect(transport.stats['recv'], 0);
      await transport.waitForIdle();
    });

    test('suppresses transmissions while blocked', () async {
      final link = FakeDeviceLink();
      await link.connect();
      final guard = RuntimeGuard()..powerOff();
      final transport = PacketTransport(
        link: link,
        prefs: NodePrefs(),
        clock: VirtualClock(),
        localRouter: null,
        guard: guard,
        effectiveFloodScope: () => null,
        publicKey: () => _key(1),
      );

      await transport.transmit(
        Packet()
          ..header = Packet.createHeader(payloadTypeTxtMsg, routeTypeDirect)
          ..payload = Uint8List.fromList([1]),
        flood: false,
      );
      expect(link.transmitted, isEmpty);
    });
  });
}
