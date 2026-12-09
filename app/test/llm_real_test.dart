// app/test/llm_real_test.dart
@Tags(['real'])
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:llama_cpp_dart/llama_cpp_dart.dart';
import 'package:nihaixia_app/llm/llm_service.dart';

void main() {
  test('full context stops before decoding and allows a fresh prompt', () {
    final llama = Llama(
      'assets/models/Qwen3.5-0.8B-Q6_K.gguf',
      ModelParams(),
      ContextParams()
        ..context = 256
        ..batch = 256
        ..threads = 4
        ..threadsBatch = 4,
    );
    addTearDown(llama.dispose);
    llama.setPrompt('Reply with hello.');
    final capacity = Llama.lib.llama_n_ctx(llama.context);
    llama.cursor = capacity;
    expect(llama.getNext(), ('', true));
    expect(llama.cursor, capacity);

    llama.clear();
    llama.setPrompt('Reply with OK.');
    final firstPosition = llama.cursor;
    llama.getNext();
    expect(llama.cursor, greaterThan(firstPosition));
  }, tags: ['real']);

  test('Qwen starts a local action response without a reasoning block',
      () async {
    final llm = LlmService(
      modelPath: 'assets/models/Qwen3.5-0.8B-Q6_K.gguf',
      ctxSize: 256,
    );
    addTearDown(llm.dispose);
    final out = await llm.generate(
      'Return only this JSON object: {"action":"ask","text":"How long?"}',
    );
    expect(out, isNotNull);
    expect(out, isNot(contains('<think>')));
    expect(out, contains('"action"'));
    expect(out, contains('"ask"'));
  }, tags: ['real']);

  test('real model generates', () async {
    const modelPath = 'assets/models/Qwen3.5-0.8B-Q6_K.gguf';
    final llm = LlmService(modelPath: modelPath);
    expect(llm.isAvailable, true);
    final out = await llm.generate('请回答：1+1等于几？');
    expect(out, isNotNull);
    expect(out, contains('2'));
  }, tags: ['real']);
}
