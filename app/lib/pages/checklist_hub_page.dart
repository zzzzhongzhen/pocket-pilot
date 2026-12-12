import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import 'ledger_page.dart';
import 'notes_page.dart';

/// M10a · Tab 3「清单」（统一聚合：隐私账本 · 系统日程 · 提醒事项）。
class ChecklistHubPage extends ConsumerStatefulWidget {
  const ChecklistHubPage({super.key, this.initialSegment = 0});

  final int initialSegment;

  @override
  ConsumerState<ChecklistHubPage> createState() => _ChecklistHubPageState();
}

class _ChecklistHubPageState extends ConsumerState<ChecklistHubPage> {
  late int _segment;

  @override
  void initState() {
    super.initState();
    _segment = widget.initialSegment.clamp(0, 1);
  }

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
                    icon: Icon(Icons.account_balance_wallet_outlined, size: 17),
                    label: Text('账本'),
                  ),
                  ButtonSegment<int>(
                    value: 1,
                    icon: Icon(Icons.event_note_outlined, size: 17),
                    label: Text('日程与提醒'),
                  ),
                ],
                selected: {_segment},
                onSelectionChanged: (s) => setState(() => _segment = s.first),
              ),
            ),
            Expanded(
              child: _segment == 0
                  ? const LedgerPage()
                  : const NotesPage(initialTabIndex: 0),
            ),
          ],
        ),
      ),
    );
  }
}
