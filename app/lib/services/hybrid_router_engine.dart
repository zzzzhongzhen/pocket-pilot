import 'dart:async';
import 'dart:collection';

import '../models/chat_event.dart';
import '../storage/local_memory_store.dart';
import '../storage/local_notes_store.dart';
import 'chat_engine.dart';
import 'hybrid_router.dart';
import 'offline_hybrid_rag.dart';

/// M3 · 端云智能协同代理引擎：实现同一套 [ChatEngine] 接口，对上层完全透明。
class HybridRouterEngine implements ChatEngine {
  HybridRouterEngine({
    required this.router,
    required this.ragService,
    required this.cloudEngine,
    required this.localEngine,
    required this.notesRepository,
    required this.memoryRepository,
    required this.localModelReadyResolver,
    this.isOfflineResolver,
  });

  final HybridRouter router;
  final OfflineHybridRagService ragService;
  final ChatEngine cloudEngine;
  final ChatEngine localEngine;
  final LocalNotesRepository notesRepository;
  final LocalMemoryRepository memoryRepository;
  final bool Function() localModelReadyResolver;
  final bool Function()? isOfflineResolver;

  @override
  ChatStreamHandle sendMessage({
    required String userId,
    required String threadId,
    required String message,
    List<String> memoryContext = const [],
  }) {
    final decision = router.route(
      message,
      isOffline: isOfflineResolver?.call() ?? false,
      localModelReady: localModelReadyResolver(),
    );
    final useLocal = decision.target == RouteTarget.local;

    final controller = StreamController<SseEvent>();
    final recalledCompleter = Completer<List<String>>();
    Completer<void>? activeCompleter;
    StreamSubscription<SseEvent>? sub;
    ChatStreamHandle? innerHandle;
    var isCancelled = false;

    void completeRecalled(List<String> items) {
      if (!recalledCompleter.isCompleted) {
        recalledCompleter.complete(items);
      }
    }

    Future<void> cancel() async {
      if (isCancelled) return;
      isCancelled = true;
      completeRecalled(const []);
      await sub?.cancel();
      sub = null;
      await innerHandle?.cancel();
      innerHandle = null;
      // 显式完成 completer，防止 run() 协程永久悬空泄漏
      if (activeCompleter != null && !activeCompleter!.isCompleted) {
        activeCompleter!.complete();
      }
      if (!controller.isClosed) {
        await controller.close();
      }
    }

    Future<void> run() async {
      final recalledSet = LinkedHashSet<String>.from(memoryContext);
      try {
        final memories = await memoryRepository.listMemories(
          includePrivate: useLocal,
        );
        final corpus = <RagDocument>[
          for (final m in memories) RagDocument.fromMemory(m),
        ];
        if (useLocal) {
          final notes = await notesRepository.listNotes();
          for (final n in notes) {
            corpus.add(RagDocument.fromNote(n));
          }
        }
        final hits = ragService.search(
          query: message,
          corpus: corpus,
          topK: 3,
          includePrivate: useLocal,
        );
        for (final hit in hits) {
          recalledSet.add(hit.document.content);
        }
      } catch (_) {
        // 本地检索异常不阻断主对话流程
      }

      final recalledList = recalledSet.toList(growable: false);
      completeRecalled(recalledList);

      if (isCancelled || controller.isClosed) return;

      final delegate = useLocal ? localEngine : cloudEngine;
      innerHandle = delegate.sendMessage(
        userId: userId,
        threadId: threadId,
        message: message,
        memoryContext: recalledList,
      );

      final completer = Completer<void>();
      activeCompleter = completer;
      sub = innerHandle!.stream.listen(
        (ev) {
          if (!isCancelled && !controller.isClosed) {
            controller.add(ev);
          }
        },
        onError: (Object error, StackTrace stackTrace) {
          if (!isCancelled && !controller.isClosed) {
            controller.addError(error, stackTrace);
          }
          if (!completer.isCompleted) completer.complete();
        },
        onDone: () {
          if (!completer.isCompleted) completer.complete();
        },
      );
      await completer.future;
      await sub?.cancel();
      sub = null;
      if (!controller.isClosed) {
        await controller.close();
      }
    }

    unawaited(run());
    return ChatStreamHandle(
      stream: controller.stream,
      cancel: cancel,
      routeDecision: decision,
      recalledMemoriesFuture: recalledCompleter.future,
    );
  }
}
