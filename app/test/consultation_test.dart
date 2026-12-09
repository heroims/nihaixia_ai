import 'dart:async';
import 'dart:convert';

import 'package:nihaixia_app/core/request_cancellation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nihaixia_app/cloud/cloud_config.dart';
import 'package:nihaixia_app/llm/rag_synthesizer.dart';
import 'package:nihaixia_app/llm/llm_service.dart';
import 'package:nihaixia_app/retrieval/consultation_session.dart';
import 'package:nihaixia_app/retrieval/qa_service.dart';
import 'package:nihaixia_app/core/models.dart';

class _LocalModel extends LlmService {
  _LocalModel() : super(modelPath: 'unused');

  @override
  bool get isAvailable => true;

  final prompts = <String>[];
  String output = '{"action":"ask","text":"持续多久？"}';

  @override
  Future<String?> generate(String prompt,
      {RequestCancellation? cancellation}) async {
    prompts.add(prompt);
    return output;
  }
}

void main() {
  const cfg = CloudConfig(baseUrl: 'https://example.com', apiKey: 'k');
  test('动态云端单独接入可用', () {
    expect(RagSynthesizer(null, cloudProvider: () async => cfg).enabled, true);
  });
  test('云端将动作编码成 JSON 字符串时仍执行检索并继续问答', () async {
    final queries = <String>[];
    var calls = 0;
    final synth = RagSynthesizer(
      null,
      cloud: cfg,
      chatOverride: (_, __) async => calls++ == 0
          ? jsonEncode(jsonEncode({'action': 'search', 'query': '《神农本草经》甘草'}))
          : jsonEncode('```json\n{"action":"ask","text":"需要查看哪段原文？"}\n```'),
    );
    final session = ConsultationSession(
      synthesize: (prompt, localPrompt, cancellation) =>
          synth.generateInstruction(prompt,
              localPrompt: localPrompt, cancellation: cancellation),
      retrieve: (query) async {
        queries.add(query);
        return const QaResult(hasAnswer: true, sources: [
          SearchHit(source: '神农本草经', heading: '甘草', text: '味甘平'),
        ]);
      },
    );
    await session.send('查甘草原文');
    expect(queries, ['《神农本草经》甘草']);
    expect(session.messages.last.text, '需要查看哪段原文？');
    expect(session.messages.last.channel, 'cloud');
  });

  test('核对动作允许正文字段中的实际换行', () async {
    const summary = '已收集到以下信息：\n1. 头痛三天\n2. 用户说「没有发热」';
    final raw = jsonEncode({'action': 'confirm', 'text': summary})
        .replaceAll(r'\n', '\n');
    final session = ConsultationSession(
      synthesize: (_, __, ___) async => SynthResult(raw, 'local'),
      retrieve: (_) async => throw StateError('核对动作不应发起检索'),
    );
    await session.send('我头痛三天，没有发热');
    expect(session.stage, ConsultationStage.confirming);
    expect(session.messages.last.text, summary);
  });

  test('核对正文允许反斜杠后紧接实际换行', () async {
    const summary = '已收集到以下信息：\n1. 头痛三天';
    final raw = jsonEncode({'action': 'confirm', 'text': summary})
        .replaceAll(r'\n', r'\' '\n');
    final session = ConsultationSession(
      synthesize: (_, __, ___) async => SynthResult(raw, 'local'),
      retrieve: (_) async => throw StateError('核对动作不应发起检索'),
    );
    await session.send('我头痛三天');
    expect(session.stage, ConsultationStage.confirming);
    expect(session.messages.last.text, summary);
  });

  test('端侧动作截断时用同一轮上下文重试一次', () async {
    var calls = 0;
    var retryPrompt = '';
    final session = ConsultationSession(
      synthesize: (_, localPrompt, __) async {
        if (++calls == 1) {
          return const SynthResult('{"action":"confirm","text":"未闭合', 'local');
        }
        retryPrompt = localPrompt(3000)!;
        return const SynthResult(
            '{"action":"confirm","text":"请核对信息"}', 'local');
      },
      retrieve: (_) async => throw StateError('核对动作不应发起检索'),
    );
    await session.send('我头痛三天');
    expect(calls, 2);
    expect(retryPrompt, contains('单行标准 JSON'));
    expect(session.stage, ConsultationStage.confirming);
    expect(session.messages.map((m) => m.text), ['我头痛三天', '请核对信息']);
  });

  test('无法解析的问诊动作提示格式错误并保留原话', () async {
    final session = ConsultationSession(
      synthesize: (_, __, ___) async =>
          const SynthResult('["search"]', 'cloud'),
      retrieve: (_) async => throw StateError('无效动作不能执行检索'),
    );
    await session.send('查原文');
    expect(session.messages.first.text, '查原文');
    expect(session.messages.last.text, contains('格式'));
    expect(session.messages.last.text, isNot(contains('模型连接')));
  });

  test('云端完整历史照常发送，失败时端侧保留问答事实并压缩上下文', () async {
    final local = _LocalModel();
    final cloudPrompts = <String>[];
    var cloudOffline = false;
    final synth = RagSynthesizer(
      local,
      cloud: cfg,
      chatOverride: (_, messages) async {
        expect(messages.single['role'], 'user');
        cloudPrompts.add(messages.single['content']!);
        if (cloudOffline) throw StateError('offline');
        return switch (cloudPrompts.length) {
          1 => '{"action":"knowledge","text":"查询"}',
          3 => '{"action":"search","query":"恶寒"}',
          _ => '{"action":"ask","text":"有发热吗？"}',
        };
      },
    );
    final longAnswer = '知识库原文${'甲' * 3300}';
    final session = ConsultationSession(
      synthesize: (prompt, localPrompt, cancellation) =>
          synth.generateInstruction(prompt,
              localPrompt: localPrompt, cancellation: cancellation),
      answerKnowledge: (_, __) async =>
          QaResult(hasAnswer: true, answer: longAnswer),
      retrieve: (_) async => const QaResult(hasAnswer: true, sources: [
        SearchHit(source: '伤寒论', heading: '条文', text: '恶寒'),
      ]),
    );
    await session.send('桂枝汤是什么？');
    await session.send('我怕冷两天');
    expect(cloudPrompts.last, contains(longAnswer));
    expect(local.prompts, isEmpty);
    await session.send('没有发热');
    expect(cloudPrompts.last, contains('[1] 伤寒论·条文：恶寒'));

    cloudOffline = true;
    local.output = '{"action":"confirm","text":"怕冷两天，未发热，请核对。"}';
    await session.send('更正：其实是三天');
    expect(cloudPrompts.last, contains(longAnswer));
    expect(local.prompts.single.length, lessThanOrEqualTo(3000));
    expect(local.prompts.single, isNot(contains(longAnswer)));
    expect(local.prompts.single, contains('助手：有发热吗？\n用户：没有发热'));
    expect(local.prompts.single, contains('用户：更正：其实是三天'));
    expect(local.prompts.single, contains('[1] 伤寒论·条文：恶寒'));
    expect(session.stage, ConsultationStage.confirming);

    local.output = '{"action":"final","text":"仅供参考"}';
    await session.send('信息无误', confirmed: true);
    expect(local.prompts.last, contains('当前点击确认：true'));
    expect(local.prompts.last, contains('怕冷两天，未发热，请核对。'));
    expect(session.stage, ConsultationStage.complete);
    expect(session.messages.last.sources.single.text, '恶寒');
  });

  test('停止确认保留核对状态，已取消的云端请求不触发端侧回退', () async {
    final local = _LocalModel();
    final response = Completer<String>();
    final started = Completer<void>();
    var calls = 0;
    final synth = RagSynthesizer(
      local,
      cloud: cfg,
      chatOverride: (_, __) async {
        if (calls++ == 0) return '{"action":"confirm","text":"请核对"}';
        started.complete();
        return response.future;
      },
    );
    final session = ConsultationSession(
      synthesize: (prompt, localPrompt, cancellation) =>
          synth.generateInstruction(prompt,
              localPrompt: localPrompt, cancellation: cancellation),
      retrieve: (_) async => const QaResult(hasAnswer: false),
    );
    await session.send('我怕冷');
    final cancellation = RequestCancellation();
    final confirmation =
        session.send('确认', confirmed: true, cancellation: cancellation);
    await started.future;
    cancellation.cancel();
    await confirmation;
    expect(session.stage, ConsultationStage.confirming);
    expect(session.messages.map((m) => m.text), ['我怕冷', '请核对']);

    response.completeError(StateError('offline'));
    await Future<void>.delayed(Duration.zero);
    expect(local.prompts, isEmpty);
  });

  test('端侧只有未结束的思考文本时提示缺少正文并保留对话', () async {
    final local = _LocalModel()..output = '<think>尚未生成正文';
    final synth = RagSynthesizer(local);
    final session = ConsultationSession(
      synthesize: (prompt, localPrompt, cancellation) =>
          synth.generateInstruction(prompt,
              localPrompt: localPrompt, cancellation: cancellation),
      retrieve: (_) async => const QaResult(hasAnswer: false),
    );
    await session.send('查甘草原文');
    expect(session.messages.first.text, '查甘草原文');
    expect(session.messages.last.text, contains('端侧模型未生成可用正文'));
    expect(session.messages.last.text, isNot(contains('尚未生成正文')));
  });

  test('必要信息超预算时端侧停止，原话保留', () async {
    final local = _LocalModel();
    final synth = RagSynthesizer(local);
    final session = ConsultationSession(
      synthesize: (prompt, localPrompt, cancellation) =>
          synth.generateInstruction(prompt,
              localPrompt: localPrompt, cancellation: cancellation),
      retrieve: (_) async => const QaResult(hasAnswer: false),
    );
    final text = '症状${'甲' * 3500}';
    await session.send(text);
    expect(local.prompts, isEmpty);
    expect(session.messages.first.text, text);
    expect(session.messages.last.text, contains('端侧上下文'));
    expect(session.stage, ConsultationStage.collecting);
  });

  test('检索追问并确认后输出，保留历史证据', () async {
    final prompts = <String>[];
    final outputs = [
      '{"action":"search","query":"恶寒"}',
      '{"action":"ask","text":"持续多久？"}',
      '{"action":"confirm","text":"怕冷两天，请核对。"}',
      '{"action":"final","text":"仅供参考的分析"}',
    ];
    final session = ConsultationSession(
      synthesize: (prompt, _, __) async {
        prompts.add(prompt);
        return SynthResult(outputs.removeAt(0), 'cloud');
      },
      retrieve: (q) async => const QaResult(hasAnswer: true, sources: [
        SearchHit(source: '伤寒论', heading: '条文', text: '恶寒'),
      ]),
    );
    await session.send('我怕冷');
    expect(session.messages.last.text, '持续多久？');
    await session.send('两天');
    expect(session.stage, ConsultationStage.confirming);
    await session.send('确认', confirmed: true);
    expect(session.stage, ConsultationStage.complete);
    expect(prompts.last, contains('我怕冷'));
    expect(prompts.last, contains('恶寒'));
    expect(session.messages.last.sources, hasLength(1));
  });
  test('模型提前结束被拦截', () async {
    final session = ConsultationSession(
      synthesize: (_, __, ___) async =>
          const SynthResult('{"action":"final","text":"结论"}', 'cloud'),
      retrieve: (_) async => const QaResult(hasAnswer: false),
    );
    await session.send('不舒服');
    expect(session.stage, isNot(ConsultationStage.complete));
    expect(session.messages.last.text, isNot('结论'));
  });
  test('知识问题直接回答且不要求确认', () async {
    final session = ConsultationSession(
      synthesize: (_, __, ___) async =>
          const SynthResult('{"action":"knowledge","text":"查询"}', 'cloud'),
      retrieve: (_) async => const QaResult(hasAnswer: false),
      answerKnowledge: (_, __) async =>
          const QaResult(hasAnswer: true, answer: '方剂资料', channel: 'cloud'),
    );
    await session.send('桂枝汤是什么');
    expect(session.messages.last.text, '方剂资料');
    expect(session.stage, ConsultationStage.collecting);
  });
  test('端侧重复追问时保留回答并要求一个新的问题', () async {
    final prompts = <String>[];
    final session = ConsultationSession(
      synthesize: (_, localPrompt, __) async {
        prompts.add(localPrompt(3000)!);
        return SynthResult(
          switch (prompts.length) {
            1 => '{"action":"ask","text":"持续多久？"}',
            2 => '{"action":"ask","text":"持续 多久?"}',
            _ => '{"action":"ask","text":"夜里也会出现吗？"}',
          },
          'local',
        );
      },
      retrieve: (_) async => const QaResult(hasAnswer: false),
    );
    await session.send('我头痛');
    await session.send('三天');
    expect(session.messages.map((m) => m.text),
        ['我头痛', '持续多久？', '三天', '夜里也会出现吗？']);
    expect(prompts.last, contains('刚才的追问已问过'));
    expect(prompts.last, contains('用户：三天'));
  });

  test('端侧持续重复追问时只重试一次，云端重复追问保持原样', () async {
    for (final channel in ['local', 'cloud']) {
      var calls = 0;
      final session = ConsultationSession(
        synthesize: (_, __, ___) async {
          calls++;
          return SynthResult('{"action":"ask","text":"持续多久？"}', channel);
        },
        retrieve: (_) async => const QaResult(hasAnswer: false),
      );
      await session.send('我头痛');
      await session.send('三天');
      expect(calls, channel == 'local' ? 3 : 2);
      expect(session.messages.last.text,
          channel == 'local' ? contains('没有提出新的追问') : '持续多久？');
    }
  });

  test('端侧重复检索时展示本轮的知识库出处', () async {
    final queries = <String>[];
    final localPrompts = <String>[];
    final session = ConsultationSession(
      synthesize: (_, localPrompt, __) async {
        localPrompts.add(localPrompt(3000)!);
        return const SynthResult('{"action":"search","query":"甘草"}', 'local');
      },
      retrieve: (query) async {
        queries.add(query);
        return const QaResult(hasAnswer: true, sources: [
          SearchHit(source: '神农本草经', heading: '甘草', text: '味甘平'),
        ]);
      },
    );
    await session.send('想了解甘草原文');
    expect(queries, ['甘草']);
    expect(localPrompts, hasLength(2));
    expect(localPrompts.last, contains('不要重复检索同一关键词'));
    expect(session.stage, ConsultationStage.collecting);
    expect(session.messages.last.channel, 'retrieval');
    expect(session.messages.last.sources.single.text, '味甘平');
  });

  test('端侧换词检索到上限未命中时给出明确提示', () async {
    var calls = 0;
    final session = ConsultationSession(
      synthesize: (_, __, ___) async =>
          SynthResult('{"action":"search","query":"关键词${++calls}"}', 'local'),
      retrieve: (_) async => const QaResult(hasAnswer: false),
    );
    await session.send('查阅资料');
    expect(calls, 4);
    expect(session.messages.last.text, contains('未找到相关知识库资料'));
    expect(session.messages.last.sources, isEmpty);
  });

  test('云端重复检索时展示已经找到的出处', () async {
    final queries = <String>[];
    final prompts = <String>[];
    final synth = RagSynthesizer(
      null,
      cloud: cfg,
      chatOverride: (_, messages) async {
        prompts.add(messages.single['content']!);
        return prompts.length == 1
            ? '{\n  "action": "search",\n  "query": "流清鼻涕"\n}'
            : '{"action":"search","query":"风邪犯肺 清涕 无汗 头痛"}';
      },
    );
    final session = ConsultationSession(
      synthesize: (prompt, localPrompt, cancellation) =>
          synth.generateInstruction(prompt,
              localPrompt: localPrompt, cancellation: cancellation),
      retrieve: (query) async {
        queries.add(query);
        return const QaResult(hasAnswer: true, sources: [
          SearchHit(source: '知识库', heading: '原文', text: '节选内容'),
        ]);
      },
    );
    await session.send('流透明鼻涕一天了');
    expect(queries, ['流清鼻涕', '风邪犯肺 清涕 无汗 头痛']);
    expect(prompts, hasLength(3));
    expect(prompts.last, contains('不要重复检索同一关键词'));
    expect(session.messages.last.sources.single.text, '节选内容');
    expect(session.stage, ConsultationStage.collecting);
  });

  test('连续检索有上限，无命中反馈给下一次模型', () async {
    var calls = 0;
    var lastPrompt = '';
    final session = ConsultationSession(
      synthesize: (prompt, _, __) async {
        calls++;
        lastPrompt = prompt;
        return SynthResult(
            '{"action":"search","query":"恶寒 ${calls}"}', 'cloud');
      },
      retrieve: (_) async => const QaResult(hasAnswer: false),
    );
    await session.send('怕冷');
    expect(calls, 4);
    expect(lastPrompt, contains('未找到依据'));
    expect(lastPrompt, contains('这是本轮最后一步'));
    expect(session.messages.last.text, contains('未找到相关知识库资料'));
  });
  test('端侧点击确认后若重复核对，会再试一次并允许先检索再给结果', () async {
    final prompts = <String>[];
    final session = ConsultationSession(
      synthesize: (_, localPrompt, __) async {
        prompts.add(localPrompt(3000)!);
        return SynthResult(
          switch (prompts.length) {
            1 || 2 => '{"action":"confirm","text":"请核对已描述的症状"}',
            3 => '{"action":"search","query":"流鼻涕"}',
            _ => '{"action":"final","text":"来源及不确定性"}',
          },
          'local',
        );
      },
      retrieve: (_) async => const QaResult(hasAnswer: true, sources: [
        SearchHit(source: '知识库', heading: '相关资料', text: '原文片段'),
      ]),
    );
    await session.send('流透明鼻涕一天了');
    expect(session.stage, ConsultationStage.confirming);
    await session.send('信息无误，请形成参考结果', confirmed: true);
    expect(prompts, hasLength(4));
    expect(prompts[2], contains('用户已核对'));
    expect(prompts[2], isNot(contains('信息足够后用')));
    expect(session.stage, ConsultationStage.complete);
    expect(session.messages.where((m) => m.text == '请核对已描述的症状'), hasLength(1));
    expect(session.messages.last.sources.single.text, '原文片段');
  });

  test('端侧持续要求重新核对时停止循环，保留原话与首次核对', () async {
    var calls = 0;
    final session = ConsultationSession(
      synthesize: (_, __, ___) async {
        calls++;
        return const SynthResult(
            '{"action":"confirm","text":"请核对已描述的症状"}', 'local');
      },
      retrieve: (_) async => const QaResult(hasAnswer: false),
    );
    await session.send('流透明鼻涕一天了');
    await session.send('信息无误，请形成参考结果', confirmed: true);
    expect(calls, 3);
    expect(session.stage, ConsultationStage.collecting);
    expect(session.messages.first.text, '流透明鼻涕一天了');
    expect(session.messages.where((m) => m.text == '请核对已描述的症状'), hasLength(1));
    expect(session.messages.last.text, contains('未能形成参考结果'));
  });

  test('用户纠正后必须重新确认', () async {
    var calls = 0;
    final session = ConsultationSession(
      synthesize: (_, __, ___) async => SynthResult(
          calls++ == 0
              ? '{"action":"confirm","text":"请核对"}'
              : '{"action":"final","text":"提前结论"}',
          'cloud'),
      retrieve: (_) async => const QaResult(hasAnswer: false),
    );
    await session.send('头痛');
    await session.send('其实是腹痛');
    expect(session.stage, ConsultationStage.collecting);
    expect(session.messages.last.text, isNot('提前结论'));
  });
  test('异常保留对话并可重试', () async {
    final session = ConsultationSession(
      synthesize: (_, __, ___) async => throw Exception('offline'),
      retrieve: (_) async => const QaResult(hasAnswer: false),
    );
    await session.send('头痛');
    expect(session.messages.first.text, '头痛');
    expect(session.messages.last.text, contains('重试'));
  });
}
