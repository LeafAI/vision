import 'dart:async';

import 'package:flutter/foundation.dart';

abstract interface class PromptAdapter {
  bool supports(Uri uri);
  Future<String> runPrompt(String tabId, String prompt);
  Future<bool> isContextLimitReached(String tabId);
  Future<void> startNewSession(String tabId, {required String handoffNotes});
}

enum TaskStatus {
  queued,
  running,
  completed,
  failed,
  interrupted,
  review,
  stopped,
}

enum TaskMode { single, loop }

class AutomationTask {
  AutomationTask({
    required this.id,
    required this.tabId,
    required this.prompt,
    DateTime? createdAt,
    this.mode = TaskMode.single,
    this.acceptanceCriteria = '',
    this.maxIterations = 5,
  }) : createdAt = createdAt ?? DateTime.now();

  final String id;
  final String tabId;
  final String prompt;
  final DateTime createdAt;
  final TaskMode mode;
  final String acceptanceCriteria;
  final int maxIterations;
  int iteration = 0;
  final List<String> iterationResponses = [];
  TaskStatus status = TaskStatus.queued;
  String? response;
  String? error;
  int attempts = 0;
  bool stopRequested = false;

  Map<String, dynamic> toJson() => {
    'id': id,
    'tabId': tabId,
    'prompt': prompt,
    'createdAt': createdAt.toIso8601String(),
    'status': status.name,
    'response': response,
    'error': error,
    'attempts': attempts,
    'mode': mode.name,
    'acceptanceCriteria': acceptanceCriteria,
    'maxIterations': maxIterations,
    'iteration': iteration,
    'iterationResponses': iterationResponses,
    'stopRequested': stopRequested,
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
      mode: TaskMode.values.firstWhere(
        (value) => value.name == json['mode'],
        orElse: () => TaskMode.single,
      ),
      acceptanceCriteria: json['acceptanceCriteria'] as String? ?? '',
      maxIterations: ((json['maxIterations'] as num?)?.toInt() ?? 5).clamp(
        1,
        20,
      ),
    );
    final status = TaskStatus.values.where((value) => value.name == statusName);
    task.status = status.isEmpty ? TaskStatus.queued : status.first;
    task.response = json['response'] as String?;
    task.error = json['error'] as String?;
    task.attempts = (json['attempts'] as num?)?.toInt() ?? 0;
    task.stopRequested = json['stopRequested'] == true;
    task.iteration = ((json['iteration'] as num?)?.toInt() ?? 0).clamp(
      0,
      task.maxIterations,
    );
    final savedResponses = json['iterationResponses'];
    if (savedResponses is List) {
      task.iterationResponses.addAll(
        savedResponses.whereType<String>().take(20),
      );
    }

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
        task.stopRequested = false;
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
            task.status != TaskStatus.interrupted &&
            task.status != TaskStatus.review &&
            task.status != TaskStatus.stopped)) {
      return false;
    }
    task.status = TaskStatus.queued;
    task.stopRequested = false;
    task.error = null;
    task.response = null;
    if (task.mode == TaskMode.loop && task.iteration >= task.maxIterations) {
      task.iteration = 0;
      task.iterationResponses.clear();
    }
    _schedule(task);
    _notify();
    return true;
  }

  /// Stops a queued task immediately or asks an active task to stop after
  /// its current website response has returned. A submitted prompt cannot be
  /// recalled from the website.
  bool stop(String taskId) {
    AutomationTask? task;
    for (final candidate in _tasks) {
      if (candidate.id == taskId) {
        task = candidate;
        break;
      }
    }
    if (task == null ||
        (task.status != TaskStatus.queued &&
            task.status != TaskStatus.running) ||
        task.stopRequested) {
      return false;
    }
    task.stopRequested = true;
    if (task.status == TaskStatus.queued) {
      task.status = TaskStatus.stopped;
      task.error = 'Stopped before this instruction was submitted.';
    }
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

  /// Enqueues a bounded plan/act/review loop. Each iteration is a separate
  /// DeepSeek turn; the model must emit the completion marker only when the
  /// supplied acceptance criteria are satisfied.
  AutomationTask enqueueLoop(
    String tabId,
    String goal, {
    required String acceptanceCriteria,
    int maxIterations = 5,
  }) {
    final trimmedGoal = goal.trim();
    final trimmedCriteria = acceptanceCriteria.trim();
    if (trimmedGoal.isEmpty) {
      throw ArgumentError.value(goal, 'goal', 'Cannot be empty');
    }
    if (trimmedCriteria.isEmpty) {
      throw ArgumentError.value(
        acceptanceCriteria,
        'acceptanceCriteria',
        'Cannot be empty',
      );
    }
    if (maxIterations < 1 || maxIterations > 20) {
      throw RangeError.range(maxIterations, 1, 20, 'maxIterations');
    }
    final counter = (_taskCounters[tabId] ?? 0) + 1;
    _taskCounters[tabId] = counter;
    final task = AutomationTask(
      id: '$tabId-task-$counter',
      tabId: tabId,
      prompt: trimmedGoal,
      mode: TaskMode.loop,
      acceptanceCriteria: trimmedCriteria,
      maxIterations: maxIterations,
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
    late final Future<void> tracked;
    tracked = run.whenComplete(() {
      _scheduledTaskIds.remove(task.id);
      if (identical(_tails[task.tabId], tracked)) _tails.remove(task.tabId);
      _notify();
    });
    _tails[task.tabId] = tracked;
  }

  Future<void> waitForIdle(String tabId) async {
    await (_tails[tabId] ?? Future<void>.value());
  }

  Future<void> _execute(AutomationTask task) async {
    if (task.stopRequested || task.status == TaskStatus.stopped) return;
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
      if (task.stopRequested) {
        _markStopped(task);
        return;
      }
      final currentUri = uriForTab(task.tabId);
      if (currentUri == null || currentUri.host != uri.host) {
        throw StateError(
          'The browser tab navigated away before this instruction could be sent.',
        );
      }
      for (var attempt = 0; attempt < 2; attempt++) {
        task.attempts = attempt + 1;
        final contextLimitReached = await adapter.isContextLimitReached(
          task.tabId,
        );
        if (task.stopRequested) {
          _markStopped(task);
          return;
        }
        if (contextLimitReached) {
          await adapter.startNewSession(
            task.tabId,
            handoffNotes: _buildHandoffNotes(task.tabId),
          );
        }
        if (task.stopRequested) {
          _markStopped(task);
          return;
        }
        try {
          if (task.mode == TaskMode.loop) {
            await _executeLoopIteration(adapter, task);
          } else {
            task.response = await adapter.runPrompt(task.tabId, task.prompt);
            if (task.stopRequested) {
              _markStopped(task);
            } else {
              task.status = TaskStatus.completed;
              task.stopRequested = false;
            }
          }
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
      if (task.stopRequested) {
        task.status = TaskStatus.stopped;
        task.error =
            'Stop requested; the current website operation ended with: $error';
      } else {
        task.error = error.toString();
        task.status = TaskStatus.failed;
      }
    } finally {
      _notify();
    }
  }

  Future<void> _executeLoopIteration(
    PromptAdapter adapter,
    AutomationTask task,
  ) async {
    while (task.iteration < task.maxIterations) {
      if (task.stopRequested) {
        _markStopped(task);
        return;
      }
      task.iteration++;
      task.attempts++;
      final prompt = _buildLoopPrompt(task);
      late final String response;
      try {
        response = await adapter.runPrompt(task.tabId, prompt);
      } on ContextLimitReachedException {
        if (task.stopRequested) {
          _markStopped(task);
          return;
        }
        await adapter.startNewSession(
          task.tabId,
          handoffNotes: _buildHandoffNotes(task.tabId),
        );
        if (task.stopRequested) {
          _markStopped(task);
          return;
        }
        try {
          response = await adapter.runPrompt(task.tabId, prompt);
        } on ContextLimitReachedException {
          task.iteration--;
          rethrow;
        }
      }
      task.iterationResponses.add(response);
      task.response = response;
      if (response.trimRight().endsWith('[[VISION_LOOP_DONE]]')) {
        task.response = response.replaceAll('[[VISION_LOOP_DONE]]', '').trim();
        task.status = TaskStatus.completed;
        task.stopRequested = false;
        return;
      }
      if (task.stopRequested) {
        _markStopped(task);
        return;
      }
      if (task.iteration == task.maxIterations) {
        task.status = TaskStatus.review;
        task.error =
            'Maximum iterations reached without the completion marker. Review the latest response and acceptance criteria.';
        return;
      }
    }
  }

  void _markStopped(AutomationTask task) {
    task.status = TaskStatus.stopped;
    task.error =
        'Stopped at the user’s request. Any prompt already sent to the website cannot be recalled.';
  }

  String _buildLoopPrompt(AutomationTask task) {
    final previous = task.iterationResponses.isEmpty
        ? ''
        : '\n\nPrevious iteration response:\n${task.iterationResponses.last}';
    if (task.iteration == 1) {
      return 'You are running an iterative work loop in Vision.\n'
          'Goal: ${task.prompt}\n'
          'Acceptance criteria:\n${task.acceptanceCriteria}\n\n'
          'Iteration 1/${task.maxIterations}: make concrete progress, then check each acceptance criterion. '
          'If and only if every criterion is satisfied, append the exact marker [[VISION_LOOP_DONE]] to your final response. '
          'Otherwise report what remains and what you will do in the next iteration.';
    }
    return 'Continue the iterative work loop.\n'
        'Goal: ${task.prompt}\n'
        'Acceptance criteria:\n${task.acceptanceCriteria}\n'
        'Iteration ${task.iteration}/${task.maxIterations}. '
        'Review the previous result, address remaining gaps, and verify the criteria again. '
        'Append [[VISION_LOOP_DONE]] only when every criterion is satisfied; otherwise explain remaining work. '
        '$previous';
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
