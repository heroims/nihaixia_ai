import 'dart:async';

import 'package:flutter/material.dart';
import '../cloud/cloud_config.dart';
import '../llm/inference_settings.dart';
import '../llm/local_model_state.dart';
import '../llm/model_resolver.dart';

String? validateCloudUrl(String? url) {
  final trimmed = (url ?? '').trim();
  if (trimmed.isEmpty) return null;
  final uri = Uri.tryParse(trimmed);
  if (uri == null ||
      !(uri.isScheme('http') || uri.isScheme('https')) ||
      !uri.hasAuthority ||
      uri.host.isEmpty ||
      RegExp(r'\s').hasMatch(trimmed)) {
    return 'Base URL 必须以 http:// 或 https:// 开头';
  }
  return null;
}

class SettingsTab extends StatefulWidget {
  const SettingsTab({super.key});
  @override
  State<SettingsTab> createState() => _SettingsTabState();
}

class _SettingsTabState extends State<SettingsTab> {
  final _url = TextEditingController();
  final _key = TextEditingController();
  final _model = TextEditingController();
  String? _urlError;
  bool _saving = false;
  CloudConfig _cfg = const CloudConfig();
  InferenceMode _mode = InferenceMode.cloudFirst;

  @override
  void initState() {
    super.initState();
    unawaited(_loadSaved());
  }

  Future<void> _loadSaved() async {
    try {
      await InferenceSettings.instance.load();
      await LocalModelState.instance.refreshInstalled();
      final cfg = await CloudConfigStore.load();
      if (!mounted) return;
      setState(() {
        _cfg = cfg;
        _mode = InferenceSettings.instance.mode;
        _url.text = cfg.baseUrl;
        _key.text = cfg.apiKey;
        _model.text = cfg.defaultModel;
      });
    } catch (e) {
      debugPrint('settings load failed: $e');
    }
  }

  @override
  void dispose() {
    _url.dispose();
    _key.dispose();
    _model.dispose();
    super.dispose();
  }

  Future<void> _changeMode(InferenceMode mode) async {
    setState(() => _mode = mode);
    await InferenceSettings.instance.setMode(mode);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final secondary = theme.textTheme.bodyMedium?.copyWith(
      color: theme.colorScheme.onSurfaceVariant,
    );

    return ListView(
      padding: const EdgeInsets.fromLTRB(20, 20, 20, 24),
      keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
      children: [
        Text('推理模式', style: theme.textTheme.headlineSmall),
        const SizedBox(height: 8),
        RadioGroup<InferenceMode>(
          groupValue: _mode,
          onChanged: (mode) {
            if (mode != null) unawaited(_changeMode(mode));
          },
          child: Column(children: [
            for (final mode in InferenceMode.values)
              RadioListTile<InferenceMode>(
                contentPadding: EdgeInsets.zero,
                value: mode,
                title: Text(mode.label),
                subtitle: Text(_modeHint(mode), style: secondary),
              ),
          ]),
        ),
        const SizedBox(height: 8),
        ListenableBuilder(
          listenable: LocalModelState.instance,
          builder: (context, _) {
            final state = LocalModelState.instance;
            final status = switch (state.phase) {
              LocalModelPhase.checking => '检查中…',
              LocalModelPhase.notInstalled => '未安装',
              LocalModelPhase.installedNotLoaded => '已安装，未加载',
              LocalModelPhase.loading => '加载中…',
              LocalModelPhase.loaded => '已加载，可离线问答',
              LocalModelPhase.failed => '加载失败',
            };
            final detail =
                state.phase == LocalModelPhase.failed ? state.detail : null;
            return ListTile(
              contentPadding: EdgeInsets.zero,
              title: Text('端侧模型 · ${LlmModelResolver.modelDisplayName}'),
              subtitle: Text(detail == null ? status : '$status：$detail'),
            );
          },
        ),
        const Divider(height: 32),
        Text('云端连接', style: theme.textTheme.titleLarge),
        const SizedBox(height: 8),
        Text(
          _mode == InferenceMode.cloudFirst
              ? '填写兼容 OpenAI 的服务地址、密钥和模型名。'
              : '当前使用「${_mode.label}」。连接配置会保留，切换到「云端优先」后生效。',
          style: secondary,
        ),
        const SizedBox(height: 16),
        TextField(
          controller: _url,
          readOnly: _saving,
          keyboardType: TextInputType.url,
          textInputAction: TextInputAction.next,
          autocorrect: false,
          onChanged: (_) {
            if (_urlError != null) setState(() => _urlError = null);
          },
          decoration: InputDecoration(
            labelText: 'Base URL',
            hintText: 'https://api.example.com/v1',
            errorText: _urlError,
          ),
        ),
        const SizedBox(height: 12),
        TextField(
          controller: _key,
          readOnly: _saving,
          obscureText: true,
          textInputAction: TextInputAction.next,
          autocorrect: false,
          enableSuggestions: false,
          decoration: const InputDecoration(labelText: 'API Key'),
        ),
        const SizedBox(height: 12),
        TextField(
          controller: _model,
          readOnly: _saving,
          autocorrect: false,
          decoration: const InputDecoration(
              labelText: '模型名', hintText: cloudDefaultModel),
        ),
        const SizedBox(height: 8),
        Text('API Key 加密存储于本机', style: secondary),
        const SizedBox(height: 12),
        Align(
          alignment: Alignment.centerLeft,
          child: FilledButton(
            onPressed: _saving ? null : _save,
            child: Text(_saving ? '正在保存…' : '保存连接'),
          ),
        ),
        const Divider(height: 32),
        Text('关于', style: theme.textTheme.titleMedium),
        const SizedBox(height: 8),
        Text('知识库：nihaixia（MulanPSL-2.0）\n仅用于中医学习与研究', style: secondary),
      ],
    );
  }

  static String _modeHint(InferenceMode m) => switch (m) {
        InferenceMode.retrievalOnly => '直接查阅知识库原文。',
        InferenceMode.localLlm => '在设备上归纳回答，可离线使用。',
        InferenceMode.cloudFirst => '优先使用云端，失败后转为端侧模型或原文检索。',
      };

  Future<void> _save() async {
    final error = validateCloudUrl(_url.text);
    if (error != null) {
      setState(() => _urlError = error);
      return;
    }
    final model = _model.text.trim();
    final next = CloudConfig(
      baseUrl: _url.text.trim(),
      apiKey: _key.text.trim(),
      defaultModel: model.isEmpty ? cloudDefaultModel : model,
      enabled: _cfg.enabled,
    );
    FocusScope.of(context).unfocus();
    setState(() => _saving = true);
    var feedback = '连接已保存';
    try {
      await CloudConfigStore.save(next);
      _cfg = next;
    } catch (_) {
      feedback = '连接配置保存失败，请重试。';
    }
    if (!mounted) return;
    setState(() => _saving = false);
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(feedback)));
  }
}
