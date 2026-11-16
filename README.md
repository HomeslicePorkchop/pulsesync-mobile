# pulsesync-mobile
PulseSync caregiver mobile app: per-patient vital cards and FCM push alerts (Flutter)

Android first. Staff sign in with their Firebase email and password, as on the dashboard; the app then registers the device's FCM token with the backend (`POST /v1/me/fcm-tokens`) so their alerts reach it, and unregisters it on sign-out.

## Setup

1. Install Flutter 3.50 (stable), the version CI uses.
2. Put the PulseSync Firebase project's Android config at `android/app/google-services.json`. Its package name must be `com.pulsesync.pulsesync_mobile`. It's committed on purpose: it identifies the Firebase project but holds no secrets.
3. `flutter pub get`. `pulsesync_schemas` comes from the private `pulsesync-backend` repo over SSH, pinned to a commit in `pubspec.yaml`, so your SSH key needs read access to it.

## Running

The API's base URL (through Kong) is set at build time and must use https:

```sh
flutter run --dart-define=API_BASE_URL=https://api.example.com
```

A user can only register for alerts if they're in the backend's `staff` table; otherwise the app says the account isn't on the staff list.

## Checks

```sh
dart format --output=none --set-exit-if-changed lib test
flutter analyze
flutter test
```

CI runs the same on every pull request. To fetch `pulsesync_schemas` it needs a `BACKEND_DEPLOY_KEY` secret: the private half of a read-only deploy key added to `pulsesync-backend`. CI unloads the key once dependencies are fetched. GitHub doesn't give the secret to Dependabot or fork pull requests, so their CI fails at `flutter pub get`; keep "Send secrets to workflows from fork pull requests" off.
