import 'package:flutter/material.dart';
import 'core/database.dart';
import 'ui/home_page.dart';
import 'ui/reading_theme.dart';

class NihaixiaApp extends StatelessWidget {
  final AppDatabase? database;
  const NihaixiaApp({super.key, this.database});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: '倪海厦中医问答',
      debugShowCheckedModeBanner: false,
      theme: buildReadingTheme(),
      home: HomePage(database: database),
    );
  }
}
