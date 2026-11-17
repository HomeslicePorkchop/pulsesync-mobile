// Ported from pulsesync-dashboard's src/live/rulesLoader.test.ts.
import 'dart:async';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pulsesync_mobile/api/api_client.dart';
import 'package:pulsesync_mobile/api/models.dart';
import 'package:pulsesync_mobile/live/rules_loader.dart';

class Setup {
  Setup(this.async, {double random = 0}) {
    loader = RulesLoader(
      (id) {
        fetched.add(id);
        final c = Completer<List<Threshold>>();
        pending[id] = c;
        return c.future;
      },
      (id, rules, at) => delivered.add((id, at)),
      now: () => clock.now().millisecondsSinceEpoch,
      random: () => random,
    );
  }

  final FakeAsync async;
  late final RulesLoader loader;
  final fetched = <String>[];
  final pending = <String, Completer<List<Threshold>>>{};
  final delivered = <(String, int)>[];

  late final clock = async.getClock(DateTime.utc(2026, 11, 16, 9));

  void tick(int ms) => async.elapse(Duration(milliseconds: ms));
}

ApiException limited([int? retryAfterMs]) => ApiException(
  429,
  null,
  'limited',
  retryAfter: retryAfterMs == null
      ? null
      : Duration(milliseconds: retryAfterMs),
);

void main() {
  test("fetches at most two patients' rules at a time, and each patient once at a time", () {
    fakeAsync((async) {
      final t = Setup(async);
      for (final id in ['p1', 'p2', 'p3', 'p1']) {
        t.loader.request(id);
      }
      expect(t.fetched, ['p1', 'p2']);
      t.pending['p1']!.complete([]);
      t.tick(0);
      expect(t.delivered.single.$1, 'p1');
      expect(t.fetched, ['p1', 'p2', 'p3']);
    });
  });

  test('passes on when each request was made', () {
    fakeAsync((async) {
      final t = Setup(async);
      final at = t.clock.now().millisecondsSinceEpoch;
      t.loader.request('p1');
      t.tick(500);
      t.pending['p1']!.complete([]);
      t.tick(0);
      expect(t.delivered.single, ('p1', at));
    });
  });

  test('asks again after a request that was already on the way when asked', () {
    fakeAsync((async) {
      final t = Setup(async);
      t.loader
        ..request('p1')
        ..request('p1');
      expect(t.fetched, hasLength(1));
      t.pending['p1']!.complete([]);
      t.tick(0);
      expect(t.fetched, hasLength(2));
      t.pending['p1']!.complete([]);
      t.tick(0);
      expect(t.fetched, hasLength(2));
    });
  });

  test('pauses for a minute after a 429, then retries', () {
    fakeAsync((async) {
      final t = Setup(async);
      t.loader
        ..request('p1')
        ..request('p2')
        ..request('p3');
      t.pending['p1']!.completeError(limited());
      t.tick(0);
      expect(t.fetched, hasLength(2));
      t.tick(60000 - 1);
      expect(t.fetched, hasLength(2));
      t.tick(1);
      expect(t.fetched, ['p1', 'p2', 'p1']);
    });
  });

  test("pauses as long as a 429's Retry-After says", () {
    fakeAsync((async) {
      final t = Setup(async)..loader.request('p1');
      t.pending['p1']!.completeError(limited(5000));
      t.tick(4999);
      expect(t.fetched, hasLength(1));
      t.tick(1);
      expect(t.fetched, hasLength(2));
    });
  });

  test('pauses at least a second, even if Retry-After says 0', () {
    fakeAsync((async) {
      final t = Setup(async)..loader.request('p1');
      t.pending['p1']!.completeError(limited(0));
      t.tick(999);
      expect(t.fetched, hasLength(1));
      t.tick(1);
      expect(t.fetched, hasLength(2));
    });
  });

  test("adds up to 5 s to a pause at random, so phones don't all come back at once", () {
    fakeAsync((async) {
      final t = Setup(async, random: 0.5)..loader.request('p1');
      t.pending['p1']!.completeError(limited(5000));
      t.tick(7499);
      expect(t.fetched, hasLength(1));
      t.tick(1);
      expect(t.fetched, hasLength(2));
    });
  });

  test('counts a Retry-After from when the reply arrived', () {
    fakeAsync((async) {
      final t = Setup(async)..loader.request('p1');
      t.tick(3000);
      t.pending['p1']!.completeError(limited(5000));
      t.tick(4999);
      expect(t.fetched, hasLength(1));
      t.tick(1);
      expect(t.fetched, hasLength(2));
    });
  });

  for (final status in [403, 404]) {
    test('never asks again for a patient after a $status', () {
      fakeAsync((async) {
        final t = Setup(async)..loader.request('p1');
        t.pending['p1']!.completeError(ApiException(status, null, 'no'));
        t.tick(0);
        t.loader.request('p1');
        expect(t.fetched, hasLength(1));
      });
    });
  }

  test('asks again on the next request after another failure', () {
    fakeAsync((async) {
      final t = Setup(async)..loader.request('p1');
      t.pending['p1']!.completeError(const ApiException(503, 'busy', 'busy'));
      t.tick(0);
      t.loader.request('p1');
      expect(t.fetched, hasLength(2));
    });
  });

  test('does nothing once stopped', () {
    fakeAsync((async) {
      final t = Setup(async)..loader.request('p1');
      t.loader.stop();
      t.pending['p1']!.complete([]);
      t.tick(0);
      t.loader.request('p2');
      expect(t.delivered, isEmpty);
      expect(t.fetched, hasLength(1));
    });
  });
}
