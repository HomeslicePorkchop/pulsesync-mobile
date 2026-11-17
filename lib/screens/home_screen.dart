import 'package:material_ui/material_ui.dart';
import 'package:pulsesync_schemas/pulsesync_schemas.dart';

import '../alerts/alert_store.dart';
import '../alerts/alert_text.dart';
import '../api/api_client.dart';
import '../live/live_ward.dart';
import '../push/token_registrar.dart';
import 'patients_screen.dart';

/// Shown while signed in, in two tabs: the followed patients' live cards,
/// and the alerts this phone received (it registers for them on start).
class HomeScreen extends StatefulWidget {
  const HomeScreen({
    super.key,
    required this.email,
    required this.registrar,
    required this.signOut,
    required this.alerts,
    required this.userId,
    required this.alertsChanged,
    required this.openAlert,
    required this.api,
    required this.createFeed,
  });

  final String? email;
  final TokenRegistrar registrar;
  final PulseSyncApi api;
  final LiveFeedFactory createFeed;
  final AlertStore alerts;
  final String userId;

  /// Fires when an alert arrives while the app is open.
  final Listenable alertsChanged;
  final void Function(Alert) openAlert;

  /// Signs out after the registrar has stopped.
  final Future<void> Function() signOut;

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  bool _signingOut = false;
  int _tab = 0;

  @override
  void initState() {
    super.initState();
    widget.registrar.start();
  }

  Future<void> _signOut() async {
    setState(() => _signingOut = true);
    try {
      // A retry doesn't wait for the stop again (see TokenRegistrar.stop).
      await widget.registrar.stop();
      await widget.signOut();
    } catch (_) {
      if (!mounted) return;
      setState(() => _signingOut = false);
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text("Couldn't sign out; try again.")),
      );
    }
  }

  Widget get _signOutButton => TextButton(
    onPressed: _signingOut ? null : _signOut,
    child: const Text('Sign out'),
  );

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: IndexedStack(
        index: _tab,
        children: [
          PatientsScreen(
            api: widget.api,
            createFeed: widget.createFeed,
            actions: [_signOutButton],
          ),
          _alertsTab(context),
        ],
      ),
      bottomNavigationBar: NavigationBar(
        selectedIndex: _tab,
        onDestinationSelected: (i) => setState(() => _tab = i),
        destinations: const [
          NavigationDestination(
            icon: Icon(Icons.monitor_heart_outlined),
            selectedIcon: Icon(Icons.monitor_heart),
            label: 'Patients',
          ),
          NavigationDestination(
            icon: Icon(Icons.notifications_outlined),
            selectedIcon: Icon(Icons.notifications),
            label: 'Alerts',
          ),
        ],
      ),
    );
  }

  Widget _alertsTab(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Alerts'), actions: [_signOutButton]),
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (widget.email != null) Text('Signed in as ${widget.email}'),
              const SizedBox(height: 16),
              if (_signingOut)
                const Row(
                  children: [
                    SizedBox.square(
                      dimension: 24,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                    SizedBox(width: 16),
                    Text('Signing out…'),
                  ],
                )
              // A sign-out that failed has still stopped the alerts.
              else if (widget.registrar.isStopped)
                const Text(
                  'Alerts are off on this device. Sign out and back in to get them.',
                )
              else
                ValueListenableBuilder(
                  valueListenable: widget.registrar.status,
                  builder: (context, status, _) => _StatusCard(
                    status: status,
                    retry: widget.registrar.start,
                  ),
                ),
              const SizedBox(height: 16),
              Expanded(
                child: _AlertList(
                  store: widget.alerts,
                  userId: widget.userId,
                  changed: widget.alertsChanged,
                  open: widget.openAlert,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _StatusCard extends StatelessWidget {
  const _StatusCard({required this.status, required this.retry});

  final RegistrationStatus status;
  final VoidCallback retry;

  @override
  Widget build(BuildContext context) {
    return Card(
      child: ListTile(
        leading: switch (status) {
          Registering() => const SizedBox.square(
            dimension: 24,
            child: CircularProgressIndicator(strokeWidth: 2),
          ),
          Registered(notificationsAllowed: true) => const Icon(
            Icons.notifications_active,
          ),
          Registered() => const Icon(Icons.notifications_off),
          RegistrationFailed() => const Icon(Icons.error_outline),
        },
        title: Text(switch (status) {
          Registering() => 'Registering for alerts…',
          Registered(notificationsAllowed: true) => 'Registered for alerts',
          Registered() => 'Registered, but notifications are off. Allow them in Settings to see alerts.',
          RegistrationFailed(:final message) => message,
        }),
        trailing: status is RegistrationFailed
            ? TextButton(onPressed: retry, child: const Text('Retry'))
            : null,
      ),
    );
  }
}

/// The alerts received, newest first. Alerts that arrived in the background
/// were saved by another isolate, so it reloads when the app comes back.
class _AlertList extends StatefulWidget {
  const _AlertList({
    required this.store,
    required this.userId,
    required this.changed,
    required this.open,
  });

  final AlertStore store;
  final String userId;
  final Listenable changed;
  final void Function(Alert) open;

  @override
  State<_AlertList> createState() => _AlertListState();
}

class _AlertListState extends State<_AlertList> {
  late final AppLifecycleListener _lifecycle;
  List<Alert>? _alerts;

  @override
  void initState() {
    super.initState();
    widget.changed.addListener(_load);
    _lifecycle = AppLifecycleListener(onResume: _load);
    _load();
  }

  @override
  void dispose() {
    widget.changed.removeListener(_load);
    _lifecycle.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final alerts = await widget.store.recent(widget.userId);
    if (mounted) setState(() => _alerts = alerts);
  }

  @override
  Widget build(BuildContext context) {
    final alerts = _alerts;
    if (alerts == null) return const SizedBox.shrink();
    if (alerts.isEmpty) {
      return const Center(child: Text('No alerts yet.'));
    }
    final error = Theme.of(context).colorScheme.error;
    return ListView.separated(
      itemCount: alerts.length,
      separatorBuilder: (_, _) => const Divider(height: 1),
      itemBuilder: (context, i) {
        final a = alerts[i];
        return ListTile(
          leading: Icon(
            Icons.warning_amber_rounded,
            color: a.severity == Severity.SEVERITY_CRITICAL ? error : null,
          ),
          title: Text(alertTitle(a)),
          subtitle: Text(alertBody(a)),
          trailing: Text(formatTime(a.hops.receivedAt.toDateTime())),
          onTap: () => widget.open(a),
        );
      },
    );
  }
}
