import 'package:firebase_auth/firebase_auth.dart';

/// An ID token source for one user's session; forceRefresh gets a new token
/// rather than Firebase's cached one. It fits [IdTokenSource] too.
typedef SessionIdToken = Future<String?> Function({bool forceRefresh});

/// An ID token source for user's session: it returns a token only while
/// user is still the one signed in, so the session's requests fail (401,
/// retried later) rather than go out as the next user.
///
/// FlutterFire's User.getIdToken returns a token for whoever is signed in
/// natively at that moment, not for user, and a background isolate's
/// cached currentUser can lag behind a switch made in the app. So it also
/// checks the token's own uid claim.
SessionIdToken boundIdToken(FirebaseAuth auth, User user) => sessionIdToken(
  uid: user.uid,
  currentUid: () => auth.currentUser?.uid,
  fetch: (forceRefresh) async {
    final result = await user.getIdTokenResult(forceRefresh);
    return (token: result.token, claims: result.claims);
  },
);

/// [boundIdToken]'s logic, apart from Firebase so it can be tested.
SessionIdToken sessionIdToken({
  required String uid,
  required String? Function() currentUid,
  required Future<({String? token, Map<String, dynamic>? claims})> Function(
    bool forceRefresh,
  )
  fetch,
}) => ({bool forceRefresh = false}) async {
  if (currentUid() != uid) return null;
  final (:token, :claims) = await fetch(forceRefresh);
  // Firebase ID tokens carry the uid as user_id, and as sub.
  final owner = claims?['user_id'] ?? claims?['sub'];
  return owner == uid ? token : null;
};
