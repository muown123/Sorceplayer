import 'package:flutter/material.dart';

import 'screens/home_page.dart';

void main() {
  runApp(const MuownPlayerApp());
}

class MuownPlayerApp extends StatelessWidget {
  const MuownPlayerApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Muown Player',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        brightness: Brightness.dark,
        colorScheme: ColorScheme.fromSeed(
          seedColor: Colors.teal,
          brightness: Brightness.dark,
        ),
        useMaterial3: true,
      ),
      home: const HomePage(),
    );
  }
}
