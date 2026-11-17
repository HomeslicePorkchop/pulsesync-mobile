import 'package:firebase_auth/firebase_auth.dart';

import 'api_client.dart';

/// An ID token source for user's session: it returns a token only while
/// user is still the one signed in, so the session's requests fail (401,
/// retried later) rather than go out as the next user.
///
/// FlutterFire's User.getIdToken returns a token for whoever is signed in
/// natively at that moment, not for user, and a background isolate's
/// cached currentUser can lag behind a switch made in the app. So it also
/// checks the token's own uid claim.
IdTokenSource boundIdToken(FirebaseAuth auth, User user) => sessionIdToken(
  uid: user.uid,
  currentUid: () => auth.currentUser?.uid,
  fetch: () async {
    final result = await user.getIdTokenResult();
    return (token: result.token, claims: result.claims);
  },
);

/// [boundIdToken]'s logic, apart from Firebase so it can be tested.
IdTokenSource sessionIdToken({
  required String uid,
  required String? Function() currentUid,
  required Future<({String? token, Map<String, dynamic>? claims})> Function()
  fetch,
}) => () async {
  if (currentUid() != uid) return null;
  final (:token, :claims) = await fetch();
  // Firebase ID tokens carry the uid as user_id, and as sub.
  final owner = claims?['user_id'] ?? claims?['sub'];
  return owner == uid ? token : null;
};
