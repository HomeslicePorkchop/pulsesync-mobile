import 'package:flutter_test/flutter_test.dart';

import 'fake_auth.dart';

void main() {
  // The gate's launch test relies on it: without this first event, it
  // passes whatever the gate does with the user it already has.
  test('first reports who is signed in, as FlutterFire does', () async {
    final nurse = FakeUser('nurse-a');
    expect(await FakeAuth(nurse).authStateChanges().first, nurse);
    expect(await FakeAuth().authStateChanges().first, isNull);
  });
}
