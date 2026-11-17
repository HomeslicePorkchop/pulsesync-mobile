import 'dart:collection';
import 'dart:math';

import 'package:fl_chart/fl_chart.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pulsesync_schemas/pulsesync_schemas.dart';

import '../api/api_client.dart';
import '../api/models.dart';
import '../history/history_series.dart';
import '../live/live_feed.dart';
import '../live/live_ward.dart';
import '../widgets/patient_card.dart';

/// The ranges a phone shows: short, as on the dashboard's first two.
const historyRanges = [
  (label: '15 min', long: 'last 15 minutes', span: Duration(minutes: 15)),
  (label: '1 h', long: 'last hour', span: Duration(hours: 1)),
];

/// Live frames kept to fold into a history that's still loading: longer
/// than a history request takes, by far.
const _bufferMs = 2 * 60 * 1000;

/// Frames buffered at most (several devices at the workers' 20/s cap, for
/// _bufferMs), as on the dashboard.
const _maxBuffered = 10000;

/// One patient: their live card, and each vital's recent history with live
/// frames folded in.
class PatientScreen extends StatefulWidget {
  const PatientScreen({
    super.key,
    required this.patient,
    required this.live,
    required this.api,
  });

  final Patient patient;

  /// The Patients screen's feed, which covers this patient unless they were
  /// past its limits (500 patients, 20 wards); their card says "Not live"
  /// then, and the chart shows history without live frames.
  final LiveWard live;
  final PulseSyncApi api;

  @override
  State<PatientScreen> createState() => _PatientScreenState();
}

class _PatientScreenState extends State<PatientScreen> {
  int _range = 0;
  HistorySeries? _series;
  Object? _error;

  /// Live frames, oldest first, kept for a history still on its way.
  final _buffer = ListQueue<(TelemetryFrame, int)>();

  /// Which load is current, so a slow one for another range is ignored.
  int _loadId = 0;

  /// Whether the feed has been down since this screen last saw it live
  /// (reconnecting, or stopped while the app was in the background).
  bool _missedSome = false;

  @override
  void initState() {
    super.initState();
    widget.live
      ..addDataListener(_onData)
      ..addListener(_onLive);
    _load();
  }

  @override
  void dispose() {
    widget.live
      ..removeDataListener(_onData)
      ..removeListener(_onLive);
    super.dispose();
  }

  void _onData(LiveData data, int now) {
    if (data case TelemetryEvent(:final frame)
        when frame.patientId == widget.patient.id) {
      _buffer.addLast((frame, now));
      while (_buffer.length > _maxBuffered ||
          (_buffer.isNotEmpty && _buffer.first.$2 < now - _bufferMs)) {
        _buffer.removeFirst();
      }
      _series?.addFrame(frame);
    }
  }

  /// About once a second, and on every status change.
  void _onLive() {
    final live = widget.live;
    // As the window moves on, buckets that left it go.
    _series?.dropBefore(live.now - historyRanges[_range].span.inMilliseconds);
    if (live.status == LiveStatus.reconnecting ||
        live.status == LiveStatus.stopped) {
      _missedSome = true;
    } else if (live.status == LiveStatus.live && _missedSome) {
      // Back after a gap (a lost connection, or the app in the background):
      // the server has the frames this screen missed, so reload, as the
      // dashboard does, keeping the chart up meanwhile.
      _missedSome = false;
      _load(keepShowing: true);
    }
  }

  Future<void> _load({bool keepShowing = false}) async {
    final id = ++_loadId;
    // Quiet only behind a chart that's actually up; otherwise this load
    // replaced one the user is watching, whose spinner it now owns.
    final quiet = keepShowing && _series != null;
    if (!keepShowing) {
      setState(() {
        _series = null;
        _error = null;
      });
    }
    try {
      final from = DateTime.now().subtract(historyRanges[_range].span);
      final reply = await widget.api.history(widget.patient.id, from);
      if (!mounted || id != _loadId) return;
      final series = HistorySeries(reply);
      for (final (frame, _) in _buffer) {
        series.addFrame(frame);
      }
      setState(() {
        _series = series;
        _error = null;
      });
    } catch (e) {
      // A reload behind a chart that's still up fails quietly: the chart
      // keeps its live frames, and the next reconnect tries again.
      if (mounted && id == _loadId && !quiet) {
        setState(() => _error = e);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final range = historyRanges[_range];
    return Scaffold(
      appBar: AppBar(title: Text(widget.patient.name)),
      body: SafeArea(
        child: ListenableBuilder(
          listenable: widget.live,
          builder: (context, _) {
            final now = widget.live.now;
            final start = now - range.span.inMilliseconds;
            return ListView(
              padding: const EdgeInsets.all(16),
              children: [
                ConnectionBanner(status: widget.live.status),
                PatientCard(patient: widget.patient, live: widget.live),
                const SizedBox(height: 16),
                SegmentedButton<int>(
                  segments: [
                    for (var i = 0; i < historyRanges.length; i++)
                      ButtonSegment(
                        value: i,
                        label: Text(historyRanges[i].label),
                      ),
                  ],
                  selected: {_range},
                  onSelectionChanged: (s) {
                    setState(() => _range = s.single);
                    _load();
                  },
                ),
                const SizedBox(height: 8),
                if (_error != null)
                  Column(
                    children: [
                      const Text("Couldn't load the history."),
                      TextButton(
                        onPressed: _load,
                        child: const Text('Try again'),
                      ),
                    ],
                  )
                else if (_series == null)
                  const Padding(
                    padding: EdgeInsets.all(24),
                    child: Center(child: CircularProgressIndicator()),
                  )
                else
                  for (final key in VitalKey.values)
                    _VitalChart(
                      vital: key,
                      series: _series!,
                      start: start,
                      end: now,
                      rangeName: range.long,
                    ),
              ],
            );
          },
        ),
      ),
    );
  }
}

/// One vital over the window: the average as a line, the minimum to maximum
/// as a band, broken where data is missing.
class _VitalChart extends StatelessWidget {
  const _VitalChart({
    required this.vital,
    required this.series,
    required this.start,
    required this.end,
    required this.rangeName,
  });

  final VitalKey vital;
  final HistorySeries series;
  final int start;
  final int end;
  final String rangeName;

  @override
  Widget build(BuildContext context) {
    final f = vitalFormats[vital]!;
    final colors = Theme.of(context).colorScheme;
    final points = series.points(vital, start, end);
    final summary = series.summary(vital, start, end);
    // x in seconds from the window's start, so labels are easy to read.
    FlSpot spot(SeriesPoint p, double? y) =>
        y == null ? FlSpot.nullSpot : FlSpot((p.t - start) / 1000, y);
    final avg = [for (final p in points) spot(p, p.avg)];
    final lo = [for (final p in points) spot(p, p.min)];
    final hi = [for (final p in points) spot(p, p.max)];
    final values = [
      for (final p in points) ...[?p.min, ?p.max],
    ];
    final description = summary == null
        ? 'No ${f.label} readings in the $rangeName.'
        : '${f.label} over the $rangeName: average '
              '${formatVital(vital, summary.avg)}, '
              'range ${formatVital(vital, summary.min)} to '
              '${formatVital(vital, summary.max)}.';
    return Padding(
      padding: const EdgeInsets.only(top: 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(f.label, style: Theme.of(context).textTheme.titleSmall),
          Text(description, style: Theme.of(context).textTheme.bodySmall),
          const SizedBox(height: 8),
          SizedBox(
            height: 140,
            child: values.isEmpty
                ? const Center(child: Text('No data'))
                : Semantics(
                    // The chart itself says nothing to a screen reader.
                    label: description,
                    excludeSemantics: true,
                    child: LineChart(
                      LineChartData(
                        minX: 0,
                        maxX: (end - start) / 1000,
                        minY: _floor(values.reduce(min), f.digits),
                        maxY: _ceil(values.reduce(max), f.digits),
                        lineTouchData: const LineTouchData(enabled: false),
                        gridData: const FlGridData(drawVerticalLine: false),
                        borderData: FlBorderData(show: false),
                        titlesData: FlTitlesData(
                          topTitles: const AxisTitles(),
                          rightTitles: const AxisTitles(),
                          bottomTitles: AxisTitles(
                            sideTitles: SideTitles(
                              showTitles: true,
                              interval: (end - start) / 1000 / 3,
                              getTitlesWidget: (x, meta) => SideTitleWidget(
                                meta: meta,
                                child: Text(
                                  _clock(start + (x * 1000).round()),
                                  style: Theme.of(context).textTheme.labelSmall,
                                ),
                              ),
                            ),
                          ),
                          leftTitles: AxisTitles(
                            sideTitles: SideTitles(
                              showTitles: true,
                              reservedSize: 40,
                              getTitlesWidget: (y, meta) => SideTitleWidget(
                                meta: meta,
                                child: Text(
                                  y.toStringAsFixed(f.digits),
                                  style: Theme.of(context).textTheme.labelSmall,
                                ),
                              ),
                            ),
                          ),
                        ),
                        lineBarsData: [
                          _line(lo, Colors.transparent, 0),
                          _line(hi, Colors.transparent, 0),
                          _line(avg, colors.primary, 2),
                        ],
                        betweenBarsData: [
                          BetweenBarsData(
                            fromIndex: 0,
                            toIndex: 1,
                            color: colors.primary.withValues(alpha: 0.15),
                          ),
                        ],
                      ),
                      duration: Duration.zero,
                    ),
                  ),
          ),
        ],
      ),
    );
  }

  static LineChartBarData _line(
    List<FlSpot> spots,
    Color color,
    double width,
  ) => LineChartBarData(
    spots: spots,
    color: color,
    barWidth: width,
    dotData: const FlDotData(show: false),
  );

  /// Bounds a little outside the data, at the vital's precision.
  static double _floor(double v, int digits) {
    final step = pow(10, -digits).toDouble();
    return ((v - step) / step).floor() * step;
  }

  static double _ceil(double v, int digits) {
    final step = pow(10, -digits).toDouble();
    return ((v + step) / step).ceil() * step;
  }

  static String _clock(int ms) {
    final t = DateTime.fromMillisecondsSinceEpoch(ms);
    String two(int n) => n.toString().padLeft(2, '0');
    return '${two(t.hour)}:${two(t.minute)}';
  }
}
