# pulsesync-mobile
PulseSync caregiver mobile app: per-patient vital cards and FCM push alerts (Flutter)

Android first. Staff sign in with their Firebase email and password, as on the dashboard; the app then registers the device's FCM token with the backend (`POST /v1/me/fcm-tokens`) so their alerts reach it, and unregisters and deletes it on sign-out (retried later if the phone is offline; see [Signing out offline](#alert-pushes)).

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

## Alert pushes

The alert service (pulsesync-backend#10) sends each alert as a **data-only, high-priority** FCM message, so the app's code runs on arrival whether it's open, in the background or closed:

| Data key | Value |
| --- | --- |
| `type` | `alert` |
| `user_id` | the Firebase UID of the staff member it's for (the owner of the token it's sent to) |
| `alert` | the `pulsesync.v1.Alert` in Protobuf binary, base64-encoded, with `hops` set up to `dispatched_at`. The alert service strips it to `alert_id`, `severity`, `metric` and the hops: the patient ID, value and threshold don't go through Google (pulsesync-backend#42) |

An alert without its patient and reading shows as a generic "Critical: SpO₂ alert", with a pointer to the dashboard, never as a made-up "0%". The app will fetch the details once the backend serves alerts (pulsesync-backend#39).

Don't add a `notification` block: the app shows the alert itself, on its high-priority "Critical alerts" channel, with the content hidden on a secure lock screen. That hides even the generic text today, since the app will show the patient and reading once it can fetch them (pulsesync-backend#39). As soon as its code runs, the app sets `hops.received_at` from the phone's clock. It then saves the alert for the signed-in user (a repeat delivery of the same `alert_id` to the same user is ignored) and shows it. A push whose `user_id` isn't the signed-in user is dropped unseen; this happens if the phone still has the previous user's token, say after an offline sign-out. So is any push while no one is signed in. The backend must send `user_id` (pulsesync-backend#10, #52) before this version of the app is used, or every alert is dropped; the app logs `alert push dropped: no or other recipient` when that happens. Signing out clears the alert notifications. The phone keeps alerts, reported or not, for 30 days.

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
