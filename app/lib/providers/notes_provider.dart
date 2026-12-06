import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../models/local_model_info.dart';
import '../models/private_note.dart';
import '../services/offline_hybrid_rag.dart';
import '../storage/local_notes_store.dart';
import 'settings_provider.dart';

final notesRepositoryProvider = Provider<LocalNotesRepository>(
  (ref) => SqfliteLocalNotesStore(),
);

class NotesState {
  const NotesState({
    this.notes = const [],
    this.searchQuery = '',
    this.isLoading = false,
  });

  final List<PrivateNote> notes;
  final String searchQuery;
  final bool isLoading;

  NotesState copyWith({
    List<PrivateNote>? notes,
    String? searchQuery,
    bool? isLoading,
  }) {
    return NotesState(
      notes: notes ?? this.notes,
      searchQuery: searchQuery ?? this.searchQuery,
      isLoading: isLoading ?? this.isLoading,
    );
  }
}

class NotesNotifier extends Notifier<NotesState> {
  int _loadSeq = 0;

  @override
  NotesState build() {
    Future<void>.microtask(loadNotes);
    return const NotesState(isLoading: true);
  }

  Future<void> loadNotes({String? query}) async {
    final nextQuery = query ?? state.searchQuery;
    final seq = ++_loadSeq;
    state = state.copyWith(searchQuery: nextQuery, isLoading: true);
    try {
      final list = await ref
          .read(notesRepositoryProvider)
          .listNotes(query: nextQuery);
      if (seq != _loadSeq) return; // 丢弃过期慢查询结果
      state = state.copyWith(notes: list, isLoading: false);
    } catch (_) {
      if (seq != _loadSeq) return;
      state = state.copyWith(isLoading: false);
    }
  }

  Future<void> addNote({
    required String content,
    List<String> tags = const [],
  }) async {
    final trimmed = content.trim();
    if (trimmed.isEmpty) return;
    final repo = ref.read(notesRepositoryProvider);
    final saved = await repo.addNote(content: trimmed, tags: tags);
    await loadNotes();
    _scheduleNoteEmbedding(saved, repo);
  }

  void _scheduleNoteEmbedding(PrivateNote note, LocalNotesRepository repo) {
    final embModel = ref.read(settingsProvider).embeddingModel;
    if (embModel == null ||
        embModel.status != ModelDownloadStatus.ready ||
        embModel.localPath == null) {
      return;
    }
    final bridge = ref.read(localLlmBridgeProvider);
    final indexText = RagDocument.fromNote(note).indexableText;
    unawaited(() async {
      try {
        await bridge.loadEmbeddingModel(
          modelPath: embModel.localPath!,
          nCtx: embModel.spec.nCtx,
        );
        final vec = await bridge.embedText(indexText);
        if (vec != null && vec.isNotEmpty) {
          await repo.updateEmbedding(note.id, vec, embModel.spec.id);
        }
      } catch (_) {
        // 写入期向量预计算失败静默忽略，检索时会自动懒补算或降级
      }
    }());
  }

  Future<void> deleteNote(int id) async {
    await ref.read(notesRepositoryProvider).deleteNote(id);
    await loadNotes();
  }
}

final notesProvider = NotifierProvider<NotesNotifier, NotesState>(
  NotesNotifier.new,
);
