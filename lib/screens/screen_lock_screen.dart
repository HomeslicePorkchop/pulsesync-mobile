import 'package:material_ui/material_ui.dart';

/// Shown instead of the app on a phone without a secure screen lock (#10).
class ScreenLockScreen extends StatelessWidget {
  const ScreenLockScreen({
    super.key,
    required this.openSettings,
    required this.checkAgain,
  });

  final VoidCallback openSettings;
  final VoidCallback checkAgain;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('PulseSync')),
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  'Set a screen lock to use PulseSync',
                  style: Theme.of(context).textTheme.titleLarge,
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 12),
                const Text(
                  'PulseSync shows patient data, so this phone needs a PIN, '
                  'pattern or password. Set one, then come back to the app.',
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 24),
                FilledButton(
                  onPressed: openSettings,
                  child: const Text('Open security settings'),
                ),
                const SizedBox(height: 8),
                TextButton(
                  onPressed: checkAgain,
                  child: const Text('Check again'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
