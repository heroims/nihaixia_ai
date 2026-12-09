import 'package:nihaixia_app/core/request_cancellation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_markdown/flutter_markdown.dart';
import 'package:nihaixia_app/core/database.dart';
import 'package:nihaixia_app/core/models.dart';
import 'package:nihaixia_app/llm/inference_session.dart';
import 'package:nihaixia_app/retrieval/qa_service.dart';
import 'package:nihaixia_app/retrieval/consultation_session.dart';
import 'widgets/disclaimer_banner.dart';
import 'widgets/source_list.dart';
import 'widgets/warning_card.dart';

class QaTab extends StatefulWidget {
  final InferenceSession? session;
  final AppDatabase? db;
  const QaTab({super.key, this.session, this.db});
  @override
  State<QaTab> createState() => _QaTabState();
}

class _QaTabState extends State<QaTab> {
  final _controller = TextEditingController();
  final _inputFocus = FocusNode();
  final _scrollController = ScrollController();
  ConsultationSession? _conversation;
  String _answer = '';
  bool _hasAnswer = false;
  List<SearchHit> _sources = const [];
  String _channel = 'retrieval';
  String? _channelNote;
  bool _loading = false;
  bool _stopped = false;
  RequestCancellation? _activeRequest;
  // 请求令牌：并发防抖。每次提交自增，早先 in-flight 请求完成后若令牌已过期
  // 则丢弃结果，保证「后提交者胜出」且 _loading 不被旧请求提前清掉（T18-1）。
  int _req = 0;

  @override
  void initState() {
    super.initState();
    widget.session?.addListener(_onSessionChanged);
  }

  @override
  void dispose() {
    widget.session?.removeListener(_onSessionChanged);
    _activeRequest?.cancel();
    _inputFocus.dispose();
    _controller.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  void _onSessionChanged() {
    if (!mounted) return;
    setState(() {});
  }

  Future<void> _ask() async {
    if (_loading) return;
    final q = _controller.text.trim();
    if (q.isEmpty) return;
    FocusScope.of(context).unfocus();
    final service = widget.session?.service ??
        (widget.db == null ? null : QaService(widget.db!));
    if (service == null) {
      setState(() {
        _answer = '数据库不可用，无法检索。请确认应用资源完整后重试。';
        _hasAnswer = false;
        _sources = const [];
      });
      return;
    }
    final id = ++_req;
    final request = _beginRequest();
    final synth = service.synthesizer;
    if (synth != null && synth.enabled) {
      _conversation ??= ConsultationSession(
        synthesize: (prompt, localPrompt, cancellation) async {
          final current = widget.session?.service?.synthesizer;
          return (current ?? synth).generateInstruction(
            prompt,
            localPrompt: localPrompt,
            cancellation: cancellation,
          );
        },
        retrieve: (query) => QaService(service.db).answer(query),
        answerKnowledge: (query, cancellation) =>
            (widget.session?.service ?? service)
                .answer(query, cancellation: cancellation),
      );
      _controller.clear();
      await _conversation!.send(q, cancellation: request);
      if (!mounted || id != _req) return;
      setState(() {
        _loading = false;
        _activeRequest = null;
        _channelNote = null;
      });
      _scrollToLatest();
      return;
    }
    if (_conversation != null) {
      setState(() {
        _loading = false;
        _activeRequest = null;
        _channelNote = '模型当前不可用，请恢复连接后继续，或开始新对话进行知识查询。';
      });
      return;
    }
    final r = await request
        .waitFor(service.answer(q, cancellation: request))
        .onError<RequestCancelled>((_, __) => const QaResult(hasAnswer: false));
    if (!mounted || id != _req) return;
    setState(() {
      _loading = false;
      _activeRequest = null;
      _answer = r.answer;
      _hasAnswer = r.hasAnswer;
      _sources = r.sources;
      _channel = r.channel;
      _channelNote = r.channelNote;
    });
    if (_scrollController.hasClients) {
      _scrollController.jumpTo(0);
    }
  }

  void _scrollToLatest() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _scrollController.hasClients) {
        _scrollController.jumpTo(_scrollController.position.maxScrollExtent);
      }
    });
  }

  Future<void> _confirm() async {
    if (_loading) return;
    final id = ++_req;
    final request = _beginRequest();
    await _conversation!
        .send('信息无误，请形成参考结果', confirmed: true, cancellation: request);
    if (mounted && id == _req) {
      setState(() {
        _loading = false;
        _activeRequest = null;
      });
      _scrollToLatest();
    }
  }

  RequestCancellation _beginRequest() {
    final request = RequestCancellation();
    setState(() {
      _activeRequest = request;
      _loading = true;
      _stopped = false;
    });
    return request;
  }

  void _stop() {
    _activeRequest?.cancel();
    setState(() {
      ++_req;
      _activeRequest = null;
      _loading = false;
      _stopped = true;
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(children: [
      const DisclaimerBanner(),
      if (_conversation != null)
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 20),
          child: Row(children: [
            Expanded(
              child: Text(
                switch (_conversation!.stage) {
                  ConsultationStage.collecting => '了解症状',
                  ConsultationStage.confirming => '请核对信息',
                  ConsultationStage.complete => '本轮已结束',
                },
                style: theme.textTheme.labelLarge,
              ),
            ),
            TextButton(
              onPressed: _loading
                  ? null
                  : () => setState(() {
                        _conversation = null;
                        _stopped = false;
                        _answer = '';
                        _hasAnswer = false;
                        _sources = const [];
                        _channelNote = null;
                        _controller.clear();
                        ++_req;
                      }),
              child: const Text('新对话'),
            ),
          ]),
        ),
      Expanded(
        child: SingleChildScrollView(
          controller: _scrollController,
          keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
          padding: const EdgeInsets.fromLTRB(20, 20, 20, 16),
          child: _buildBody(),
        ),
      ),
      if (_stopped)
        Semantics(
          liveRegion: true,
          child: Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Text('已停止', style: theme.textTheme.bodySmall),
          ),
        ),
      DecoratedBox(
        decoration: BoxDecoration(
          border: Border(top: BorderSide(color: theme.dividerColor)),
        ),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
          child: Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
            Expanded(
              child: TextField(
                controller: _controller,
                focusNode: _inputFocus,
                readOnly: _loading,
                maxLines: 3,
                minLines: 1,
                textInputAction: TextInputAction.send,
                onSubmitted: _loading ? null : (_) => _ask(),
                decoration: const InputDecoration(
                  labelText: '你的问题',
                  hintText: '输入经方问题或描述症状',
                ),
              ),
            ),
            const SizedBox(width: 8),
            ValueListenableBuilder(
              valueListenable: _controller,
              builder: (context, input, _) => FilledButton(
                onPressed: _loading
                    ? _stop
                    : input.text.trim().isEmpty
                        ? null
                        : _ask,
                child: Text(_loading ? '停止' : '问'),
              ),
            ),
          ]),
        ),
      ),
    ]);
  }

  Widget _buildBody() {
    final theme = Theme.of(context);
    final conversation = _conversation;
    if (conversation != null) {
      return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        for (final message in conversation.messages)
          if (message.user)
            Align(
              alignment: Alignment.centerRight,
              child: Container(
                margin: const EdgeInsets.only(left: 32, bottom: 16),
                padding:
                    const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                decoration: BoxDecoration(
                  color: theme.colorScheme.primaryContainer,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: SelectableText(
                  message.text,
                  style: theme.textTheme.bodyLarge?.copyWith(
                    color: theme.colorScheme.onPrimaryContainer,
                  ),
                ),
              ),
            )
          else
            Padding(
              padding: const EdgeInsets.only(bottom: 20),
              child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    _answerLabel(switch (message.channel) {
                      'cloud' => '云端模型',
                      'local' => '端侧模型',
                      _ => '助手',
                    }),
                    WarningCard(text: message.text),
                    _answerText(message.text),
                    if (message.note != null)
                      Text(message.note!, style: theme.textTheme.bodySmall),
                    if (message.sources.isNotEmpty)
                      SourceList(sources: message.sources),
                  ]),
            ),
        if (_channelNote != null)
          Text(_channelNote!, style: theme.textTheme.bodyMedium),
        if (_loading) _progress('正在处理这条消息…'),
        if (!_loading && conversation.stage == ConsultationStage.confirming)
          Align(
            alignment: Alignment.centerLeft,
            child: FilledButton(
              onPressed: _confirm,
              child: const Text('信息无误，形成参考结果'),
            ),
          ),
      ]);
    }

    if (_loading) return _progress('正在查阅知识库…');
    if (_answer.isEmpty) {
      return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text('查经方，读原文', style: theme.textTheme.headlineSmall),
        const SizedBox(height: 8),
        Text('可以直接输入方名、药名或条文，也可以从下面的问题开始。',
            style: theme.textTheme.bodyMedium
                ?.copyWith(color: theme.colorScheme.onSurfaceVariant)),
        const SizedBox(height: 20),
        for (final question in const [
          '小柴胡汤什么时候用？',
          '《神农本草经》怎么记载甘草？',
          '《伤寒论》第一条说了什么？',
        ]) ...[
          const Divider(height: 1),
          ListTile(
            contentPadding: EdgeInsets.zero,
            title: Text(question),
            trailing: const Icon(Icons.north_west, size: 18),
            onTap: () {
              _controller.value = TextEditingValue(
                text: question,
                selection: TextSelection.collapsed(offset: question.length),
              );
              _inputFocus.requestFocus();
            },
          ),
        ],
        const Divider(height: 1),
      ]);
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (_hasAnswer)
          _answerLabel(switch (_channel) {
            'cloud' => '云端模型',
            'local' => '端侧模型',
            _ => '知识库原文',
          }),
        if (_channelNote != null)
          Text(_channelNote!, style: theme.textTheme.bodySmall),
        WarningCard(text: _hasAnswer ? _answer : null),
        _answerText(_answer),
        SourceList(sources: _sources),
      ],
    );
  }

  Widget _progress(String label) => Semantics(
        liveRegion: true,
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(label),
          const SizedBox(height: 8),
          const LinearProgressIndicator(),
        ]),
      );

  Widget _answerLabel(String label) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Text(label,
          style: theme.textTheme.labelLarge
              ?.copyWith(color: theme.colorScheme.primary)),
    );
  }

  Widget _answerText(String text) => MarkdownBody(
        data: text,
        selectable: true,
        styleSheet: MarkdownStyleSheet.fromTheme(Theme.of(context)).copyWith(
          p: Theme.of(context).textTheme.bodyLarge,
        ),
      );
}
