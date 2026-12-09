import 'package:flutter/material.dart';
import 'package:flutter_markdown/flutter_markdown.dart';
import 'package:nihaixia_app/core/models.dart';

class SourceList extends StatelessWidget {
  final List<SearchHit> sources;
  const SourceList({super.key, required this.sources});

  @override
  Widget build(BuildContext context) {
    if (sources.isEmpty) return const SizedBox.shrink();
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Divider(height: 24),
        Text('参考出处', style: theme.textTheme.titleSmall),
        for (final source in sources.take(5))
          ListTile(
            contentPadding: EdgeInsets.zero,
            title:
                Text(source.heading.isEmpty ? source.source : source.heading),
            subtitle: source.heading.isEmpty ? null : Text(source.source),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => _openExcerpt(context, source),
          ),
      ],
    );
  }

  void _openExcerpt(BuildContext context, SearchHit source) {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (context) => FractionallySizedBox(
        heightFactor: 0.8,
        child: SafeArea(
          top: false,
          child: ListView(
            padding: const EdgeInsets.fromLTRB(24, 0, 24, 24),
            children: [
              Text(source.source,
                  style: Theme.of(context).textTheme.labelLarge),
              if (source.heading.isNotEmpty) ...[
                const SizedBox(height: 8),
                Text(source.heading,
                    style: Theme.of(context).textTheme.headlineSmall),
              ],
              const Divider(height: 32),
              MarkdownBody(data: source.text, selectable: true),
            ],
          ),
        ),
      ),
    );
  }
}
