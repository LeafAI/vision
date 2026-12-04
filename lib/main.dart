import 'package:flutter/material.dart';

import 'ui/browser_shell.dart';
import 'workspace/instance_config.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final instanceConfig = await WorkspaceService.loadInstanceConfig();
  runApp(VisionApp(instanceConfig: instanceConfig));
}

class VisionApp extends StatelessWidget {
  const VisionApp({required this.instanceConfig, super.key});

  final VisionInstanceConfig instanceConfig;
  @override
  Widget build(BuildContext context) {
    final scheme = ColorScheme.fromSeed(
      seedColor: const Color(0xFF5276D9),
      brightness: Brightness.dark,
    );
    return MaterialApp(
      title: instanceConfig.profileId == 'default'
          ? 'Vision'
          : 'Vision — ${instanceConfig.profileName}',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorScheme: scheme,
        brightness: Brightness.dark,
        useMaterial3: true,
        scaffoldBackgroundColor: const Color(0xFF111318),
        appBarTheme: const AppBarTheme(backgroundColor: Color(0xFF171A21)),
      ),
      home: BrowserShell(instanceConfig: instanceConfig),
    );
  }
}
