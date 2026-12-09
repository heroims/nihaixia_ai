import 'dart:async';

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nihaixia_app/cloud/cloud_config.dart';
import 'package:nihaixia_app/core/database.dart';
import 'package:nihaixia_app/llm/inference_session.dart';
import 'package:nihaixia_app/llm/rag_synthesizer.dart';
import 'package:nihaixia_app/retrieval/qa_service.dart';
import 'package:nihaixia_app/ui/qa_tab.dart';

class TestSession extends InferenceSession {
  final QaService qa;
  TestSession(this.qa) : super(null);
  @override
  QaService get service => qa;
}

void main() {
  testWidgets('停止后立即能提问，旧请求返回也不会覆盖新回复', (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    final slow = Completer<String>();
    var calls = 0;
    final session = TestSession(QaService(db,
        synthesizer: RagSynthesizer(
          null,
          cloud: const CloudConfig(baseUrl: 'https://example.com', apiKey: 'k'),
          chatOverride: (_, __) async => calls++ == 0
              ? await slow.future
              : '{"action":"ask","text":"新的回复"}',
        )));
    await tester
        .pumpWidget(MaterialApp(home: Scaffold(body: QaTab(session: session))));
    await tester.enterText(find.byType(TextField), '第一个问题');
    await tester.pump();
    await tester.tap(find.text('问'));
    await tester.pump();
    await tester.tap(find.text('停止'));
    await tester.pump();
    expect(find.text('已停止'), findsOneWidget);
    expect(find.text('第一个问题'), findsOneWidget);

    await tester.enterText(find.byType(TextField), '第二个问题');
    await tester.pump();
    await tester.tap(find.text('问'));
    await tester.pumpAndSettle();
    expect(find.text('新的回复'), findsOneWidget);

    slow.complete('{"action":"final","text":"过期回复"}');
    await tester.pumpAndSettle();
    expect(find.text('过期回复'), findsNothing);
    expect(find.text('新的回复'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await session.disposeAsync();
    await db.close();
  });

  testWidgets('聊天保留历史、显示确认按钮并支持新对话', (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    var calls = 0;
    final session = TestSession(QaService(db,
        synthesizer: RagSynthesizer(
          null,
          cloudProvider: () async =>
              const CloudConfig(baseUrl: 'https://example.com', apiKey: 'k'),
          chatOverride: (_, __) async => calls++ == 0
              ? '{"action":"ask","text":"持续多久？"}'
              : '{"action":"confirm","text":"怕冷两天，请核对。"}',
        )));
    await tester
        .pumpWidget(MaterialApp(home: Scaffold(body: QaTab(session: session))));
    await tester.enterText(find.byType(TextField), '我怕冷');
    await tester.pump();
    await tester.tap(find.text('问'));
    await tester.pumpAndSettle();
    expect(find.text('持续多久？'), findsOneWidget);
    await tester.enterText(find.byType(TextField), '两天');
    await tester.pump();
    await tester.tap(find.text('问'));
    await tester.pumpAndSettle();
    expect(find.text('我怕冷'), findsOneWidget);
    expect(find.text('信息无误，形成参考结果'), findsOneWidget);
    await tester.tap(find.text('新对话'));
    await tester.pumpAndSettle();
    expect(find.text('我怕冷'), findsNothing);
    await tester.pumpWidget(const SizedBox());
    await session.disposeAsync();
    await db.close();
  });
}
