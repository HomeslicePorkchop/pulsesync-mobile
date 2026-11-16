import 'package:material_ui/material_ui.dart';

import '../push/token_registrar.dart';

/// Shown while signed in. It registers the device for alerts; the vital
/// cards come later.
class HomeScreen extends StatefulWidget {
  const HomeScreen({
    super.key,
    required this.email,
    required this.registrar,
    required this.signOut,
  });

  final String? email;
  final TokenRegistrar registrar;

  /// Signs out after the registrar has stopped.
  final Future<void> Function() signOut;

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  bool _signingOut = false;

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

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('PulseSync'),
        actions: [
          TextButton(
            onPressed: _signingOut ? null : _signOut,
            child: const Text('Sign out'),
          ),
        ],
      ),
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
