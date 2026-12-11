import 'package:material_ui/material_ui.dart';

import '../api/api_client.dart';
import '../api/models.dart';
import '../natural_order.dart';

/// Chooses the wards and patients the user follows: their cards on the
/// Patients screen, and whose alerts this phone gets. Pops with true once
/// saved.
class FollowsScreen extends StatefulWidget {
  const FollowsScreen({super.key, required this.api, this.initial});

  final PulseSyncApi api;
  final Follows? initial;

  @override
  State<FollowsScreen> createState() => _FollowsScreenState();
}

class _FollowsScreenState extends State<FollowsScreen> {
  List<Ward>? _wards;
  List<Patient>? _patients;
  Object? _loadError;
  late final Set<String> _followedWards = {...?widget.initial?.wards};

  /// The wards followed when the screen opened, ticked or not since.
  late final Set<String> _initialWards = {...?widget.initial?.wards};
  late final Set<String> _followedPatients = {...?widget.initial?.patientIds};
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() => _loadError = null);
    try {
      final (wards, patients, follows) = await (
        widget.api.wards(),
        widget.api.patients(),
        widget.initial == null
            ? widget.api.follows()
            : Future.value(widget.initial!),
      ).wait;
      if (!mounted) return;
      setState(() {
        _wards = wards..sort((a, b) => compareNatural(a.name, b.name));
        _patients = patients..sort((a, b) => compareNatural(a.name, b.name));
        if (widget.initial == null) {
          _initialWards.addAll(follows.wards);
          _followedWards.addAll(follows.wards);
          _followedPatients.addAll(follows.patientIds);
        }
      });
    } catch (e) {
      if (mounted) setState(() => _loadError = e);
    }
  }

  Future<void> _save() async {
    setState(() => _saving = true);
    try {
      await widget.api.setFollows(
        Follows(
          patientIds: _followedPatients.toList()..sort(),
          wards: _followedWards.toList()..sort(),
        ),
      );
      if (mounted) Navigator.of(context).pop(true);
    } catch (e) {
      if (!mounted) return;
      setState(() => _saving = false);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(switch (e) {
            // Names the unknown patients or wards, which the user chose.
            ApiException(code: 'unknown_follows', :final message) =>
              "Some of these no longer exist: $message",
            ApiException(:final message) => "Couldn't save: $message",
            _ => "Couldn't save. Check the connection.",
          }),
        ),
      );
    }
  }

  Widget _wardTile(String name, String subtitle) => CheckboxListTile(
    title: Text(name),
    subtitle: Text(subtitle),
    value: _followedWards.contains(name),
    onChanged: (on) => setState(
      () => on == true ? _followedWards.add(name) : _followedWards.remove(name),
    ),
  );

  /// The wards followed when the screen opened that the server doesn't list.
  List<String> _emptiedWards(List<Ward> wards) {
    final listed = {for (final w in wards) w.name};
    return [
      for (final name in _initialWards)
        if (!listed.contains(name)) name,
    ]..sort();
  }

  @override
  Widget build(BuildContext context) {
    final wards = _wards;
    final patients = _patients;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Follow'),
        actions: [
          TextButton(
            onPressed: wards == null || _saving ? null : _save,
            child: const Text('Save'),
          ),
        ],
      ),
      body: SafeArea(
        child: switch ((wards, patients, _loadError)) {
          (null, _, final Object _) => Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Text("Couldn't load the wards and patients."),
                TextButton(onPressed: _load, child: const Text('Try again')),
              ],
            ),
          ),
          (final List<Ward> wards, final List<Patient> patients, _) => ListView(
            children: [
              const _Heading('Wards'),
              const Padding(
                padding: EdgeInsets.symmetric(horizontal: 16),
                child: Text(
                  'Everyone in a followed ward, as patients come and go.',
                ),
              ),
              for (final w in wards)
                _wardTile(w.name, '${w.patients} patients'),
              // Followed wards the server no longer lists, having no
              // patients now. Saving with one ticked fails (the server
              // refuses wards without patients), so they're shown to untick.
              for (final name in _emptiedWards(wards))
                _wardTile(name, 'No patients now'),
              const _Heading('Patients'),
              for (final p in patients)
                CheckboxListTile(
                  title: Text(p.name),
                  subtitle: Text(p.ward ?? 'No ward'),
                  value: _followedPatients.contains(p.id),
                  onChanged: (on) => setState(
                    () => on == true
                        ? _followedPatients.add(p.id)
                        : _followedPatients.remove(p.id),
                  ),
                ),
            ],
          ),
          _ => const Center(child: CircularProgressIndicator()),
        },
      ),
    );
  }
}

class _Heading extends StatelessWidget {
  const _Heading(this.text);

  final String text;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
    child: Text(text, style: Theme.of(context).textTheme.titleSmall),
  );
}
