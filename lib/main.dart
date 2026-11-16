import 'package:firebase_core/firebase_core.dart';
import 'package:material_ui/material_ui.dart';

import 'app.dart';
import 'config.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // Reads android/app/google-services.json, applied by the Google services
  // Gradle plugin.
  await Firebase.initializeApp();
  runApp(PulseSyncApp(config: AppConfig.fromEnvironment()));
}
