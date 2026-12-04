import 'package:flutter/material.dart';

import 'ui/browser_shell.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const VisionApp());
}

class VisionApp extends StatelessWidget {
  const VisionApp({super.key});
  @override
  Widget build(BuildContext context) {
    final scheme = ColorScheme.fromSeed(
      seedColor: const Color(0xFF5276D9),
      brightness: Brightness.dark,
    );
    return MaterialApp(
      title: 'Vision',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorScheme: scheme,
        brightness: Brightness.dark,
        useMaterial3: true,
        scaffoldBackgroundColor: const Color(0xFF111318),
        appBarTheme: const AppBarTheme(backgroundColor: Color(0xFF171A21)),
      ),
      home: const BrowserShell(),
    );
  }
}
