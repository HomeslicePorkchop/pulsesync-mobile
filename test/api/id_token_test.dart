import 'package:flutter_test/flutter_test.dart';
import 'package:pulsesync_mobile/api/id_token.dart';

void main() {
  late String? current;
  late Map<String, dynamic>? claims;
  late int fetches;
  bool? lastForce;

  Future<String?> token() => sessionIdToken(
    uid: 'nurse-a',
    currentUid: () => current,
    fetch: (forceRefresh) async {
      fetches++;
      lastForce = forceRefresh;
      return (token: 'id-token', claims: claims);
    },
  )();

  setUp(() {
    current = 'nurse-a';
    claims = {'user_id': 'nurse-a', 'sub': 'nurse-a'};
    fetches = 0;
  });

  test("returns the session user's token", () async {
    expect(await token(), 'id-token');
  });

  test('returns nothing once someone else is signed in', () async {
    current = 'nurse-b';
    expect(await token(), isNull);
    expect(fetches, 0);
  });

  test('returns nothing after sign-out', () async {
    current = null;
    expect(await token(), isNull);
  });

  test("returns nothing if the token turns out to be another user's", () async {
    // The cached user still says nurse-a, but natively nurse-b signed in.
    claims = {'user_id': 'nurse-b', 'sub': 'nurse-b'};
    expect(await token(), isNull);
  });

  test('falls back to the sub claim', () async {
    claims = {'sub': 'nurse-a'};
    expect(await token(), 'id-token');
  });

  test('returns nothing for a token without claims', () async {
    claims = null;
    expect(await token(), isNull);
  });

  test('passes a forced refresh through', () async {
    final source = sessionIdToken(
      uid: 'nurse-a',
      currentUid: () => 'nurse-a',
      fetch: (forceRefresh) async {
        lastForce = forceRefresh;
        return (token: 't', claims: {'user_id': 'nurse-a'});
      },
    );
    await source(forceRefresh: true);
    expect(lastForce, isTrue);
    await source();
    expect(lastForce, isFalse);
  });
}
