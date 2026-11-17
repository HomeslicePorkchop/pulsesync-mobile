import 'package:pulsesync_schemas/pulsesync_schemas.dart';

/// How an alert's metric is named and measured.
({String name, String unit, int decimals}) metricInfo(Metric m) => switch (m) {
  Metric.METRIC_HEART_RATE => (name: 'Heart rate', unit: 'bpm', decimals: 0),
  Metric.METRIC_SPO2 => (name: 'SpO₂', unit: '%', decimals: 0),
  Metric.METRIC_TEMPERATURE => (name: 'Temperature', unit: '°C', decimals: 1),
  _ => (name: 'Vital sign', unit: '', decimals: 1),
};

String formatValue(Metric m, double v) {
  final info = metricInfo(m);
  final n = v.toStringAsFixed(info.decimals);
  return info.unit.isEmpty
      ? n
      : info.unit == '%'
      ? '$n%'
      : '$n ${info.unit}';
}

String severityLabel(Severity s) => switch (s) {
  Severity.SEVERITY_CRITICAL => 'Critical',
  Severity.SEVERITY_WARNING => 'Warning',
  _ => 'Alert',
};

/// Whether the alert carries its patient and reading. Pushes from the alert
/// service don't (pulsesync-backend#10, #42): they pass through Google, so
/// they carry only the alert's ID, severity, metric and times, and the app
/// shows a generic alert until it can fetch the details
/// (pulsesync-backend#39).
bool hasReading(Alert a) => a.patientId.isNotEmpty;

/// Whether the value crossed the threshold from above or below.
String comparison(Alert a) => a.value < a.threshold ? 'below' : 'above';

String alertTitle(Alert a) => hasReading(a)
    ? '${severityLabel(a.severity)}: ${metricInfo(a.metric).name} '
          '${formatValue(a.metric, a.value)}'
    : '${severityLabel(a.severity)}: ${metricInfo(a.metric).name} alert';

String alertBody(Alert a) => hasReading(a)
    ? 'Patient ${a.patientId}, ${comparison(a)} '
          '${formatValue(a.metric, a.threshold)}'
    : 'Check the dashboard for the patient and reading';

/// A local time as HH:mm:ss.SSS, enough to read latencies off by eye.
String formatTime(DateTime t) {
  final l = t.toLocal();
  String two(int n) => n.toString().padLeft(2, '0');
  return '${two(l.hour)}:${two(l.minute)}:${two(l.second)}'
      '.${l.millisecond.toString().padLeft(3, '0')}';
}
