import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pulsesync_mobile/screens/sign_in_screen.dart';

void main() {
  Future<List<(String, String)>> pump(
    WidgetTester tester, {
    Object? error,
  }) async {
    final attempts = <(String, String)>[];
    await tester.pumpWidget(
      MaterialApp(
        home: SignInScreen(
          signIn: (email, password) async {
            attempts.add((email, password));
            if (error != null) throw error;
          },
        ),
      ),
    );
    return attempts;
  }

  testWidgets("doesn't sign in with empty fields", (tester) async {
    final attempts = await pump(tester);
    await tester.tap(find.text('Sign in'));
    await tester.pump();

    expect(attempts, isEmpty);
    expect(find.text('Enter your email'), findsOneWidget);
    expect(find.text('Enter your password'), findsOneWidget);
  });

  testWidgets('signs in with the trimmed email', (tester) async {
    final attempts = await pump(tester);
    await tester.enterText(
      find.widgetWithText(TextFormField, 'Email'),
      ' nurse@example.com ',
    );
    await tester.enterText(
      find.widgetWithText(TextFormField, 'Password'),
      ' pw ',
    );
    await tester.tap(find.text('Sign in'));
    await tester.pump();

    expect(attempts, [('nurse@example.com', ' pw ')]);
  });

  testWidgets('shows a wrong password plainly', (tester) async {
    await pump(
      tester,
      error: FirebaseAuthException(code: 'invalid-credential'),
    );
    await tester.enterText(
      find.widgetWithText(TextFormField, 'Email'),
      'nurse@example.com',
    );
    await tester.enterText(
      find.widgetWithText(TextFormField, 'Password'),
      'bad',
    );
    await tester.tap(find.text('Sign in'));
    await tester.pump();

    expect(find.text('The email or password is wrong.'), findsOneWidget);
  });
}
