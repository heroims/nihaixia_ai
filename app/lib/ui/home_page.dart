import 'dart:async';

import 'package:flutter/material.dart';
import 'package:nihaixia_app/core/database.dart';
import 'package:nihaixia_app/llm/inference_session.dart';
import 'qa_tab.dart';
import 'diagnosis_tab.dart';
import 'settings_tab.dart';

class HomePage extends StatefulWidget {
  final AppDatabase? database;
  const HomePage({super.key, this.database});
  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  int _index = 0;
  late final InferenceSession _session;

  @override
  void initState() {
    super.initState();
    _session = InferenceSession(widget.database);
    unawaited(_session.initialize());
  }

  @override
  void dispose() {
    unawaited(_session.disposeAsync());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('倪海厦中医问答')),
      body: SafeArea(
        bottom: false,
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 720),
            child: IndexedStack(index: _index, children: [
              QaTab(session: _session),
              DiagnosisTab(session: _session),
              const SettingsTab(),
            ]),
          ),
        ),
      ),
      bottomNavigationBar: DecoratedBox(
        decoration: BoxDecoration(
          border:
              Border(top: BorderSide(color: Theme.of(context).dividerColor)),
        ),
        child: NavigationBar(
          height: 64,
          selectedIndex: _index,
          onDestinationSelected: (i) {
            FocusManager.instance.primaryFocus?.unfocus();
            setState(() => _index = i);
          },
          destinations: const [
            NavigationDestination(
              icon: Icon(Icons.menu_book_outlined),
              selectedIcon: Icon(Icons.menu_book),
              label: '自由问答',
            ),
            NavigationDestination(
              icon: Icon(Icons.fact_check_outlined),
              selectedIcon: Icon(Icons.fact_check),
              label: '引导式诊断',
            ),
            NavigationDestination(icon: Icon(Icons.settings), label: '设置'),
          ],
        ),
      ),
    );
  }
}
