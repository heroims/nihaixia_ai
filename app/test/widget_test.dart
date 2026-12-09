import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nihaixia_app/app.dart';
import 'package:nihaixia_app/core/database.dart';
import 'package:nihaixia_app/core/models.dart';
import 'package:nihaixia_app/ui/widgets/source_list.dart';
import 'package:nihaixia_app/ui/widgets/warning_card.dart';

void main() {
  testWidgets('app shows three tabs and disclaimer', (tester) async {
    await tester.pumpWidget(const NihaixiaApp());
    expect(find.text('自由问答'), findsOneWidget);
    expect(find.text('引导式诊断'), findsOneWidget);
    expect(find.text('设置'), findsOneWidget);
    expect(find.textContaining('仅供学习参考'), findsWidgets);
  });

  testWidgets('三页在窄屏和大字体下仍可操作', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(320, 640);
    tester.platformDispatcher.textScaleFactorTestValue = 1.6;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

    await tester.pumpWidget(const NihaixiaApp());
    await tester.pumpAndSettle();
    await tester.tap(find.text('小柴胡汤什么时候用？'));
    await tester.pumpAndSettle();
    final input = tester.widget<TextField>(find.byType(TextField));
    expect(input.controller?.text, '小柴胡汤什么时候用？');
    expect(tester.takeException(), isNull);

    await tester.tap(find.text('引导式诊断'));
    await tester.pumpAndSettle();
    expect(find.text('怕冷'), findsOneWidget);
    expect(tester.takeException(), isNull);

    await tester.tap(find.text('设置'));
    await tester.pumpAndSettle();
    expect(find.text('推理模式'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('app pumps with in-memory db', (tester) async {
    await tester.pumpWidget(
        NihaixiaApp(database: AppDatabase(NativeDatabase.memory())));
    expect(find.text('自由问答'), findsOneWidget);
    expect(find.textContaining('仅供学习参考'), findsWidgets);
  });

  testWidgets('memory db init degrades gracefully when llm resolve fails',
      (tester) async {
    // 带 db 会触发 _initLlm → resolve() → path_provider 在测试环境抛
    // MissingPluginException，应被 _initLlm 捕获并降级纯检索，不得有未处理异常。
    await tester.pumpWidget(
        NihaixiaApp(database: AppDatabase(NativeDatabase.memory())));
    // 让 _initLlm 的异常路径在测试体内完成，避免结束后的异步残留。
    await tester.pump();
    expect(find.text('自由问答'), findsOneWidget);
    await tester.pump();
  });

  testWidgets('SourceList renders source·heading per hit', (tester) async {
    await tester.pumpWidget(const MaterialApp(
      home: Scaffold(
        body: SourceList(sources: [
          SearchHit(source: '神农本草经', heading: '甘草', text: '甘平'),
          SearchHit(source: '伤寒论', heading: '第1条', text: '太阳之为病'),
        ]),
      ),
    ));
    expect(find.text('参考出处'), findsOneWidget);
    expect(find.text('甘草'), findsOneWidget);
    expect(find.text('第1条'), findsOneWidget);
    await tester.tap(find.text('第1条'));
    await tester.pumpAndSettle();
    expect(find.text('太阳之为病', findRichText: true), findsOneWidget);
  });

  testWidgets('SourceList with empty sources renders nothing', (tester) async {
    await tester.pumpWidget(const MaterialApp(
      home: Scaffold(body: SourceList(sources: [])),
    ));
    expect(find.text('参考出处'), findsNothing);
  });

  testWidgets('settings tab accessible', (tester) async {
    await tester.pumpWidget(const NihaixiaApp());
    expect(find.byIcon(Icons.settings), findsOneWidget);
  });

  testWidgets('emergency warning card renders', (tester) async {
    await tester.pumpWidget(const MaterialApp(
      home: Scaffold(body: WarningCard(text: '出现胸痛，请立即就医')),
    ));
    expect(find.textContaining('立即就医'), findsOneWidget);
  });
}
