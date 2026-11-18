import 'dart:async';

import 'package:firebase_auth/firebase_auth.dart';

/// A user whose ID token is `token-<uid>`, carrying the uid as its claim.
class FakeUser implements User {
  FakeUser(this.uid);

  @override
  final String uid;

  @override
  String get email => '$uid@example.com';

  @override
  Future<IdTokenResult> getIdTokenResult([bool forceRefresh = false]) async =>
      _FakeIdTokenResult(uid);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeIdTokenResult implements IdTokenResult {
  _FakeIdTokenResult(this._uid);

  final String _uid;

  @override
  String get token => 'token-$_uid';

  @override
  Map<String, dynamic> get claims => {'user_id': _uid};

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Firebase's auth as far as the app uses it: who is signed in, and sign-ins
/// and sign-outs as [authStateChanges] reports them.
class FakeAuth implements FirebaseAuth {
  FakeAuth([this.currentUser]);

  @override
  User? currentUser;

  final _changes = StreamController<User?>.broadcast();

  /// When set, signOut notes here when it has signed out.
  List<String>? log;

  /// When set, signOut fails with it, like no network.
  Object? signOutError;

  /// As FlutterFire's: the current user first, then changes, without a
  /// sign-out repeated while signed out.
  @override
  Stream<User?> authStateChanges() async* {
    var signedOut = currentUser == null;
    yield currentUser;
    yield* _changes.stream.where((user) {
      if (user == null && signedOut) return false;
      signedOut = user == null;
      return true;
    });
  }

  /// user signing in, or null signing out, in the app or elsewhere.
  void change(User? user) {
    currentUser = user;
    _changes.add(user);
  }

  @override
  Future<void> signOut() async {
    if (signOutError case final e?) throw e;
    log?.add('signOut');
    change(null);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
