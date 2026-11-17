import 'package:material_ui/material_ui.dart';

import '../api/api_client.dart';
import '../api/models.dart';
import '../live/live_feed.dart';
import '../live/live_ward.dart';
import '../widgets/patient_card.dart';
import 'follows_screen.dart';
import 'patient_screen.dart';

/// The patients the user follows, directly or through their wards, each as
/// a live card.
class PatientsScreen extends StatefulWidget {
  const PatientsScreen({
    super.key,
    required this.api,
    required this.createFeed,
    this.actions = const [],
  });

  final PulseSyncApi api;
  final LiveFeedFactory createFeed;

  /// More app bar actions, after the screen's own.
  final List<Widget> actions;

  @override
  State<PatientsScreen> createState() => _PatientsScreenState();
}

class _PatientsScreenState extends State<PatientsScreen> {
  late final LiveWard _live = LiveWard(
    createFeed: widget.createFeed,
    fetchRules: widget.api.thresholds,
  );
  late final AppLifecycleListener _lifecycle;
  bool _started = false;

  /// Whether the app went to the background; onResume also follows a mere
  /// inactive spell (the notification shade, a dialog), which needs nothing.
  bool _paused = false;

  /// Which load is current, so an older reply landing late is ignored.
  int _loadId = 0;

  /// The followed patients, by name; null while loading.
  List<Patient>? _patients;
  Follows? _follows;
  int _dropped = 0;
  Object? _error;

  @override
  void initState() {
    super.initState();
    // Reconnect as soon as the app is back, rather than after a backoff.
    _lifecycle = AppLifecycleListener(
      onPause: () {
        _paused = true;
        _live.pause();
      },
      onResume: () {
        if (!_paused) return;
        _paused = false;
        _live.resume();
        // The reconnect sends the subscription anyway.
        _load(resend: false);
      },
    );
    _load();
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    _live.dispose();
    super.dispose();
  }

  Future<void> _load({bool resend = true}) async {
    final id = ++_loadId;
    try {
      final (follows, all) = await (
        widget.api.follows(),
        widget.api.patients(),
      ).wait;
      final wards = follows.wards.toSet();
      final ids = follows.patientIds.toSet();
      final patients = [
        for (final p in all)
          if (ids.contains(p.id) || (p.ward != null && wards.contains(p.ward)))
            p,
      ]..sort((a, b) => a.name.compareTo(b.name));
      // By ward, plus patients followed directly, within the feed's limits.
      final (:subscription, :dropped) = fitSubscription(
        follows.wards,
        follows.patientIds,
      );
      if (!mounted || id != _loadId) return;
      setState(() {
        _follows = follows;
        _patients = patients;
        _dropped = dropped;
        _error = null;
      });
      if (_started) {
        _live.subscribe(subscription, resend: resend);
      } else {
        _started = true;
        _live.start(subscription);
      }
    } catch (e) {
      if (!mounted || id != _loadId) return;
      if (_patients != null) {
        // The cards stay; say the refresh didn't work.
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
          const SnackBar(content: Text("Couldn't refresh your patients.")),
        );
      } else {
        setState(() => _error = e);
      }
    }
  }

  Future<void> _editFollows() async {
    final changed = await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        builder: (_) => FollowsScreen(api: widget.api, initial: _follows),
      ),
    );
    if (changed == true) await _load();
  }

  void _open(Patient patient) => Navigator.of(context).push(
    MaterialPageRoute<void>(
      builder: (_) =>
          PatientScreen(patient: patient, live: _live, api: widget.api),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final patients = _patients;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Patients'),
        actions: [
          IconButton(
            tooltip: 'Choose who to follow',
            icon: const Icon(Icons.tune),
            onPressed: _follows == null ? null : _editFollows,
          ),
          ...widget.actions,
        ],
      ),
      body: SafeArea(
        child: switch ((patients, _error)) {
          (null, final Object e) => _LoadError(error: e, retry: _load),
          (null, _) => const Center(child: CircularProgressIndicator()),
          (final List<Patient> list, _) when list.isEmpty => _NoneFollowed(
            onChoose: _editFollows,
          ),
          (final List<Patient> list, _) => RefreshIndicator(
            onRefresh: _load,
            child: ListenableBuilder(
              listenable: _live,
              builder: (context, _) => ListView(
                padding: const EdgeInsets.all(16),
                children: [
                  ConnectionBanner(status: _live.status),
                  if (_dropped > 0)
                    const Padding(
                      padding: EdgeInsets.only(bottom: 8),
                      child: Text(
                        'Live data covers at most 20 wards and 500 patients '
                        'in one request; cards marked "Not live" aren\'t '
                        'covered.',
                      ),
                    ),
                  for (final p in list)
                    PatientCard(
                      key: ValueKey(p.id),
                      patient: p,
                      live: _live,
                      onTap: () => _open(p),
                    ),
                ],
              ),
            ),
          ),
        },
      ),
    );
  }
}

class _NoneFollowed extends StatelessWidget {
  const _NoneFollowed({required this.onChoose});

  final VoidCallback onChoose;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text(
              "You don't follow any patients yet. Follow wards or patients to "
              'see their vitals here and get their alerts.',
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 16),
            FilledButton(
              onPressed: onChoose,
              child: const Text('Choose who to follow'),
            ),
          ],
        ),
      ),
    );
  }
}

class _LoadError extends StatelessWidget {
  const _LoadError({required this.error, required this.retry});

  final Object error;
  final VoidCallback retry;

  @override
  Widget build(BuildContext context) {
    final message = switch (error) {
      ApiException(status: 403) =>
        "This account isn't on the staff list, so it can't see patients.",
      ApiException(:final message) => "Couldn't load your patients: $message",
      _ => "Couldn't load your patients. Check the connection.",
    };
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(message, textAlign: TextAlign.center),
            const SizedBox(height: 16),
            TextButton(onPressed: retry, child: const Text('Try again')),
          ],
        ),
      ),
    );
  }
}
