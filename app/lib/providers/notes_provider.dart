import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../models/private_note.dart';
import '../storage/local_notes_store.dart';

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
  @override
  NotesState build() {
    unawaited(loadNotes());
    return const NotesState(isLoading: true);
  }

  Future<void> loadNotes({String? query}) async {
    final nextQuery = query ?? state.searchQuery;
    state = state.copyWith(searchQuery: nextQuery, isLoading: true);
    try {
      final list = await ref
          .read(notesRepositoryProvider)
          .listNotes(query: nextQuery);
      state = state.copyWith(notes: list, isLoading: false);
    } catch (_) {
      state = state.copyWith(isLoading: false);
    }
  }

  Future<void> addNote({
    required String content,
    List<String> tags = const [],
  }) async {
    final trimmed = content.trim();
    if (trimmed.isEmpty) return;
    await ref.read(notesRepositoryProvider).addNote(content: trimmed, tags: tags);
    await loadNotes();
  }

  Future<void> deleteNote(int id) async {
    await ref.read(notesRepositoryProvider).deleteNote(id);
    await loadNotes();
  }
}

final notesProvider = NotifierProvider<NotesNotifier, NotesState>(
  NotesNotifier.new,
);
