import 'dart:async';

import 'package:flutter/foundation.dart';

abstract interface class PromptAdapter {
  bool supports(Uri uri);
  Future<String> runPrompt(String tabId, String prompt);
  Future<bool> isContextLimitReached(String tabId);
  Future<void> startNewSession(String tabId, {required String handoffNotes});
}

enum TaskStatus { queued, running, completed, failed }

class AutomationTask {
  AutomationTask({required this.id, required this.tabId, required this.prompt});
  final String id;
  final String tabId;
  final String prompt;
  final DateTime createdAt = DateTime.now();
  TaskStatus status = TaskStatus.queued;
  String? response;
  String? error;
  int attempts = 0;
}

/// FIFO per tab, while allowing independent tabs to make progress in parallel.
class PromptQueue extends ChangeNotifier {
  PromptQueue({
    required this.adapterForTab,
    required this.uriForTab,
    this.beforePrompt,
  });
  final PromptAdapter? Function(String tabId) adapterForTab;
  final Uri? Function(String tabId) uriForTab;
  final Future<void> Function(String tabId)? beforePrompt;
  final List<AutomationTask> _tasks = [];
  final Map<String, Future<void>> _tails = {};
  final Map<String, int> _taskCounters = {};
  bool _disposed = false;

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  List<AutomationTask> get tasks => List.unmodifiable(_tasks);
  bool get isBusy => _tails.isNotEmpty;

  AutomationTask enqueue(String tabId, String prompt) {
    final trimmed = prompt.trim();
    if (trimmed.isEmpty) {
      throw ArgumentError.value(prompt, 'prompt', 'Cannot be empty');
    }
    final counter = (_taskCounters[tabId] ?? 0) + 1;
    _taskCounters[tabId] = counter;
    final task = AutomationTask(
      id: '$tabId-task-$counter',
      tabId: tabId,
      prompt: trimmed,
    );
    _tasks.add(task);
    _notify();
    final previous = _tails[tabId] ?? Future<void>.value();
    final run = previous.then((_) => _execute(task));
    _tails[tabId] = run;
    unawaited(
      run.then((_) {
        if (identical(_tails[tabId], run)) _tails.remove(tabId);
        _notify();
      }),
    );
    return task;
  }

  Future<void> waitForIdle(String tabId) async {
    await (_tails[tabId] ?? Future<void>.value());
  }

  Future<void> _execute(AutomationTask task) async {
    task.status = TaskStatus.running;
    _notify();
    try {
      final uri = uriForTab(task.tabId);
      if (uri == null) throw StateError('The browser tab no longer exists.');
      final adapter = adapterForTab(task.tabId);
      if (adapter == null || !adapter.supports(uri)) {
        throw UnsupportedError(
          'No automation adapter is configured for ${uri.host}.',
        );
      }
      await beforePrompt?.call(task.tabId);
      final currentUri = uriForTab(task.tabId);
      if (currentUri == null || currentUri.host != uri.host) {
        throw StateError(
          'The browser tab navigated away before this instruction could be sent.',
        );
      }
      for (var attempt = 0; attempt < 2; attempt++) {
        task.attempts = attempt + 1;
        if (await adapter.isContextLimitReached(task.tabId)) {
          await adapter.startNewSession(
            task.tabId,
            handoffNotes: _buildHandoffNotes(task.tabId),
          );
        }
        try {
          task.response = await adapter.runPrompt(task.tabId, task.prompt);
          task.status = TaskStatus.completed;
          _notify();
          return;
        } on ContextLimitReachedException {
          if (attempt == 1) rethrow;
          await adapter.startNewSession(
            task.tabId,
            handoffNotes: _buildHandoffNotes(task.tabId),
          );
        }
      }
      throw StateError(
        'The prompt could not be completed after session rollover.',
      );
    } catch (error) {
      task.error = error.toString();
      task.status = TaskStatus.failed;
    } finally {
      _notify();
    }
  }

  String _buildHandoffNotes(String tabId) {
    final completed = _tasks
        .where(
          (task) => task.tabId == tabId && task.status == TaskStatus.completed,
        )
        .toList()
        .reversed
        .take(8)
        .toList()
        .reversed;
    final notes = completed
        .map(
          (task) =>
              'Instruction: ${task.prompt}\nCompleted response: ${task.response ?? ''}',
        )
        .join('\n\n');
    const maxCharacters = 6000;
    if (notes.length <= maxCharacters) return notes;
    return '[Earlier task history omitted]\n${notes.substring(notes.length - maxCharacters)}';
  }
}

class ContextLimitReachedException implements Exception {
  const ContextLimitReachedException([
    this.message = 'The website reported that its context limit was reached.',
  ]);
  final String message;
  @override
  String toString() => message;
}
