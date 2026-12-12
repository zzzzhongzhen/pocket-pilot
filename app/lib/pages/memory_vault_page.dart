import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../models/shot_memory.dart';
import 'notes_page.dart';
import 'shots_vault_page.dart';

/// M10a · Tab 2「记忆库」（统一聚合：截图记忆 + 私人备忘与长期偏好）。
class MemoryVaultPage extends ConsumerStatefulWidget {
  const MemoryVaultPage({
    super.key,
    this.onAskAssistantWithShot,
  });

  final ValueChanged<ShotMemory>? onAskAssistantWithShot;

  @override
  ConsumerState<MemoryVaultPage> createState() => _MemoryVaultPageState();
}

class _MemoryVaultPageState extends ConsumerState<MemoryVaultPage> {
  int _segment = 0;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;

    return Scaffold(
      backgroundColor: scheme.surface,
      body: SafeArea(
        bottom: false,
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
              child: SegmentedButton<int>(
                segments: const [
                  ButtonSegment<int>(
                    value: 0,
                    icon: Icon(Icons.collections_bookmark_outlined, size: 17),
                    label: Text('截图记忆'),
                  ),
                  ButtonSegment<int>(
                    value: 1,
                    icon: Icon(Icons.lock_outline_rounded, size: 17),
                    label: Text('备忘与偏好'),
                  ),
                ],
                selected: {_segment},
                onSelectionChanged: (s) => setState(() => _segment = s.first),
              ),
            ),
            Expanded(
              child: _segment == 0
                  ? ShotsVaultPage(
                      onAskAssistantWithShot: widget.onAskAssistantWithShot,
                    )
                  : const NotesPage(initialTabIndex: 1),
            ),
          ],
        ),
      ),
    );
  }
}
