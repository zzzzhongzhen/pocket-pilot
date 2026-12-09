import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../providers/chat_provider.dart';
import 'home_chat_page.dart';
import 'ledger_page.dart';
import 'shots_vault_page.dart';

/// M9c · Google App 极简纯白 3 Tab 主外壳（助手 / 截忆 / 账本）。
class MainShellPage extends ConsumerStatefulWidget {
  const MainShellPage({super.key, this.initialIndex = 0});

  final int initialIndex;

  @override
  ConsumerState<MainShellPage> createState() => _MainShellPageState();
}

class _MainShellPageState extends ConsumerState<MainShellPage> {
  late int _currentIndex;

  @override
  void initState() {
    super.initState();
    _currentIndex = widget.initialIndex.clamp(0, 2);
  }

  void _switchToTab(int index) {
    setState(() => _currentIndex = index.clamp(0, 2));
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;

    return Scaffold(
      backgroundColor: scheme.surface,
      body: IndexedStack(
        index: _currentIndex,
        children: [
          HomeChatPage(onSwitchTab: _switchToTab),
          ShotsVaultPage(
            onAskAssistantWithShot: (shot) {
              _switchToTab(0);
              ref.read(chatProvider.notifier).sendMessage(
                '结合我现在的资金状况和截忆「${shot.summary}」，帮我评估消费与出行建议',
              );
            },
          ),
          const LedgerPage(),
        ],
      ),
      bottomNavigationBar: Container(
        decoration: BoxDecoration(
          color: scheme.surface,
          border: Border(top: BorderSide(color: scheme.outlineVariant)),
        ),
        child: NavigationBar(
          selectedIndex: _currentIndex,
          backgroundColor: scheme.surface,
          surfaceTintColor: Colors.transparent,
          indicatorColor: scheme.primaryContainer,
          onDestinationSelected: _switchToTab,
          destinations: const [
            NavigationDestination(
              icon: Icon(Icons.chat_bubble_outline_rounded),
              selectedIcon: Icon(Icons.chat_bubble_rounded),
              label: '助手',
            ),
            NavigationDestination(
              icon: Icon(Icons.collections_bookmark_outlined),
              selectedIcon: Icon(Icons.collections_bookmark_rounded),
              label: '截忆',
            ),
            NavigationDestination(
              icon: Icon(Icons.account_balance_wallet_outlined),
              selectedIcon: Icon(Icons.account_balance_wallet_rounded),
              label: '账本',
            ),
          ],
        ),
      ),
    );
  }
}
