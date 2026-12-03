# pulsesync-mobile
PulseSync caregiver mobile app: per-patient vital cards and FCM push alerts (Flutter)

Android first. Staff sign in with their Firebase email and password, as on the dashboard; the app then registers the device's FCM token with the backend (`POST /v1/me/fcm-tokens`) so their alerts reach it, and unregisters and deletes it on sign-out (retried later if the phone is offline; see [Signing out offline](#alert-pushes)).

## Setup

1. Install Flutter 3.50 (stable), the version CI uses.
2. Install JDK 21 and point Flutter at it, e.g. with Homebrew:

   ```sh
   brew install openjdk@21
   flutter config --jdk-dir="$(brew --prefix openjdk@21)"
   ```

   `flutter doctor -v` should then show Java 21 under "Android toolchain". Release builds need it: the Android lint that AGP 9.3 runs on them (`lintVitalAnalyzeRelease`) calls `List.removeLast()`, which Java 21 added, so on JDK 17 it fails with `NoSuchMethodError` (#18).
3. Put the PulseSync Firebase project's Android config at `android/app/google-services.json`. Its package name must be `com.pulsesync.pulsesync_mobile`. It's committed on purpose: it identifies the Firebase project but holds no secrets.
4. `flutter pub get`. `pulsesync_schemas` comes from the private `pulsesync-backend` repo over SSH, pinned to a commit in `pubspec.yaml`, so your SSH key needs read access to it.

## Running

The API's base URL (through Kong) is set at build time and must use https:

```sh
flutter run --dart-define=API_BASE_URL=https://api.example.com
```

A user can only register for alerts if they're in the backend's `staff` table; otherwise the app says the account isn't on the staff list.

## Release builds

Release builds are signed with the PulseSync release key, never the debug key, and fail without one. Debug and profile builds need no key: Flutter signs profile builds with the debug key, so never distribute one. The keystore and its passwords stay out of git (`key.properties`, `*.jks` and `*.keystore` are ignored).

Locally, put them in `android/key.properties`:

```properties
storeFile=/absolute/path/to/pulsesync-release.jks
storePassword=...
keyAlias=upload
keyPassword=...
```

A relative `storeFile` is resolved from `android/app`. In CI, set `ANDROID_KEYSTORE_PATH`, `ANDROID_KEYSTORE_PASSWORD`, `ANDROID_KEY_ALIAS` and `ANDROID_KEY_PASSWORD` from secrets instead. A value set in `key.properties` wins over its variable; a blank one falls through to it.

To make a key (once; keep the keystore and passwords somewhere safe, outside the repo, since an app can only be updated with the key it was signed with):

```sh
mkdir -p ~/keys
keytool -genkeypair -v -keystore ~/keys/pulsesync-release.jks -alias upload \
  -keyalg RSA -keysize 2048 -validity 10000
```

`cd android && ./gradlew :app:signingReport` prints the SHA-1 of the debug and release keys, which the API key restriction below needs.

The whole app is `FLAG_SECURE` (`MainActivity.kt`): its screens show patient data, so Android blocks screenshots and screen recordings and blanks the recent-apps preview.

The app also requires a secure screen lock (a PIN, pattern or password; `KeyguardManager.isDeviceSecure`). Without one it shows only a screen asking for one, with a button to Android's security settings, and nothing else of the app, not even sign-in. It checks at launch and whenever the app comes back to the front, so removing the lock later hides the app again, once the check returns: until then, for a moment, the app shows what it showed before. A user already signed in stays registered for alerts meanwhile: their notifications carry no patient data (below).

## Before distribution

These are settings on the `pulsesync-48c25` Firebase project, not in this repo. Apply them before the app goes to anyone outside development:

- **Restrict the Android API key.** The key in `google-services.json` is public: anyone can read it out of the APK. It needs both kinds of restriction:
  - *API restrictions* limit it to the APIs the app calls. These are what keep it off other Google APIs.
  - *Application restrictions* limit it to `com.pulsesync.pulsesync_mobile` with the release SHA-1 and each developer's debug SHA-1. They only check headers the caller sends, which anyone can copy from the APK, so they stop casual reuse, not a determined attacker.

  In Google Cloud console that's APIs & Services → Credentials → "Android key (auto created by Firebase)". With gcloud, find the key and see what it has (`restrictions.apiTargets`; Firebase often restricts its keys already):

  ```sh
  gcloud services api-keys list --project=pulsesync-48c25
  gcloud services api-keys describe KEY_ID --project=pulsesync-48c25
  ```

  Then set both. Check the API list against Firebase's [API keys guide](https://firebase.google.com/docs/projects/api-keys) first; these are the ones Firebase Auth and FCM use:

  ```sh
  gcloud services api-keys update KEY_ID --project=pulsesync-48c25 \
    --api-target=service=identitytoolkit.googleapis.com \
    --api-target=service=securetoken.googleapis.com \
    --api-target=service=firebaseinstallations.googleapis.com \
    --api-target=service=fcmregistrations.googleapis.com \
    --allowed-application=sha1_fingerprint=RELEASE_SHA1,package_name=com.pulsesync.pulsesync_mobile \
    --allowed-application=sha1_fingerprint=DEBUG_SHA1,package_name=com.pulsesync.pulsesync_mobile
  ```

  Without `--append`, each kind of restriction the command names replaces that kind on the key, so name every API and SHA-1 each time. gcloud refuses to leave a key with no API restrictions. It also refuses, by default, a change that the key's traffic over the last 7 days wouldn't pass, such as a debug SHA-1 still in use that isn't listed. A build signed with a key that isn't listed can't sign in.
- **Turn on email enumeration protection.** Firebase console → Authentication → Settings → User actions. Without it, the Identity Toolkit API tells anyone which emails have accounts, whatever the sign-in screen says. In the same panel, untick **Enable create (sign-up)**: staff accounts are made by an admin and the app never signs anyone up, so leaving it on lets anyone holding the public API key create users. (The backend's `staff` check still keeps them from data.)
- **App Check is not used.** Its Android provider, Play Integrity, only attests apps installed from Google Play, and PulseSync is sideloaded, not on Play. Enforcing App Check for Auth would lock out every install. Revisit this if the app moves to Play.

## Alert pushes

The alert service (pulsesync-backend#10) sends each alert as a **data-only, high-priority** FCM message, so the app's code runs on arrival whether it's open, in the background or closed:

| Data key | Value |
| --- | --- |
| `type` | `alert` |
| `user_id` | the Firebase UID of the staff member it's for (the owner of the token it's sent to) |
| `alert` | the `pulsesync.v1.Alert` in Protobuf binary, base64-encoded, with `hops` set up to `dispatched_at`. The alert service strips it to `alert_id`, `severity`, `metric` and the hops: the patient ID, value and threshold don't go through Google (pulsesync-backend#42) |

An alert without its patient and reading shows as a generic "Critical: SpO₂ alert", with a pointer to the dashboard, never as a made-up "0%". The app drops anything else an alert push carries, such as a patient or reading, before it shows or saves the alert, so a misconfigured or forged one can't put patient data in a notification or on the phone. It also cuts alerts saved by older builds to the same fields when it reads them; their stored bytes go when they're pruned, after 30 days. The app will fetch the details once the backend serves alerts (pulsesync-backend#39), and show them only in the app.

Because pushes carry no patient data, they aren't signed. Someone holding the Firebase project's FCM send credentials could still forge an alert push: it would raise a false generic alert, be saved, and have its receipt reported, though it can't stand in for a real alert, whose ID can't be guessed. Details come only from the authenticated API. A push with a `notification` block is shown by Android as sent, without the app's code running (see below), so signing wouldn't stop that either: keep the FCM send credentials as close as any other production secret.

Don't add a `notification` block: the app shows the alert itself, on its high-priority "Critical alerts" channel, with the content hidden on a secure lock screen. Notifications never show the patient or reading, even once the app can fetch them: they also reach heads-up banners, apps with notification access and Android's notification history. As soon as its code runs, the app sets `hops.received_at` from the phone's clock. It then saves the alert for the signed-in user (a repeat delivery of the same `alert_id` to the same user is ignored) and shows it. A push whose `user_id` isn't the signed-in user is dropped unseen; this happens if the phone still has the previous user's token, say after an offline sign-out. So is any push while no one is signed in. The backend must send `user_id` (pulsesync-backend#10, #52) before this version of the app is used, or every alert is dropped; the app logs `alert push dropped: no or other recipient` when that happens. Signing out clears the alert notifications. The phone keeps alerts, reported or not, for 30 days.

**Signing out offline.** Sign-out unregisters the token and deletes it from FCM, but goes ahead if it can't, so a phone with no network can still be handed over. The backend then still maps the token to the signed-out user. So sign-out first records the delete as owed, the moment it starts, and clears that only once a delete succeeds. While no one is signed in, the app retries it: at launch, whenever the app comes to the front, when a push reaches the open app, and every 30 s backing off to 5 min while it runs, until one works. When someone signs in, their registration does the owed delete before fetching a token, so they get a new token that the backend can't map to anyone else, even if registering it then fails. If that delete fails too, they register the old token, which moves it to them on the backend (it has one owner per token), and that settles it. Fetching a token always waits for every delete still running, so a slow delete can't land on the new user's token; registration gives up after 15 s, as on any network failure, and Retry tries again. Only the delete is retried, since unregistering needs the old user's ID token; once deleted, FCM reports the token as unregistered and the backend drops it. What's left:

- **Until the delete lands** (say the phone stays off, or the app is never opened again), the signed-out user's alerts still reach the phone. The app drops them unseen, because no one is signed in, but the push itself (alert ID, severity, metric and hops) is on the device. Pushes that arrive while the app is closed don't trigger a retry: the background handler hears of a sign-in late, so a delete from it could hit the next user's new token. Ending it from the server side is pulsesync-backend#42's offboarding.
- **The next user signs in while still offline:** their registration's delete fails too, and nothing retries it while they're signed in until their registration is retried (the Retry button, or the next launch). Meanwhile the old user's pushes reach the phone once the network is back, and are dropped unseen.
- **Notification messages** (a `notification` block) are drawn by Android, without the app's code running, while the app is in the background, so nothing above would stop them. That's another reason the alert service mustn't send them.

For Experiment 1's per-hop latency, the app reports each `received_at` with `POST /v1/me/alert-receipts` (pulsesync-backend#52), in batches of up to 100:

```json
{"receipts": [{"alert_id": "…", "received_at": "2026-11-16T09:30:00.250Z", "delivery": "foreground"}]}
```

- **`delivery`:** `foreground` if the push reached the running app. `background` if it went through FCM's background handler, whose time also includes starting a Dart isolate, and the app's process too if it wasn't running. Analyse the two separately.
- **The endpoint must be idempotent:** the app and its background handler can send the same receipt twice. Keep the first `received_at` per user and `alert_id`.
- **Unknown alert IDs** should be ignored and the batch answered with 2xx.
- **Retries:** the app keeps receipts until a 2xx, and retries after anything except 400 or 422, including a 404 before the endpoint is deployed. A 400 or 422 means the batch is malformed: it's marked rejected so it can't block the receipts after it. So answer 400 or 422 only for a malformed body, never for a single unknown or unrelated ID.
- **Clock:** `received_at` is the phone's clock, so keep the phone's automatic time on for experiment runs.
- **Known risk:** on Android, firebase_messaging passes foreground pushes through `LiveData.postValue`, which keeps only the latest value. Pushes that arrive within a few milliseconds of each other while the app is open can lose all but the last, so burst runs should count missing receipts.

## Checks

```sh
dart format --output=none --set-exit-if-changed lib test
flutter analyze
flutter test
```

CI runs the same on every pull request. To fetch `pulsesync_schemas` it needs a `BACKEND_DEPLOY_KEY` secret: the private half of a read-only deploy key added to `pulsesync-backend`. CI unloads the key once dependencies are fetched. GitHub doesn't give the secret to Dependabot or fork pull requests, so their CI fails at `flutter pub get`; keep "Send secrets to workflows from fork pull requests" off.
