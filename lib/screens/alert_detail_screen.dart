import 'package:material_ui/material_ui.dart';
import 'package:pulsesync_schemas/pulsesync_schemas.dart';

import '../alerts/alert_text.dart';

/// One alert: who, what, the threshold it crossed (when known) and when.
class AlertDetailScreen extends StatelessWidget {
  const AlertDetailScreen({super.key, required this.alert});

  final Alert alert;

  @override
  Widget build(BuildContext context) {
    final a = alert;
    final hops = a.hops;
    final critical = a.severity == Severity.SEVERITY_CRITICAL;
    final colors = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(title: Text(severityLabel(a.severity))),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(24),
          children: [
            Text(
              isDisconnect(a)
                  ? 'Device disconnected'
                  : hasReading(a)
                  ? '${metricInfo(a.metric).name} '
                        '${formatValue(a.metric, a.value)}'
                  : '${metricInfo(a.metric).name} alert',
              style: Theme.of(context).textTheme.headlineMedium
                  ?.copyWith(color: critical ? colors.error : null),
            ),
            const SizedBox(height: 4),
            Text(
              isDisconnect(a)
                  ? hasReading(a)
                        ? 'Silent for ${formatValue(a.metric, a.value)}, '
                              'past the timeout of '
                              '${formatValue(a.metric, a.threshold)}'
                        : "A patient's device stopped sending. The "
                              "patient's ID isn't sent to phones; check the "
                              'dashboard for them.'
                  : hasReading(a)
                  ? '${comparison(a)} the threshold of '
                        '${formatValue(a.metric, a.threshold)}'
                        '${a.hasWindow() ? ', averaged over ${a.window.seconds}s' : ''}'
                  : "The patient and reading aren't sent to phones. "
                        'Check the dashboard for them.',
            ),
            const SizedBox(height: 24),
            if (hasReading(a)) _Row('Patient', a.patientId),
            _Row('Severity', severityLabel(a.severity)),
            // Each hop the alert passed, for spotting where time went. A
            // disconnect alert's first two are the device's last frame's.
            for (final (label, set, at) in [
              (
                isDisconnect(a) ? 'Last sent' : 'Measured',
                hops.hasSentAt(),
                hops.sentAt,
              ),
              (
                isDisconnect(a) ? 'Last received' : 'Ingested',
                hops.hasIngestedAt(),
                hops.ingestedAt,
              ),
              ('Consumed', hops.hasConsumedAt(), hops.consumedAt),
              ('Detected', hops.hasDetectedAt(), hops.detectedAt),
              ('Dispatched', hops.hasDispatchedAt(), hops.dispatchedAt),
              ('Received', hops.hasReceivedAt(), hops.receivedAt),
            ])
              if (set) _Row(label, formatTime(at.toDateTime())),
            _Row('Alert ID', a.alertId),
          ],
        ),
      ),
    );
  }
}

class _Row extends StatelessWidget {
  const _Row(this.label, this.value);

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 96,
            child: Text(label, style: Theme.of(context).textTheme.labelLarge),
          ),
          // Not SelectableText: patient IDs shouldn't reach the clipboard.
          Expanded(child: Text(value)),
        ],
      ),
    );
  }
}
