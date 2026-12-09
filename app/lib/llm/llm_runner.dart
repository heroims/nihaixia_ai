// app/lib/llm/llm_runner.dart
// ignore_for_file: avoid_print
import 'package:nihaixia_app/core/request_cancellation.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:ffi' as ffi;
import 'dart:isolate';

import 'package:llama_cpp_dart/llama_cpp_dart.dart';

/// llama_cpp_dart 0.0.7 的隔离岛 Runner。
///
/// 计划伪代码基于 0.2.x 的 LlamaParent/LlamaLoad/LlamaStatus API，但本项目
/// Flutter 3.19.4 / Dart 3.3.2 无法解析 0.2.x（typed_isolate 需要 meta
/// ^1.15.0，Flutter SDK 钉死 meta 1.11.0），实际解析到 0.0.7。
/// 0.0.7 无 LlamaParent，改为在独立 isolate 内直接持有同步 `Llama`，
/// 通过消息协议暴露 ensureLoaded / generate / dispose。
class LlmRunner {
  Isolate? _isolate;
  ReceivePort? _control;
  SendPort? _port;
  Completer<SendPort> _boot = Completer<SendPort>();
  Completer<void>? _loadDone;
  Completer<void>? _disposeAck;
  String? _loadError;
  final Map<int, _Pending> _pending = {};
  bool _loaded = false;
  bool _disposed = false;
  int _nextId = 0;
  Future<void>? _loading;
  Future<void>? _stopping;

  /// 在后台 isolate 中加载模型。失败（含 native 库缺失）抛出异常。
  Future<void> ensureLoaded({
    required String modelPath,
    int nCtx = 4096,
    double temp = 0.3,
  }) =>
      _loading ??= _ensureLoaded(modelPath: modelPath, nCtx: nCtx, temp: temp)
          .whenComplete(() => _loading = null);

  Future<void> _ensureLoaded({
    required String modelPath,
    int nCtx = 4096,
    double temp = 0.3,
  }) async {
    if (_disposed) throw StateError('runner 已释放');
    if (_loaded) {
      print('[LLM] ensureLoaded: already loaded');
      return;
    }
    print('[LLM] ensureLoaded: start, path=$modelPath nCtx=$nCtx');
    if (_isolate == null) {
      _control = ReceivePort();
      _isolate = await Isolate.spawn(_isolateMain, _control!.sendPort);
      _control!.listen(_onMessage);
      try {
        _port = await _boot.future.timeout(const Duration(seconds: 10));
        print('[LLM] isolate booted');
      } on TimeoutException {
        // 启动超时：清空本次启动状态并换新 completer，令下次 ensureLoaded
        // 走全新 isolate，避免挂在永不完成的 _boot 上。此时日志桥尚未安装
        // （延迟到首次 load 才注册），强杀无悬垂回调风险。
        print('[LLM] isolate boot TIMEOUT, resetting');
        _isolate?.kill(priority: Isolate.immediate);
        _control?.close();
        _isolate = null;
        _control = null;
        _port = null;
        _boot = Completer<SendPort>();
        rethrow;
      }
    }
    final done = _loadDone = Completer<void>();
    final sw = Stopwatch()..start();
    _port!.send({
      'cmd': 'load',
      'path': modelPath,
      'nCtx': nCtx,
      'temp': temp,
    });
    try {
      await done.future.timeout(const Duration(seconds: 120));
      print(
          '[LLM] ensureLoaded: load returned in ${sw.elapsedMilliseconds}ms, error=$_loadError');
    } on TimeoutException {
      print('[LLM] ensureLoaded: load TIMEOUT after 120s');
      rethrow;
    }
    if (_loadError != null) {
      final err = _loadError;
      _loadError = null;
      print('[LLM] ensureLoaded: load error=$err');
      throw StateError('模型加载失败: $err');
    }
    print('[LLM] ensureLoaded: done');
  }

  /// 生成全文，直到 EOS 或超时；超时返回已生成的文本并停止该轮。
  Future<String> generate(
    String prompt, {
    Duration timeout = const Duration(seconds: 300),
    RequestCancellation? cancellation,
  }) async {
    cancellation?.check();
    // The UI can start another turn before the worker has finished stopping.
    final stopping = _stopping;
    if (stopping != null) await stopping;
    cancellation?.check();
    final port = _port;
    if (port == null || !_loaded) throw StateError('模型未加载');
    final id = _nextId++;
    final completer = Completer<String>();
    _pending[id] = _Pending(completer, StringBuffer());
    final sw = Stopwatch()..start();
    print('[LLM] generate: id=$id promptLen=${prompt.length}');
    port.send({'cmd': 'generate', 'id': id, 'prompt': prompt});
    if (cancellation != null) {
      unawaited(cancellation.whenCancelled.then((_) {
        if (!_pending.containsKey(id)) return;
        // Wait for the worker to finish clearing the model's context before
        // admitting the next request. Do not count this stop as a model error.
        _stopping = completer.future.then<void>((_) {}, onError: (Object _) {});
        port.send({'cmd': 'stop', 'id': id});
      }));
    }
    try {
      final out = await completer.future.timeout(timeout, onTimeout: () {
        print('[LLM] generate: id=$id TIMEOUT after ${timeout.inSeconds}s');
        port.send({'cmd': 'stop', 'id': id});
        cancellation?.check();
        final p = _pending.remove(id);
        return p?.buffer.toString() ?? '';
      });
      cancellation?.check();
      print(
          '[LLM] generate: id=$id done in ${sw.elapsedMilliseconds}ms, outLen=${out.length}');
      return out;
    } catch (e) {
      if (cancellation?.isCancelled != true) _pending.remove(id);
      print('[LLM] generate: id=$id ERROR: $e');
      rethrow;
    }
  }

  /// 优雅释放：等 runner isolate 复位全局日志回调并释放原生上下文后再杀。
  ///
  /// 绝不能在收到 ack 前强杀：llama_log_set 注册的 FFI 回调是进程级全局
  /// 状态，isolate 一死回调即悬垂，原生侧（含 ggml 计算线程）再打任何
  /// 日志就会跳进死 isolate 的跳板 → SIGSEGV 写空地址（iOS 模拟器实测）。
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    final port = _port;
    final isolate = _isolate;
    if (port == null || isolate == null) {
      // isolate 从未启动（或已清理）：无任何全局回调，直接收端口即可。
      _control?.close();
      _control = null;
      _loaded = false;
      return;
    }
    final ack = _disposeAck = Completer<void>();
    port.send({'cmd': 'dispose'});
    try {
      // 超时须大于最慢的模型加载（Android 模拟器实测 ~16s）：isolate 单
      // 事件循环，'dispose' 要等 'load' 处理完才会被处理，过早超时会把
      // 本可优雅收尾的 isolate 孤儿化，白占一份模型内存。
      await ack.future.timeout(const Duration(seconds: 30));
      // 收尾完成：回调已复位、上下文已释放，此刻强杀安全。
      isolate.kill(priority: Isolate.immediate);
      print('[LLM] runner disposed gracefully');
    } on TimeoutException {
      // 收尾超时（如模型仍在加载）：不杀 isolate——杀掉必留悬垂回调。
      // 孤儿化：isolate 存活则回调始终有效，安全；资源随进程退出回收。
      print('[LLM] runner dispose TIMEOUT, orphaning isolate (no kill)');
    }
    _disposeAck = null;
    _control?.close();
    _port = null;
    _isolate = null;
    _control = null;
    _loaded = false;
  }

  void _onMessage(dynamic msg) {
    if (msg is SendPort) {
      if (!_boot.isCompleted) _boot.complete(msg);
      return;
    }
    if (msg is! Map) return;
    switch (msg['type']) {
      case 'loaded':
        _loaded = true;
        _loadDone?.complete();
        break;
      case 'load_error':
        _loadError = msg['message'] as String;
        _loadDone?.complete();
        break;
      case 'token':
        final id = msg['id'] as int;
        _pending[id]?.buffer.write(msg['text'] as String);
        break;
      case 'done':
        final id = msg['id'] as int;
        final p = _pending.remove(id);
        if (p != null && !p.completer.isCompleted) {
          p.completer.complete(p.buffer.toString());
        }
        break;
      case 'error':
        final id = msg['id'] as int;
        final p = _pending.remove(id);
        if (p != null && !p.completer.isCompleted) {
          p.completer.completeError(StateError(msg['message'] as String));
        }
        break;
      case 'disposed':
        _disposeAck?.complete();
        break;
    }
  }
}

class _Pending {
  final Completer<String> completer;
  final StringBuffer buffer;
  _Pending(this.completer, this.buffer);
}

void _isolateMain(SendPort mainPort) {
  final port = ReceivePort();
  mainPort.send(port.sendPort);
  final host = _IsolateHost(port, mainPort);
  port.listen(host.onMessage);
}

typedef _LlamaLogNative = ffi.Void Function(
    ffi.Int32, ffi.Pointer<ffi.Char>, ffi.Pointer<ffi.Void>);

/// 把 llama.cpp/ggml 的原生日志桥接到 Dart print（→ logcat）。
///
/// 必须在 runner isolate 内、首次 load 前调用：Pointer.fromFunction 创建的
/// 回调只能被创建它的 isolate 调用，跨 isolate 调用会触发 Dart 运行时 abort。
/// 模型加载失败时 llama.cpp 会把原因打到日志，没有这个桥接在 Android 上
/// 完全看不到（stderr 不进 logcat）。
void _bridgeLlamaLogs() {
  try {
    final cb = ffi.Pointer.fromFunction<_LlamaLogNative>(_onLlamaLog);
    Llama.lib.llama_log_set(cb, ffi.Pointer.fromAddress(0));
    print('[LLM:iso] native log bridge installed');
  } catch (e) {
    print('[LLM:iso] log bridge failed: $e');
  }
}

void _onLlamaLog(
    int level, ffi.Pointer<ffi.Char> text, ffi.Pointer<ffi.Void> _) {
  final bytes = <int>[];
  var i = 0;
  while (true) {
    final b = text[i++];
    if (b == 0) break;
    bytes.add(b);
  }
  final msg = utf8.decode(bytes, allowMalformed: true).trim();
  if (msg.isNotEmpty) print('[llama.cpp] $msg');
}

class _IsolateHost {
  final ReceivePort port;
  final SendPort mainPort;
  final LlmGate gate = LlmGate();
  Llama? llama;
  bool stopRequested = false;
  int activeId = -1;
  bool logBridged = false;
  bool disposing = false;

  _IsolateHost(this.port, this.mainPort);

  void onMessage(dynamic msg) {
    if (msg is! Map) return;
    switch (msg['cmd']) {
      case 'load':
        // 日志桥延迟到首次 load 才安装：boot 阶段被强杀（启动超时）时
        // 尚无任何全局回调，kill 天然安全。
        if (!logBridged) {
          _bridgeLlamaLogs();
          logBridged = true;
        }
        try {
          final nCtx = msg['nCtx'] as int;
          final temp = (msg['temp'] as num).toDouble();
          final ctx = ContextParams()
            ..context = nCtx
            ..batch = nCtx
            // ggml 自旋线程池在模拟器 vCPU 调度下高线程数易屏障死锁
            // （实测 8 线程首 token 后永久阻塞），压到 4 稳定。
            ..threads = 4
            ..threadsBatch = 4;
          final sampler = SamplingParams()
            ..temp = temp
            ..topK = 40
            ..topP = 0.9;
          print('[LLM:iso] load: constructing Llama for ${msg['path']}');
          final sw = Stopwatch()..start();
          llama = Llama(
            msg['path'] as String,
            ModelParams(),
            ctx,
            sampler,
          );
          print(
              '[LLM:iso] load: Llama constructed in ${sw.elapsedMilliseconds}ms');
          mainPort.send({'type': 'loaded'});
        } catch (e) {
          print('[LLM:iso] load: ERROR $e');
          mainPort.send({'type': 'load_error', 'message': e.toString()});
        }
        break;
      case 'generate':
        final id = msg['id'] as int;
        final l = llama;
        if (l == null) {
          mainPort.send({'type': 'error', 'id': id, 'message': '模型未加载'});
          break;
        }
        // 单飞闸门（Option A）：上一个生成尚未结束时，直接拒绝本次生成，
        // 经 per-id 缓冲回到 generate() 变为 error，调用方降级为检索-only。
        if (!gate.tryAcquire()) {
          mainPort.send({
            'type': 'error',
            'id': id,
            'message': 'busy: 已有生成任务进行中',
          });
          break;
        }
        stopRequested = false;
        activeId = id;
        unawaited(_generate(l, id, msg['prompt'] as String));
        break;
      case 'stop':
        if (msg['id'] == activeId) stopRequested = true;
        break;
      case 'dispose':
        disposing = true;
        // 生成中不能立刻释放：_generate 正在推进同一 Llama 指针，此处
        // free 会 use-after-free。挂起标记，生成结束的 finally 里补收尾。
        if (!gate.busy) _teardown();
        break;
    }
  }

  /// 复位全局日志回调 → 释放原生上下文 → 回 ack → 关端口。
  /// llama.cpp 对 null 回调回退到默认 stderr 实现（llama-impl.cpp:30），
  /// 复位后本 isolate 不再持有任何被原生侧引用的指针，宿主可安全 kill。
  void _teardown() {
    try {
      Llama.lib.llama_log_set(
          ffi.Pointer.fromAddress(0), ffi.Pointer.fromAddress(0));
      llama?.dispose();
      llama = null;
      print('[LLM:iso] teardown done');
    } catch (e) {
      print('[LLM:iso] teardown error: $e');
    }
    mainPort.send({'type': 'disposed'});
    port.close();
  }

  Future<void> _generate(Llama llama, int id, String prompt) async {
    try {
      // Match the bundled Qwen3.5 GGUF template with thinking disabled.
      llama.setPrompt(
        '<|im_start|>user\n$prompt<|im_end|>\n<|im_start|>assistant\n'
        '<think>\n\n</think>\n\n',
      );
      print('[LLM:iso] generate $id: start '
          'promptTokens=${llama.cursor} context=${llama.contextCapacity}');
      final sw = Stopwatch()..start();
      var tokens = 0;
      var lastReport = Stopwatch()..start();
      while (!stopRequested) {
        final (token, done) = llama.getNext();
        if (token.isNotEmpty) {
          tokens++;
          mainPort.send({'type': 'token', 'id': id, 'text': token});
        }
        // 进度心跳：区分「生成慢」与「原生 decode 死锁」（后者连 dispose
        // 消息都无法处理，是 iOS 模拟器闪退链路的前置条件）。
        if (lastReport.elapsedMilliseconds >= 10000) {
          print('[LLM:iso] generate $id: progress tokens=$tokens '
              '(${(tokens / (lastReport.elapsedMilliseconds / 1000)).toStringAsFixed(1)} tok/s)');
          lastReport.reset();
        }
        if (done) break;
        await Future<void>.delayed(Duration.zero);
      }
      final usedContext = llama.cursor;
      llama.clear();
      print(
          '[LLM:iso] generate $id: done ${sw.elapsedMilliseconds}ms tokens=$tokens contextUsed=$usedContext');
      mainPort.send({'type': 'done', 'id': id});
    } catch (e) {
      print('[LLM:iso] generate $id: ERROR $e');
      mainPort.send({'type': 'error', 'id': id, 'message': e.toString()});
    } finally {
      // 成功/超时/异常任一路径都必须释放闸门，否则后续生成被永久拒绝。
      gate.release();
      stopRequested = false;
      activeId = -1;
      // dispose 在生成期间到达：现在指针才空闲，补做安全收尾。
      if (disposing) _teardown();
    }
  }
}

/// 单飞闸门：同一时刻只允许一个生成任务在 Llama 上推进。
///
/// 纯 Dart 实现，不依赖 isolate 协议与原生库，可在单元测试中直接验证
/// Option A（拒绝式串行化）语义；host 侧接入见 `_IsolateHost.onMessage`。
/// 真机上的并发生成集成验证由 Task 26 覆盖（本机无原生库无法真实加载模型）。
class LlmGate {
  bool _busy = false;

  bool get busy => _busy;

  /// 尝试占用闸门。若已有生成任务在进行中则返回 false（调用方应拒绝新任务）。
  bool tryAcquire() {
    if (_busy) return false;
    _busy = true;
    return true;
  }

  /// 释放闸门，幂等。
  void release() => _busy = false;
}
