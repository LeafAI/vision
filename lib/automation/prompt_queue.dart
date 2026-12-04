import 'dart:async';

import 'package:flutter/foundation.dart';

abstract interface class PromptAdapter {
  bool supports(Uri uri);
  Future<String> runPrompt(String tabId, String prompt);
  Future<bool> isContextLimitReached(String tabId);
  Future<void> startNewSession(String tabId, {required String handoffNotes});
}

enum TaskStatus { queued, running, completed, failed, interrupted }

class AutomationTask {
  AutomationTask({
    required this.id,
    required this.tabId,
    required this.prompt,
    DateTime? createdAt,
  }) : createdAt = createdAt ?? DateTime.now();

  final String id;
  final String tabId;
  final String prompt;
  final DateTime createdAt;
  TaskStatus status = TaskStatus.queued;
  String? response;
  String? error;
  int attempts = 0;

  Map<String, dynamic> toJson() => {
    'id': id,
    'tabId': tabId,
    'prompt': prompt,
    'createdAt': createdAt.toIso8601String(),
    'status': status.name,
    'response': response,
    'error': error,
    'attempts': attempts,
  };

  factory AutomationTask.fromJson(Map<String, dynamic> json) {
    final id = json['id'];
    final tabId = json['tabId'];
    final prompt = json['prompt'];
    final createdAt = DateTime.tryParse(json['createdAt'] as String? ?? '');
    final statusName = json['status'];
    if (id is! String ||
        tabId is! String ||
        prompt is! String ||
        prompt.trim().isEmpty ||
        createdAt == null ||
        !RegExp(r'^tab-[0-9]+-task-[0-9]+$').hasMatch(id) ||
        !RegExp(r'^tab-[0-9]+$').hasMatch(tabId) ||
        !id.startsWith('$tabId-task-')) {
      throw const FormatException('Invalid persisted instruction task.');
    }
    final task = AutomationTask(
      id: id,
      tabId: tabId,
      prompt: prompt,
      createdAt: createdAt,
    );
    final status = TaskStatus.values.where((value) => value.name == statusName);
    task.status = status.isEmpty ? TaskStatus.queued : status.first;
    task.response = json['response'] as String?;
    task.error = json['error'] as String?;
    task.attempts = (json['attempts'] as num?)?.toInt() ?? 0;

    // Older macOS builds could submit the prompt, then fail while converting
    // WKWebView's JavaScript Number (bridged as double) to int. Preserve these
    // tasks as interrupted so the user checks the conversation before retrying.
    if (task.status == TaskStatus.failed &&
        task.response == null &&
        task.error?.contains(
              "type 'double' is not a subtype of type 'int?' in type cast",
            ) ==
            true) {
      task.status = TaskStatus.interrupted;
      task.error =
          'This prompt may already have been sent, but Vision could not read the response. Check the DeepSeek conversation before retrying to avoid a duplicate.';
    }
    return task;
  }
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
  final Set<String> _scheduledTaskIds = {};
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

  /// Rehydrates tasks without running them. A task that was in flight when
  /// the process stopped is marked interrupted and requires an explicit retry.
  void restoreTasks(Iterable<AutomationTask> restoredTasks) {
    for (final task in restoredTasks) {
      if (_tasks.any((existing) => existing.id == task.id)) continue;
      if (task.status == TaskStatus.running) {
        task.status = TaskStatus.interrupted;
        task.error =
            'The app closed before this instruction finished. Retry to submit it again.';
      }
      _tasks.add(task);
      final taskId = RegExp(
        '^${RegExp.escape(task.tabId)}-task-([0-9]+)\$',
      ).firstMatch(task.id);
      final counter = int.tryParse(taskId?.group(1) ?? '') ?? 0;
      if (counter > (_taskCounters[task.tabId] ?? 0)) {
        _taskCounters[task.tabId] = counter;
      }
    }
    _notify();
  }

  bool hasPausedTasksForTab(String tabId) => _tasks.any(
    (task) =>
        task.tabId == tabId &&
        !_scheduledTaskIds.contains(task.id) &&
        (task.status == TaskStatus.queued ||
            task.status == TaskStatus.interrupted),
  );

  int pausedTaskCountForTab(String tabId) => _tasks
      .where(
        (task) =>
            task.tabId == tabId &&
            !_scheduledTaskIds.contains(task.id) &&
            (task.status == TaskStatus.queued ||
                task.status == TaskStatus.interrupted),
      )
      .length;

  /// Resumes restored queued tasks in their original order for one tab.
  void resumePending(String tabId) {
    for (final task in _tasks.where((task) => task.tabId == tabId)) {
      if (task.status != TaskStatus.queued &&
          task.status != TaskStatus.interrupted) {
        continue;
      }
      if (task.status == TaskStatus.interrupted) task.error = null;
      task.status = TaskStatus.queued;
      _schedule(task);
    }
    _notify();
  }

  /// Explicitly retries a failed or interrupted instruction.
  bool retry(String taskId) {
    AutomationTask? task;
    for (final candidate in _tasks) {
      if (candidate.id == taskId) {
        task = candidate;
        break;
      }
    }
    if (task == null ||
        (task.status != TaskStatus.failed &&
            task.status != TaskStatus.interrupted)) {
      return false;
    }
    task.status = TaskStatus.queued;
    task.error = null;
    task.response = null;
    _schedule(task);
    _notify();
    return true;
  }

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
    _schedule(task);
    return task;
  }

  void _schedule(AutomationTask task) {
    if (!_scheduledTaskIds.add(task.id)) return;
    final previous = _tails[task.tabId] ?? Future<void>.value();
    final run = previous.then((_) => _execute(task));
    _tails[task.tabId] = run;
    unawaited(
      run.then((_) {
        _scheduledTaskIds.remove(task.id);
        if (identical(_tails[task.tabId], run)) _tails.remove(task.tabId);
        _notify();
      }),
    );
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
