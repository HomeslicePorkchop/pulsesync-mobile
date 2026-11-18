import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:pulsesync_mobile/push/token_registrar.dart';

import 'fakes.dart';

void main() {
  late FakePushTokens inner;
  late OrderedPushTokens tokens;

  setUp(() {
    inner = FakePushTokens();
    tokens = OrderedPushTokens(inner);
  });

  test('getToken waits for a delete still running', () async {
    inner.deleting = Completer();
    final deleting = tokens.deleteToken();
    String? got;
    tokens.getToken().then((t) => got = t);
    await pumpEventQueue();
    expect(got, isNull);

    inner.token = 'fcm-2';
    inner.deleting!.complete();
    await deleting;
    await pumpEventQueue();
    expect(got, 'fcm-2');
  });

  test('getToken waits even when the caller gave up on the delete', () async {
    inner.deleting = Completer();
    await expectLater(
      tokens.deleteToken().timeout(const Duration(milliseconds: 10)),
      throwsA(isA<TimeoutException>()),
    );
    var got = false;
    tokens.getToken().then((_) => got = true);
    await pumpEventQueue();
    expect(got, isFalse);

    inner.deleting!.complete();
    await pumpEventQueue();
    expect(got, isTrue);
  });

  test('getToken waits for every delete, not just the latest', () async {
    // The first hangs (Dart gave up on it); the second finishes at once.
    final first = inner.deleting = Completer();
    unawaited(tokens.deleteToken().catchError((Object _) {}));
    inner.deleting = null;
    await tokens.deleteToken();
    var got = false;
    tokens.getToken().then((_) => got = true);
    await pumpEventQueue();
    expect(got, isFalse);

    first.complete();
    await pumpEventQueue();
    expect(got, isTrue);
  });

  test('getToken also waits for a delete begun while it waited', () async {
    final first = inner.deleting = Completer();
    unawaited(tokens.deleteToken());
    var got = false;
    tokens.getToken().then((_) => got = true);
    await pumpEventQueue();
    // A second delete starts while getToken waits on the first.
    final second = inner.deleting = Completer();
    unawaited(tokens.deleteToken());

    first.complete();
    await pumpEventQueue();
    expect(inner.gets, 0);
    expect(got, isFalse);

    second.complete();
    await pumpEventQueue();
    expect(got, isTrue);
  });

  test('a delete waits for a fetch still running', () async {
    final log = inner.log = [];
    inner.logFetches = true;
    final fetching = inner.fetching = Completer();
    // A fetch the caller gave up on, still minting a token natively.
    unawaited(tokens.getToken());
    await pumpEventQueue();
    final deleting = tokens.deleteToken();
    await pumpEventQueue();
    expect(inner.deletes, 0);

    fetching.complete();
    await deleting;
    expect(log, ['getToken done', 'deleteToken done']);
  });

  test("a fetch waiting for a delete doesn't hold the delete up", () async {
    final deleting = inner.deleting = Completer();
    final delete = tokens.deleteToken();
    final fetch = tokens.getToken();
    deleting.complete();
    await delete;
    expect(await fetch, 'fcm-1');
  });

  test('a failed delete lets getToken go ahead, and still fails', () async {
    inner.deleteError = http.ClientException('offline');
    await expectLater(
      tokens.deleteToken(),
      throwsA(isA<http.ClientException>()),
    );

    expect(await tokens.getToken(), 'fcm-1');
  });

  test('no delete, no wait', () async {
    expect(await tokens.getToken(), 'fcm-1');
  });
}
