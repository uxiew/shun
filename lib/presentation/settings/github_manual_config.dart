import 'package:flutter/material.dart';
import 'package:prism_ui/prism_ui.dart' as prism;

import '../ui/components.dart';
import '../ui/form_gap.dart';

class GitHubManualConfig extends StatefulWidget {
  const GitHubManualConfig({
    super.key,
    required this.resourceId,
    required this.secret,
    required this.onSecretChanged,
  });

  final TextEditingController resourceId;
  final TextEditingController secret;
  final ValueChanged<String> onSecretChanged;

  @override
  State<GitHubManualConfig> createState() => _GitHubManualConfigState();
}

class _GitHubManualConfigState extends State<GitHubManualConfig> {
  var _expanded = false;

  @override
  Widget build(BuildContext context) => Material(
        type: MaterialType.transparency,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            ShunListRow(
              allowGroupCard: false,
              title: '高级 / 手动配置',
              subtitle: '仅用于迁移或登录故障排查',
              expanded: _expanded,
              trailing: Icon(_expanded ? Icons.expand_less : Icons.expand_more),
              onTap: () => setState(() => _expanded = !_expanded),
            ),
            AnimatedSwitcher(
              duration: MediaQuery.disableAnimationsOf(context)
                  ? Duration.zero
                  : prism.UnfoldEntryTransition.duration,
              transitionBuilder: (child, animation) => SizeTransition(
                sizeFactor: animation,
                child: ClipRect(
                  child: prism.UnfoldEntryTransition(
                    animation: animation,
                    index: 0,
                    visibleCount: 1,
                    child: child,
                  ),
                ),
              ),
              child: !_expanded
                  ? null
                  : Padding(
                      padding: const EdgeInsets.fromLTRB(16, 18, 16, 16),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          ShunTextField(
                            key: const ValueKey('github-manual-resource-id'),
                            controller: widget.resourceId,
                            label: 'Gist ID（通常自动识别）',
                          ),
                          const FormGap(),
                          ShunSecretField(
                            key: const ValueKey('github-manual-secret'),
                            controller: widget.secret,
                            label: 'GitHub Token（备用）',
                            onChanged: widget.onSecretChanged,
                          ),
                        ],
                      ),
                    ),
            ),
          ],
        ),
      );
}
