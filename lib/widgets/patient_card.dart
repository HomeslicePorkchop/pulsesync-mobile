import 'package:material_ui/material_ui.dart';

import '../api/models.dart';
import '../live/live_feed.dart';
import '../live/live_ward.dart';
import '../live/ward_state.dart';

/// How each vital is shown, as on the dashboard's tiles.
const vitalFormats = {
  VitalKey.heartRate: (label: 'HR', unit: 'bpm', digits: 0),
  VitalKey.spo2: (label: 'SpO₂', unit: '%', digits: 0),
  VitalKey.temperature: (label: 'Temp', unit: '°C', digits: 1),
};

/// The dashboard's tile labels.
const stateLabels = {
  TileState.critical: 'Critical',
  TileState.warning: 'Warning',
  TileState.stale: 'Out of date',
  TileState.disconnected: 'No signal',
  TileState.normal: 'Normal',
  TileState.waiting: 'Waiting for data',
  TileState.noDevice: 'No device',
};

String formatVital(VitalKey key, double? v) {
  final f = vitalFormats[key]!;
  return v == null ? '—' : '${v.toStringAsFixed(f.digits)} ${f.unit}';
}

/// A patient's state as a card shows it: the [WardState]'s, except that a
/// patient the feed says it doesn't cover (and nothing has arrived for)
/// shows as waiting, labelled "Not live".
({TileState state, String label}) cardState(Patient patient, LiveWard live) {
  final state = live.state.tileState(
    patient.id,
    patient.deviceIds,
    live.now,
    live.liveSince,
    wasLive: live.wasLive,
  );
  final notLive =
      live.covered != null &&
      !live.covered!.contains(patient.id) &&
      !live.state.seen(patient.id);
  return notLive
      ? (state: TileState.waiting, label: 'Not live')
      : (state: state, label: stateLabels[state]!);
}

/// The colour that marks a state, from the theme where it has one.
Color stateColor(TileState state, ColorScheme colors) => switch (state) {
  TileState.critical => colors.error,
  TileState.warning => const Color(0xFFE08A00),
  TileState.normal => const Color(0xFF2E7D32),
  TileState.stale ||
  TileState.disconnected ||
  TileState.waiting ||
  TileState.noDevice => colors.outline,
};

/// A followed patient's live card: name, state and latest vitals.
class PatientCard extends StatelessWidget {
  const PatientCard({
    super.key,
    required this.patient,
    required this.live,
    this.onTap,
  });

  final Patient patient;
  final LiveWard live;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final (:state, :label) = cardState(patient, live);
    final colors = Theme.of(context).colorScheme;
    final color = stateColor(state, colors);
    final vitals = live.state.latest(patient.id);
    final disconnect = live.state.disconnectAlert(
      patient.id,
      patient.deviceIds,
      live.now,
    );
    // After its clear, the seconds would be the device that came back's.
    final silent = disconnect == null
        ? null
        : disconnect.cleared
        ? 'Device silent'
        : 'Device silent for ${disconnect.silentFor(live.now)} s';
    final dim = state == TileState.disconnected || state == TileState.stale;
    return Card(
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(
          color: color,
          width: state == TileState.critical || state == TileState.warning
              ? 2
              : 1,
        ),
      ),
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: onTap,
        child: Semantics(
          label: '${patient.name}: $label${silent == null ? '' : ', $silent'}',
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        patient.name,
                        style: Theme.of(context).textTheme.titleMedium,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    _StateChip(label: label, color: color),
                  ],
                ),
                const SizedBox(height: 12),
                Opacity(
                  opacity: dim ? 0.5 : 1,
                  child: Row(
                    children: [
                      for (final key in VitalKey.values)
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                vitalFormats[key]!.label,
                                style: Theme.of(context).textTheme.labelMedium,
                              ),
                              Text(
                                formatVital(key, vitals?[key]),
                                style: Theme.of(context).textTheme.titleLarge,
                              ),
                            ],
                          ),
                        ),
                    ],
                  ),
                ),
                if (silent != null) ...[
                  const SizedBox(height: 8),
                  Text(
                    silent,
                    style: Theme.of(context).textTheme.labelMedium
                        ?.copyWith(color: color),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _StateChip extends StatelessWidget {
  const _StateChip({required this.label, required this.color});

  final String label;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Text(
        label,
        style: Theme.of(context).textTheme.labelMedium?.copyWith(color: color),
      ),
    );
  }
}

/// The dashboard's connection banner, for the feed's state.
class ConnectionBanner extends StatelessWidget {
  const ConnectionBanner({super.key, required this.status});

  final LiveStatus status;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final (text, color) = switch (status) {
      LiveStatus.connecting => ('Connecting to live data…', colors.outline),
      LiveStatus.reconnecting => (
        'Live data interrupted. Reconnecting; values may be out of date.',
        const Color(0xFFE08A00),
      ),
      LiveStatus.rejected => (
        'The server refused the live-data request. Restart the app; if it '
            'keeps happening, tell an administrator.',
        colors.error,
      ),
      LiveStatus.forbidden => (
        "Live data isn't available for your account. Ask an administrator "
            "to check you're on the staff list.",
        colors.error,
      ),
      LiveStatus.live || LiveStatus.stopped => (null, null),
    };
    if (text == null) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Text(text, style: TextStyle(color: color)),
    );
  }
}
