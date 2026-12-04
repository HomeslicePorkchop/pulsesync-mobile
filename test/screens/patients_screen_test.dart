import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pulsesync_mobile/api/api_client.dart';
import 'package:pulsesync_mobile/live/live_feed.dart';
import 'package:pulsesync_mobile/screens/patients_screen.dart';
import 'package:pulsesync_schemas/pulsesync_schemas.dart';

/// A socket the test drives.
class TestSocket implements LiveSocket {
  TestSocket(this.onMessage, this.onClose);

  final void Function(String) onMessage;
  final void Function(int?, String?) onClose;
  final sent = <Map<String, dynamic>>[];
  int? closedWith;

  void receive(Map<String, Object?> event) => onMessage(jsonEncode(event));

  @override
  void send(String data) => sent.add(jsonDecode(data) as Map<String, dynamic>);

  @override
  void close(int code, String reason) => closedWith = code;
}

class Backend {
  Map<String, Object?> follows = {'patient_ids': [], 'wards': []};
  final puts = <Object?>[];
  final sockets = <TestSocket>[];
  var followsGets = 0;
  var historyGets = 0;
  bool failLoads = false;

  /// Answers history requests for ranges it holds, until completed.
  final historyGates = <String, Completer<void>>{};

  /// What PUT /v1/me/follows answers instead of saving, if set.
  http.Response? putReply;
  List<Map<String, Object?>> wards = [
    {'name': 'ICU', 'patients': 2},
    {'name': 'Ward B', 'patients': 1},
  ];

  final patients = [
    {
      'id': 'p2',
      'display_name': 'Bea',
      'ward': 'ICU',
      'device_ids': ['d2'],
    },
    {
      'id': 'p1',
      'display_name': 'Al',
      'ward': 'ICU',
      'device_ids': ['d1'],
    },
    {
      'id': 'p3',
      'display_name': 'Cy',
      'ward': 'Ward B',
      'device_ids': ['d3'],
    },
  ];

  late final api = PulseSyncApi(
    client: MockClient((r) async {
      final path = r.url.path;
      Object? body;
      if (failLoads) return http.Response('', 503);
      if (path == '/v1/me/follows') {
        if (r.method == 'GET') followsGets++;
        if (r.method == 'PUT' && putReply != null) return putReply!;
        if (r.method == 'PUT') {
          puts.add(jsonDecode(r.body));
          follows = jsonDecode(r.body) as Map<String, Object?>;
        }
        body = follows;
      } else if (path == '/v1/patients') {
        body = {'patients': patients};
      } else if (path == '/v1/wards') {
        body = {'wards': wards};
      } else if (path.endsWith('/telemetry')) {
        historyGets++;
        final from = r.url.queryParameters['from']!;
        final span = DateTime.now().difference(DateTime.parse(from)).inMinutes;
        await historyGates[span > 30 ? '1h' : '15m']?.future;
        body = {
          'from': from,
          'to': DateTime.now().toUtc().toIso8601String(),
          'bucket_seconds': 1,
          'points': [
            {
              't': DateTime.now()
                  .toUtc()
                  .subtract(const Duration(minutes: 1))
                  .toIso8601String(),
              'count': 1,
              'heart_rate': {'avg': 70, 'min': 68, 'max': 72},
              'spo2': null,
              'temperature': null,
            },
          ],
        };
      } else if (path.endsWith('/thresholds')) {
        body = {'thresholds': []};
      } else {
        return http.Response('', 404);
      }
      return http.Response(jsonEncode(body), 200);
    }),
    baseUrl: Uri.parse('https://api.example.com'),
    idToken: () async => 'tok',
  );

  LiveFeed createFeed({
    required void Function(LiveData) onData,
    required void Function(LiveStatus) onStatus,
    required void Function(List<String>, List<Alert>) onSubscribed,
  }) => LiveFeed(
    url: Uri.parse('wss://api.example.com/v1/live'),
    getToken: (_) async => 'tok',
    onData: onData,
    onStatus: onStatus,
    onSubscribed: onSubscribed,
    connect: (url, {required onMessage, required onClose}) async {
      final s = TestSocket(onMessage, onClose);
      sockets.add(s);
      return s;
    },
  );

  /// Acknowledges the latest socket's auth, as the server does.
  void goLive() => sockets.last.receive({'subscribed': {}});
}

Future<void> pumpScreen(WidgetTester tester, Backend b) async {
  await tester.pumpWidget(
    MaterialApp(
      home: PatientsScreen(api: b.api, createFeed: b.createFeed),
    ),
  );
  await tester.pump();
  await tester.pump();
}

void main() {
  testWidgets(
    'asks the user to choose whom to follow when they follow no one',
    (tester) async {
      final b = Backend();
      await pumpScreen(tester, b);

      expect(
        find.textContaining("You don't follow any patients yet"),
        findsOneWidget,
      );
      expect(find.text('Choose who to follow'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'shows a live card for each followed patient, by name, updating live',
    (tester) async {
      final b = Backend()
        ..follows = {
          'patient_ids': ['p3'],
          'wards': ['ICU'],
        };
      await pumpScreen(tester, b);

      // Everyone in ICU plus Cy, by name.
      final names = tester
          .widgetList<Text>(find.byType(Text))
          .map((t) => t.data)
          .toList();
      expect(names.where((n) => ['Al', 'Bea', 'Cy'].contains(n)), [
        'Al',
        'Bea',
        'Cy',
      ]);
      expect(find.text('Connecting to live data…'), findsOneWidget);

      b.goLive();
      expect(b.sockets.last.sent.last, {
        'subscribe': {
          'patientIds': ['p3'],
          'wards': ['ICU'],
        },
      });
      b.sockets.last.receive({
        'telemetry': {
          'deviceId': 'd1',
          'patientId': 'p1',
          'heartRateBpm': 72,
          'spo2Percent': 97,
          'ingestedAt': DateTime.now().toUtc().toIso8601String(),
        },
      });
      await tester.pump(const Duration(seconds: 1));
      expect(find.text('72 bpm'), findsOneWidget);
      expect(find.text('97 %'), findsOneWidget);
      expect(find.text('Normal'), findsOneWidget);

      b.sockets.last.receive({
        'alert': {
          'alertId': 'a1',
          'patientId': 'p1',
          'metric': 'METRIC_SPO2',
          'severity': 'SEVERITY_CRITICAL',
          'value': 85,
          'threshold': 90,
        },
      });
      await tester.pump(const Duration(seconds: 1));
      // Al's card turns critical; the others stay as they were.
      expect(find.text('Critical'), findsOneWidget);
      expect(find.text('Normal'), findsNothing);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    "shows a disconnect alert on the patient's card until it clears",
    (tester) async {
      final b = Backend()
        ..follows = {
          'patient_ids': ['p1'],
          'wards': [],
        };
      await pumpScreen(tester, b);
      b.goLive();
      b.sockets.last.receive({
        'alert': {
          'alertId': 'disc-1',
          'patientId': 'p1',
          'metric': 'METRIC_DEVICE_CONNECTION',
          'severity': 'SEVERITY_WARNING',
          'value': 6,
          'threshold': 5,
        },
      });
      await tester.pump(const Duration(seconds: 1));
      expect(find.text('Warning'), findsOneWidget);
      expect(find.text('Device silent for 6 s'), findsOneWidget);

      b.sockets.last.receive({
        'alertCleared': {
          'alertId': 'disc-1',
          'patientId': 'p1',
          'metric': 'METRIC_DEVICE_CONNECTION',
          'severity': 'SEVERITY_WARNING',
        },
      });
      await tester.pump(const Duration(seconds: 1));
      expect(find.text('Warning'), findsNothing);
      expect(find.textContaining('Device silent for'), findsNothing);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('keeps the disconnect after its clear while the device is still '
      'disconnected, without its seconds', (tester) async {
    final b = Backend()
      ..follows = {
        'patient_ids': ['p1'],
        'wards': [],
      };
    await pumpScreen(tester, b);
    b.goLive();
    b.sockets.last
      ..receive({
        'deviceStatus': {
          'deviceId': 'd1',
          'state': 'DEVICE_STATE_DISCONNECTED',
          'lastSeenAt': '2026-11-10T12:00:00Z',
        },
      })
      ..receive({
        'alert': {
          'alertId': 'disc-1',
          'patientId': 'p1',
          'metric': 'METRIC_DEVICE_CONNECTION',
          'severity': 'SEVERITY_WARNING',
          'value': 6,
          'threshold': 5,
        },
      })
      ..receive({
        'alertCleared': {'alertId': 'disc-1', 'patientId': 'p1'},
      });
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('Warning'), findsOneWidget);
    expect(find.text('Device silent'), findsOneWidget);
    expect(find.textContaining('Device silent for'), findsNothing);

    b.sockets.last.receive({
      'deviceStatus': {
        'deviceId': 'd1',
        'state': 'DEVICE_STATE_ONLINE',
        'lastSeenAt': '2026-11-10T12:00:30Z',
      },
    });
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('Warning'), findsNothing);
    expect(find.textContaining('Device silent'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('closes the feed in the background and reconnects on return', (
    tester,
  ) async {
    final b = Backend()
      ..follows = {
        'patient_ids': [],
        'wards': ['ICU'],
      };
    await pumpScreen(tester, b);
    b.goLive();
    await tester.pump();

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump();
    expect(b.sockets.single.closedWith, 1000);

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    await tester.pump();
    // A new connection straight away, not after a backoff.
    expect(b.sockets, hasLength(2));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('saves whom to follow and shows them', (tester) async {
    final b = Backend();
    await pumpScreen(tester, b);

    await tester.tap(find.text('Choose who to follow'));
    await tester.pumpAndSettle();
    // The ward's checkbox, listed before patients (Cy's subtitle says Ward B too).
    await tester.tap(find.widgetWithText(CheckboxListTile, 'Ward B').first);
    await tester.pump();
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();

    expect(b.puts.single, {
      'patient_ids': [],
      'wards': ['Ward B'],
    });
    expect(find.text('Cy'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets("opens a patient's live card and recent history", (tester) async {
    final b = Backend()
      ..follows = {
        'patient_ids': ['p1'],
        'wards': [],
      };
    await pumpScreen(tester, b);
    b.goLive();
    await tester.pump();

    await tester.tap(find.text('Al'));
    await tester.pumpAndSettle(const Duration(seconds: 1));

    expect(find.text('15 min'), findsOneWidget);
    expect(
      find.textContaining('HR over the last 15 minutes: average 70 bpm'),
      findsOneWidget,
    );
    expect(
      find.text('No SpO₂ readings in the last 15 minutes.'),
      findsOneWidget,
    );
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets("a mere inactive spell (the notification shade) doesn't reload", (
    tester,
  ) async {
    final b = Backend()
      ..follows = {
        'patient_ids': [],
        'wards': ['ICU'],
      };
    await pumpScreen(tester, b);
    final gets = b.followsGets;
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(b.followsGets, gets);
    expect(b.sockets, hasLength(1));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('says so when a refresh fails, keeping the cards', (
    tester,
  ) async {
    final b = Backend()
      ..follows = {
        'patient_ids': ['p1'],
        'wards': [],
      };
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: PatientsScreen(api: b.api, createFeed: b.createFeed),
        ),
      ),
    );
    await tester.pump();
    await tester.pump();
    b.failLoads = true;
    await tester.drag(find.text('Al'), const Offset(0, 400));
    await tester.pumpAndSettle(const Duration(seconds: 1));
    expect(find.text("Couldn't refresh your patients."), findsOneWidget);
    expect(find.text('Al'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  group('follow editor', () {
    testWidgets(
      'shows a followed ward that has emptied, so it can be unticked',
      (tester) async {
        final b = Backend()
          ..follows = {
            'patient_ids': [],
            'wards': ['Gone', 'ICU'],
          };
        await pumpScreen(tester, b);
        await tester.tap(find.byTooltip('Choose who to follow'));
        await tester.pumpAndSettle();

        expect(find.text('No patients now'), findsOneWidget);
        await tester.tap(find.widgetWithText(CheckboxListTile, 'Gone'));
        await tester.pump();
        await tester.tap(find.text('Save'));
        await tester.pumpAndSettle();
        expect(b.puts.single, {
          'patient_ids': [],
          'wards': ['ICU'],
        });
        await tester.pumpWidget(const SizedBox());
      },
    );

    testWidgets("explains a save the server refused, and stays open", (
      tester,
    ) async {
      final b = Backend()
        ..putReply = http.Response(
          jsonEncode({
            'error': 'unknown_follows',
            'message': 'no patients in wards: Gone',
          }),
          400,
        );
      await pumpScreen(tester, b);
      await tester.tap(find.text('Choose who to follow'));
      await tester.pumpAndSettle();
      // The ward's own entry, listed first (patients' subtitles say ICU too).
      await tester.tap(find.widgetWithText(CheckboxListTile, 'ICU').first);
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      expect(
        find.textContaining('Some of these no longer exist'),
        findsOneWidget,
      );
      expect(find.text('Follow'), findsOneWidget); // still on the editor
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets("offers to try again when the lists don't load", (
      tester,
    ) async {
      final b = Backend();
      await pumpScreen(tester, b);
      b.failLoads = true;
      await tester.tap(find.text('Choose who to follow'));
      await tester.pumpAndSettle();
      expect(
        find.text("Couldn't load the wards and patients."),
        findsOneWidget,
      );
      b.failLoads = false;
      await tester.tap(find.text('Try again'));
      await tester.pumpAndSettle();
      expect(find.text('No patients now'), findsNothing);
      expect(find.widgetWithText(CheckboxListTile, 'Ward B'), findsWidgets);
      await tester.pumpWidget(const SizedBox());
    });
  });

  group('patient screen', () {
    Future<void> openAl(WidgetTester tester, Backend b) async {
      await pumpScreen(tester, b);
      b.goLive();
      await tester.pump();
      await tester.tap(find.text('Al'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
    }

    testWidgets(
      "a slow reply for the range left behind doesn't replace the new one",
      (tester) async {
        final b = Backend()
          ..follows = {
            'patient_ids': ['p1'],
            'wards': [],
          };
        b.historyGates['15m'] = Completer();
        await openAl(tester, b);
        await tester.tap(find.text('1 h'));
        await tester.pump();
        await tester.pump();
        expect(find.textContaining('over the last hour'), findsWidgets);
        b.historyGates['15m']!.complete();
        await tester.pump();
        await tester.pump();
        expect(find.textContaining('over the last hour'), findsWidgets);
        expect(find.textContaining('last 15 minutes'), findsNothing);
        await tester.pumpWidget(const SizedBox());
      },
    );

    testWidgets(
      'reloads the history when the feed comes back, keeping the chart up',
      (tester) async {
        final b = Backend()
          ..follows = {
            'patient_ids': ['p1'],
            'wards': [],
          };
        await openAl(tester, b);
        expect(b.historyGets, 1);
        b.historyGates['15m'] = Completer();
        b.sockets.last.onClose(1006, '');
        await tester.pump(const Duration(seconds: 2));
        b.goLive();
        await tester.pump();
        expect(b.historyGets, 2);
        // The old chart stays while the new history loads.
        expect(
          find.textContaining('HR over the last 15 minutes'),
          findsOneWidget,
        );
        b.historyGates['15m']!.complete();
        await tester.pump();
        await tester.pumpWidget(const SizedBox());
      },
    );

    testWidgets(
      'folds frames that came while the history loaded into it, once',
      (tester) async {
        final b = Backend()
          ..follows = {
            'patient_ids': ['p1'],
            'wards': [],
          };
        b.historyGates['15m'] = Completer();
        await openAl(tester, b);
        // Received after the reply's end, so not in it: counted once.
        b.sockets.last.receive({
          'telemetry': {
            'deviceId': 'd1',
            'patientId': 'p1',
            'heartRateBpm': 90,
            // Sent inside the window (the chart's end moves once a second).
            'sentAt': DateTime.now()
                .toUtc()
                .subtract(const Duration(seconds: 30))
                .toIso8601String(),
            'ingestedAt': DateTime.now()
                .toUtc()
                .add(const Duration(seconds: 5))
                .toIso8601String(),
          },
        });
        b.historyGates['15m']!.complete();
        await tester.pump();
        await tester.pump();
        // 70 from the history, 90 live: average 80.
        expect(
          find.textContaining('HR over the last 15 minutes: average 80 bpm'),
          findsOneWidget,
        );
        await tester.pumpWidget(const SizedBox());
      },
    );

    testWidgets('offers to try again when the history fails', (tester) async {
      final b = Backend()
        ..follows = {
          'patient_ids': ['p1'],
          'wards': [],
        };
      await pumpScreen(tester, b);
      b.goLive();
      await tester.pump();
      b.failLoads = true;
      await tester.tap(find.text('Al'));
      await tester.pumpAndSettle(const Duration(seconds: 1));
      expect(find.text("Couldn't load the history."), findsOneWidget);
      b.failLoads = false;
      await tester.tap(find.text('Try again'));
      await tester.pump();
      await tester.pump();
      expect(
        find.textContaining('HR over the last 15 minutes'),
        findsOneWidget,
      );
      await tester.pumpWidget(const SizedBox());
    });
  });

  testWidgets(
    'a pull-to-refresh resends the subscription, to refresh who is covered',
    (tester) async {
      final b = Backend()
        ..follows = {
          'patient_ids': [],
          'wards': ['ICU'],
        };
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: PatientsScreen(api: b.api, createFeed: b.createFeed),
          ),
        ),
      );
      await tester.pump();
      await tester.pump();
      b.goLive();
      await tester.pump();
      final subscribes = b.sockets.last.sent
          .where((m) => m.containsKey('subscribe'))
          .length;
      await tester.drag(find.text('Al'), const Offset(0, 400));
      await tester.pumpAndSettle(const Duration(seconds: 1));
      expect(
        b.sockets.last.sent.where((m) => m.containsKey('subscribe')).length,
        subscribes + 1,
      );
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    "a reload after a gap that fails before any chart showed offers to try again",
    (tester) async {
      final b = Backend()
        ..follows = {
          'patient_ids': ['p1'],
          'wards': [],
        };
      await pumpScreen(tester, b);
      b.goLive();
      await tester.pump();
      b.historyGates['15m'] = Completer();
      await tester.tap(find.text('Al'));
      await tester.pump();
      await tester.pump();
      // The feed drops and comes back while the first history is still out;
      // the reload that replaces it fails.
      b.failLoads = true;
      b.sockets.last.onClose(1006, '');
      await tester.pump(const Duration(seconds: 2));
      b.goLive();
      await tester.pump();
      await tester.pump();
      b.historyGates['15m']!.complete();
      await tester.pump();
      expect(find.text("Couldn't load the history."), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    },
  );
}
