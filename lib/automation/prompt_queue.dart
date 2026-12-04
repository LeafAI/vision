import 'dart:async';

import 'package:flutter/foundation.dart';

abstract interface class PromptAdapter {
  bool supports(Uri uri);
  Future<String> runPrompt(
    String tabId,
    String prompt, {
    void Function()? onSubmitted,
  });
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

int _positiveOrDefault(int? value, int fallback) =>
    value == null || value < 1 ? fallback : value;

int _nonNegativeOrDefault(int? value, int fallback) =>
    value == null || value < 0 ? fallback : value;

enum QueueLoopStatus {
  queued,
  running,
  completed,
  failed,
  paused,
  stopped,
  interrupted,
}

class QueueLoopRun {
  QueueLoopRun({
    required this.id,
    required this.tabId,
    required List<String> taskIds,
    required this.maxRounds,
    this.intervalSeconds = 0,
    DateTime? createdAt,
  }) : taskIds = List.unmodifiable(taskIds),
       createdAt = createdAt ?? DateTime.now();

  final String id;
  final String tabId;
  final List<String> taskIds;
  final int maxRounds;
  final int intervalSeconds;
  final DateTime createdAt;
  int currentRound = 1;
  int currentTaskIndex = 0;
  int completedRounds = 0;
  bool delayPending = false;
  DateTime? nextMessageNotBefore;
  QueueLoopStatus status = QueueLoopStatus.queued;
  bool stopRequested = false;
  String? error;

  Map<String, dynamic> toJson() => {
    'id': id,
    'tabId': tabId,
    'taskIds': taskIds,
    'maxRounds': maxRounds,
    'intervalSeconds': intervalSeconds,
    'createdAt': createdAt.toIso8601String(),
    'currentRound': currentRound,
    'currentTaskIndex': currentTaskIndex,
    'completedRounds': completedRounds,
    'delayPending': delayPending,
    'nextMessageNotBefore': nextMessageNotBefore?.toIso8601String(),
    'status': status.name,
    'stopRequested': stopRequested,
    'error': error,
  };

  factory QueueLoopRun.fromJson(Map<String, dynamic> json) {
    final id = json['id'];
    final tabId = json['tabId'];
    final taskIds = json['taskIds'];
    final createdAt = DateTime.tryParse(json['createdAt'] as String? ?? '');
    if (id is! String ||
        tabId is! String ||
        taskIds is! List ||
        taskIds.isEmpty ||
        taskIds.any((value) => value is! String) ||
        createdAt == null ||
        !RegExp(r'^tab-[0-9]+$').hasMatch(tabId) ||
        !id.startsWith('$tabId-loop-')) {
      throw const FormatException('Invalid persisted queue loop.');
    }
    final run = QueueLoopRun(
      id: id,
      tabId: tabId,
      taskIds: taskIds.cast<String>(),
      maxRounds: _positiveOrDefault((json['maxRounds'] as num?)?.toInt(), 5),
      intervalSeconds: _nonNegativeOrDefault(
        (json['intervalSeconds'] as num?)?.toInt(),
        0,
      ),
      createdAt: createdAt,
    );
    run.currentRound = ((json['currentRound'] as num?)?.toInt() ?? 1).clamp(
      1,
      run.maxRounds,
    );
    run.currentTaskIndex = ((json['currentTaskIndex'] as num?)?.toInt() ?? 0)
        .clamp(0, run.taskIds.length);
    run.completedRounds = ((json['completedRounds'] as num?)?.toInt() ?? 0)
        .clamp(0, run.maxRounds);
    final statusName = json['status'];
    run.status = QueueLoopStatus.values.firstWhere(
      (value) => value.name == statusName,
      orElse: () => QueueLoopStatus.queued,
    );
    run.stopRequested = json['stopRequested'] == true;
    run.delayPending = json['delayPending'] == true;
    run.nextMessageNotBefore = DateTime.tryParse(
      json['nextMessageNotBefore'] as String? ?? '',
    );
    run.error = json['error'] as String?;
    return run;
  }
}

class AutomationTask {
  AutomationTask({
    required this.id,
    required this.tabId,
    required this.prompt,
    DateTime? createdAt,
    this.mode = TaskMode.single,
    this.acceptanceCriteria = '',
    this.maxIterations = 5,
    this.deferred = false,
    this.delayBeforeSendSeconds = 0,
    this.submittedAt,
    this.finishedAt,
  }) : createdAt = createdAt ?? DateTime.now();

  final String id;
  final String tabId;
  String prompt;
  final DateTime createdAt;
  final TaskMode mode;
  final String acceptanceCriteria;
  final int maxIterations;
  final bool deferred;
  final int delayBeforeSendSeconds;
  DateTime? submittedAt;
  DateTime? finishedAt;
  int iteration = 0;
  final List<String> iterationResponses = [];
  TaskStatus status = TaskStatus.queued;
  String? response;
  String? error;
  int attempts = 0;
  bool stopRequested = false;
  bool submissionStarted = false;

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
    'submissionStarted': submissionStarted,
    'deferred': deferred,
    'delayBeforeSendSeconds': delayBeforeSendSeconds,
    'submittedAt': submittedAt?.toIso8601String(),
    'finishedAt': finishedAt?.toIso8601String(),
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
      deferred: json['deferred'] == true,
      delayBeforeSendSeconds: _nonNegativeOrDefault(
        (json['delayBeforeSendSeconds'] as num?)?.toInt(),
        0,
      ),
      submittedAt: DateTime.tryParse(json['submittedAt'] as String? ?? ''),
      finishedAt: DateTime.tryParse(json['finishedAt'] as String? ?? ''),
    );
    final status = TaskStatus.values.where((value) => value.name == statusName);
    task.status = status.isEmpty ? TaskStatus.queued : status.first;
    task.response = json['response'] as String?;
    task.error = json['error'] as String?;
    task.attempts = (json['attempts'] as num?)?.toInt() ?? 0;
    task.stopRequested = json['stopRequested'] == true;
    task.submissionStarted = json['submissionStarted'] == true;
    final savedIteration = (json['iteration'] as num?)?.toInt() ?? 0;
    task.iteration = savedIteration < 0
        ? 0
        : task.deferred
        ? savedIteration
        : savedIteration.clamp(0, task.maxIterations);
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
  final List<QueueLoopRun> _queueLoops = [];
  final Map<String, Future<void>> _tails = {};
  final Map<String, int> _taskCounters = {};
  final Set<String> _scheduledTaskIds = {};
  final Set<String> _scheduledLoopIds = {};
  final Map<String, int> _loopCounters = {};
  final Map<String, DateTime> _lastTaskFinishedAt = {};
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
  List<QueueLoopRun> get queueLoops => List.unmodifiable(_queueLoops);
  bool get isBusy => _tails.isNotEmpty;

  QueueLoopRun? queueLoopForTab(String tabId) {
    for (final run in _queueLoops.reversed) {
      if (run.tabId == tabId &&
          (run.status == QueueLoopStatus.queued ||
              run.status == QueueLoopStatus.running ||
              run.status == QueueLoopStatus.paused ||
              run.status == QueueLoopStatus.interrupted)) {
        return run;
      }
    }
    return null;
  }

  QueueLoopRun? activeQueueLoopForTab(String tabId) {
    final run = queueLoopForTab(tabId);
    return run != null && run.status != QueueLoopStatus.interrupted
        ? run
        : null;
  }

  /// Returns the most recent loop for display, including a completed run that
  /// the user may choose to restart.
  QueueLoopRun? latestQueueLoopForTab(String tabId) {
    for (final run in _queueLoops.reversed) {
      if (run.tabId == tabId) return run;
    }
    return null;
  }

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
      final finishedAt = task.finishedAt ?? task.submittedAt;
      if (finishedAt != null &&
          finishedAt.isAfter(_lastTaskFinishedAt[task.tabId] ?? DateTime(0))) {
        _lastTaskFinishedAt[task.tabId] = finishedAt;
      }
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

  /// Restores loop metadata without replaying a possibly submitted prompt.
  void restoreQueueLoops(Iterable<QueueLoopRun> restoredRuns) {
    for (final run in restoredRuns) {
      if (_queueLoops.any((existing) => existing.id == run.id)) continue;
      if (run.status == QueueLoopStatus.running) {
        run.status = QueueLoopStatus.interrupted;
        run.error =
            'The app closed during this queue loop. Check the current DeepSeek response before restarting the cycle.';
        run.stopRequested = false;
      } else if (run.status == QueueLoopStatus.queued) {
        run.status = QueueLoopStatus.paused;
        run.error = 'Queue loop was paused before its runner started.';
        run.stopRequested = false;
      } else if (run.status == QueueLoopStatus.stopped) {
        // Migrate queue runs stopped by older builds into the resumable state
        // only when the last in-flight instruction has a confirmed response.
        final currentTask = run.currentTaskIndex < run.taskIds.length
            ? _taskById(run.taskIds[run.currentTaskIndex])
            : null;
        if (currentTask?.response != null) {
          currentTask!.status = TaskStatus.completed;
          currentTask.stopRequested = false;
          currentTask.error = null;
          currentTask.iteration = run.currentRound;
          currentTask.iterationResponses.add(currentTask.response!);
          run.currentTaskIndex++;
          if (run.currentTaskIndex >= run.taskIds.length) {
            run.completedRounds = run.currentRound;
            run.currentRound++;
            run.currentTaskIndex = 0;
          }
          run.status = QueueLoopStatus.paused;
          run.error = 'Queue loop paused; resume from the next unsent message.';
        } else if (currentTask == null ||
            currentTask.status == TaskStatus.queued) {
          run.status = QueueLoopStatus.paused;
          run.error = 'Queue loop paused before the next message was sent.';
        } else {
          run.status = QueueLoopStatus.interrupted;
          run.error =
              'The current message may have been submitted. Inspect DeepSeek before retrying.';
        }
        run.stopRequested = false;
      }
      _queueLoops.add(run);
      final suffix = int.tryParse(run.id.split('-').last) ?? 0;
      if (suffix > (_loopCounters[run.tabId] ?? 0)) {
        _loopCounters[run.tabId] = suffix;
      }
    }
    _notify();
  }

  bool hasQueuedTasksForTab(String tabId) => _tasks.any(
    (task) =>
        task.tabId == tabId &&
        task.deferred &&
        task.status == TaskStatus.queued &&
        !_scheduledTaskIds.contains(task.id) &&
        !_queueLoops.any(
          (run) =>
              run.tabId == tabId &&
              (run.status == QueueLoopStatus.queued ||
                  run.status == QueueLoopStatus.running ||
                  run.status == QueueLoopStatus.paused) &&
              run.taskIds.contains(task.id),
        ),
  );

  bool _isResumableStandaloneTask(AutomationTask task) =>
      !task.deferred &&
      !_scheduledTaskIds.contains(task.id) &&
      !_queueLoops.any(
        (run) =>
            run.taskIds.contains(task.id) &&
            run.status == QueueLoopStatus.interrupted,
      ) &&
      (task.status == TaskStatus.queued ||
          task.status == TaskStatus.interrupted);

  bool hasPausedTasksForTab(String tabId) => _tasks.any(
    (task) => task.tabId == tabId && _isResumableStandaloneTask(task),
  );

  int pausedTaskCountForTab(String tabId) => _tasks
      .where((task) => task.tabId == tabId && _isResumableStandaloneTask(task))
      .length;

  /// Resumes restored queued tasks in their original order for one tab.
  void resumePending(String tabId) {
    for (final task in _tasks.where(
      (task) => task.tabId == tabId && _isResumableStandaloneTask(task),
    )) {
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

  AutomationTask enqueue(
    String tabId,
    String prompt, {
    int intervalSeconds = 0,
  }) {
    if (intervalSeconds < 0) {
      throw ArgumentError.value(
        intervalSeconds,
        'intervalSeconds',
        'Must be zero or a positive whole number.',
      );
    }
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
      delayBeforeSendSeconds: intervalSeconds,
    );
    _tasks.add(task);
    _notify();
    _schedule(task);
    return task;
  }

  /// Adds an instruction to the active tab's queue without sending it yet.
  /// The user can then start a loop over the complete FIFO batch.
  AutomationTask enqueueDeferred(String tabId, String prompt) {
    if (queueLoopForTab(tabId) != null) {
      throw StateError(
        'Wait until the current queue loop is finished before adding messages.',
      );
    }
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
      deferred: true,
    );
    _tasks.add(task);
    _notify();
    return task;
  }

  /// True only while an unsent loop-queue message can be edited/reordered.
  bool canEditQueuedTask(String taskId) {
    final task = _taskById(taskId);
    return task != null &&
        task.deferred &&
        task.status == TaskStatus.queued &&
        !_scheduledTaskIds.contains(task.id) &&
        queueLoopForTab(task.tabId) == null;
  }

  bool editQueuedTask(String taskId, String prompt) {
    final trimmed = prompt.trim();
    if (trimmed.isEmpty || !canEditQueuedTask(taskId)) return false;
    _taskById(taskId)!.prompt = trimmed;
    _notify();
    return true;
  }

  bool removeQueuedTask(String taskId) {
    if (!canEditQueuedTask(taskId)) return false;
    _tasks.removeWhere((task) => task.id == taskId);
    _notify();
    return true;
  }

  bool canMoveQueuedTask(String taskId, int offset) {
    if (offset != -1 && offset != 1) return false;
    if (!canEditQueuedTask(taskId)) return false;
    final task = _taskById(taskId)!;
    final queued = _tasks
        .where(
          (candidate) =>
              candidate.tabId == task.tabId &&
              candidate.deferred &&
              candidate.status == TaskStatus.queued &&
              !_scheduledTaskIds.contains(candidate.id),
        )
        .toList();
    final index = queued.indexWhere((candidate) => candidate.id == taskId);
    return index >= 0 && index + offset >= 0 && index + offset < queued.length;
  }

  bool moveQueuedTask(String taskId, int offset) {
    if (!canMoveQueuedTask(taskId, offset)) return false;
    final task = _taskById(taskId)!;
    final queued = _tasks
        .where(
          (candidate) =>
              candidate.tabId == task.tabId &&
              candidate.deferred &&
              candidate.status == TaskStatus.queued &&
              !_scheduledTaskIds.contains(candidate.id),
        )
        .toList();
    final index = queued.indexWhere((candidate) => candidate.id == taskId);
    final sourceIndex = _tasks.indexOf(queued[index]);
    final targetIndex = _tasks.indexOf(queued[index + offset]);
    final moved = _tasks.removeAt(sourceIndex);
    _tasks.insert(targetIndex, moved);
    _notify();
    return true;
  }

  /// Runs every currently queued item for a tab in FIFO order, then repeats
  /// the full batch until maxRounds have completed or the run is paused.
  QueueLoopRun startQueueLoop(
    String tabId, {
    int maxRounds = 5,
    int intervalSeconds = 0,
  }) {
    if (maxRounds < 1) {
      throw ArgumentError.value(
        maxRounds,
        'maxRounds',
        'Must be a positive whole number.',
      );
    }
    if (intervalSeconds < 0) {
      throw ArgumentError.value(
        intervalSeconds,
        'intervalSeconds',
        'Must be zero or a positive whole number.',
      );
    }
    if (queueLoopForTab(tabId) != null) {
      throw StateError('A queue loop is already active for this tab.');
    }
    final taskIds = _tasks
        .where(
          (task) =>
              task.tabId == tabId &&
              task.deferred &&
              task.status == TaskStatus.queued &&
              !_scheduledTaskIds.contains(task.id),
        )
        .map((task) => task.id)
        .toList();
    if (taskIds.isEmpty) {
      throw StateError('Add at least one instruction before starting a loop.');
    }
    final counter = (_loopCounters[tabId] ?? 0) + 1;
    _loopCounters[tabId] = counter;
    final run = QueueLoopRun(
      id: '$tabId-loop-$counter',
      tabId: tabId,
      taskIds: taskIds,
      maxRounds: maxRounds,
      intervalSeconds: intervalSeconds,
    );
    _queueLoops.add(run);
    _notify();
    _scheduleQueueLoop(run);
    return run;
  }

  /// Pauses the queue after the current website response has returned.
  /// A submitted prompt is allowed to finish so the next resume never repeats it.
  bool pauseQueueLoop(String runId) {
    QueueLoopRun? run;
    for (final candidate in _queueLoops) {
      if (candidate.id == runId) {
        run = candidate;
        break;
      }
    }
    if (run == null ||
        (run.status != QueueLoopStatus.queued &&
            run.status != QueueLoopStatus.running) ||
        run.stopRequested) {
      return false;
    }
    run.stopRequested = true;
    if (run.status == QueueLoopStatus.queued) {
      run.stopRequested = false;
      run.status = QueueLoopStatus.paused;
      run.error = 'Queue loop paused before sending the next instruction.';
    } else if (run.currentTaskIndex < run.taskIds.length) {
      final taskId = run.taskIds[run.currentTaskIndex];
      final task = _taskById(taskId);
      if (task?.status == TaskStatus.running) task!.stopRequested = true;
    }
    _notify();
    return true;
  }

  /// Backwards-compatible alias; stopping a queue loop now means pausing it.
  bool stopQueueLoop(String runId) => pauseQueueLoop(runId);

  /// Resumes a paused queue at its next unsent instruction. It waits for the
  /// previous runner future to release its per-tab slot before scheduling again.
  Future<bool> resumeQueueLoop(String runId) async {
    QueueLoopRun? run;
    for (final candidate in _queueLoops) {
      if (candidate.id == runId) {
        run = candidate;
        break;
      }
    }
    if (run == null || run.status != QueueLoopStatus.paused) return false;
    final pending = _tails[run.tabId];
    if (pending != null) await pending;
    if (run.status != QueueLoopStatus.paused) return false;
    run.stopRequested = false;
    run.status = QueueLoopStatus.queued;
    run.error = null;
    _notify();
    _scheduleQueueLoop(run);
    return true;
  }

  /// Restarts a fully completed loop from its first saved queue item and
  /// round. The same task records are reused, with their prior run progress
  /// cleared so the queue panel reflects the new execution.
  Future<bool> restartQueueLoop(String runId) async {
    QueueLoopRun? run;
    for (final candidate in _queueLoops) {
      if (candidate.id == runId) {
        run = candidate;
        break;
      }
    }
    if (run == null || run.status != QueueLoopStatus.completed) return false;

    final pending = _tails[run.tabId];
    if (pending != null) await pending;
    if (run.status != QueueLoopStatus.completed ||
        queueLoopForTab(run.tabId) != null) {
      return false;
    }

    final tasks = run.taskIds.map(_taskById).toList();
    if (tasks.any((task) => task == null)) return false;
    for (final task in tasks.cast<AutomationTask>()) {
      if (task.tabId != run.tabId || !task.deferred) return false;
    }

    for (final task in tasks.cast<AutomationTask>()) {
      task.status = TaskStatus.queued;
      task.response = null;
      task.error = null;
      task.attempts = 0;
      task.iteration = 0;
      task.iterationResponses.clear();
      task.stopRequested = false;
      task.submissionStarted = false;
      task.submittedAt = null;
      task.finishedAt = null;
    }
    run.currentRound = 1;
    run.currentTaskIndex = 0;
    run.completedRounds = 0;
    run.delayPending = false;
    run.nextMessageNotBefore = null;
    run.stopRequested = false;
    run.error = null;
    run.status = QueueLoopStatus.queued;
    _notify();
    _scheduleQueueLoop(run);
    return true;
  }

  AutomationTask? _taskById(String id) {
    for (final task in _tasks) {
      if (task.id == id) return task;
    }
    return null;
  }

  void _scheduleQueueLoop(QueueLoopRun run) {
    if (!_scheduledLoopIds.add(run.id)) return;
    final previous = _tails[run.tabId] ?? Future<void>.value();
    final execution = previous.then((_) => _executeQueueLoop(run));
    late final Future<void> tracked;
    tracked = execution.whenComplete(() {
      _scheduledLoopIds.remove(run.id);
      if (identical(_tails[run.tabId], tracked)) _tails.remove(run.tabId);
      _notify();
    });
    _tails[run.tabId] = tracked;
  }

  Future<void> _executeQueueLoop(QueueLoopRun run) async {
    if (run.stopRequested ||
        run.status == QueueLoopStatus.paused ||
        run.status == QueueLoopStatus.stopped) {
      return;
    }
    run.status = QueueLoopStatus.running;
    _notify();
    try {
      final firstRound = run.currentRound;
      for (var round = firstRound; round <= run.maxRounds; round++) {
        final startIndex = round == firstRound ? run.currentTaskIndex : 0;
        run.currentRound = round;
        for (var index = startIndex; index < run.taskIds.length; index++) {
          if (run.delayPending && run.intervalSeconds > 0) {
            final shouldContinue = await _waitBeforeNextMessage(run);
            if (!shouldContinue) {
              run.stopRequested = false;
              run.status = QueueLoopStatus.paused;
              run.error = 'Queue loop paused during the inter-message delay.';
              return;
            }
            run.delayPending = false;
            run.nextMessageNotBefore = null;
            _notify();
          }
          if (run.stopRequested) {
            run.stopRequested = false;
            run.status = QueueLoopStatus.paused;
            run.error = 'Queue loop paused at the user’s request.';
            return;
          }
          run.currentTaskIndex = index;
          final task = _taskById(run.taskIds[index]);
          if (task == null) continue;
          if (task.status == TaskStatus.stopped) {
            run.status = QueueLoopStatus.stopped;
            run.error = task.error;
            return;
          }
          if (task.status == TaskStatus.interrupted) {
            run.status = QueueLoopStatus.interrupted;
            run.error =
                'An instruction in this loop needs review before the cycle can continue.';
            return;
          }
          task.status = TaskStatus.queued;
          task.stopRequested = false;
          task.submissionStarted = false;
          task.error = null;
          task.response = null;
          _notify();
          final prompt = _queueRoundPrompt(task.prompt, round, run.maxRounds);
          await _execute(task, promptOverride: prompt);
          if (task.status == TaskStatus.stopped && task.response != null) {
            // The active website turn returned before the pause request was
            // observed. Treat it as consumed so resume proceeds to next item.
            task.status = TaskStatus.completed;
            task.stopRequested = false;
            task.error = null;
          }
          if (task.status == TaskStatus.stopped) {
            run.stopRequested = false;
            if (!task.submissionStarted) {
              // The pause landed before an actual website submission. Keep
              // the cursor here so this same item can be safely resumed.
              task.status = TaskStatus.queued;
              task.stopRequested = false;
              task.error = null;
              run.status = QueueLoopStatus.paused;
              run.error =
                  'Queue loop paused before submitting this instruction.';
            } else {
              run.status = QueueLoopStatus.interrupted;
              run.error =
                  'The current instruction did not return a response. Inspect DeepSeek before retrying to avoid duplicate submission.';
            }
            return;
          }
          if (task.status != TaskStatus.completed) {
            run.status = QueueLoopStatus.failed;
            run.error = task.error ?? 'A queue instruction failed.';
            return;
          }
          task.iteration = round;
          final response = task.response ?? '';
          task.iterationResponses.add(response);
          if (task.iterationResponses.length > 20) {
            task.iterationResponses.removeAt(0);
          }
          run.currentTaskIndex = index + 1;
          final isLastMessage =
              round == run.maxRounds && index == run.taskIds.length - 1;
          run.delayPending = !isLastMessage && run.intervalSeconds > 0;
          run.nextMessageNotBefore = run.delayPending && task.finishedAt != null
              ? task.finishedAt!.add(Duration(seconds: run.intervalSeconds))
              : run.delayPending
              ? DateTime.now().add(Duration(seconds: run.intervalSeconds))
              : null;
          _notify();
          if (run.stopRequested) {
            run.stopRequested = false;
            run.status = QueueLoopStatus.paused;
            run.error = 'Queue loop paused at the user’s request.';
            return;
          }
        }
        run.completedRounds = round;
        run.currentRound = round + 1;
        run.currentTaskIndex = 0;
        _notify();
      }
      run.status = QueueLoopStatus.completed;
    } catch (error) {
      run.status = QueueLoopStatus.failed;
      run.error = error.toString();
    } finally {
      _notify();
    }
  }

  Future<bool> _waitBeforeNextMessage(QueueLoopRun run) async {
    final deadline =
        run.nextMessageNotBefore ??
        DateTime.now().add(Duration(seconds: run.intervalSeconds));
    run.nextMessageNotBefore ??= deadline;
    const pollInterval = Duration(milliseconds: 100);
    while (!run.stopRequested) {
      final remaining = deadline.difference(DateTime.now());
      if (remaining <= Duration.zero) return true;
      await Future<void>.delayed(
        remaining < pollInterval ? remaining : pollInterval,
      );
    }
    return false;
  }

  String _queueRoundPrompt(String prompt, int round, int maxRounds) =>
      'Queue loop round $round/$maxRounds. Execute this queued instruction '
      'in FIFO order, building on the current conversation and prior queue '
      'items. Keep any work from earlier rounds and improve or verify it as '
      'appropriate.\n\nInstruction:\n$prompt';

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
    final run = previous.then((_) async {
      final lastFinishedAt = _lastTaskFinishedAt[task.tabId];
      if (lastFinishedAt != null && task.delayBeforeSendSeconds > 0) {
        final deadline = lastFinishedAt.add(
          Duration(seconds: task.delayBeforeSendSeconds),
        );
        final shouldSend = await _waitBeforeStandaloneTask(task, deadline);
        if (!shouldSend) return;
      }
      await _execute(task);
      if (task.submittedAt != null) {
        _lastTaskFinishedAt[task.tabId] = task.finishedAt ?? DateTime.now();
      }
    });
    late final Future<void> tracked;
    tracked = run.whenComplete(() {
      _scheduledTaskIds.remove(task.id);
      if (identical(_tails[task.tabId], tracked)) _tails.remove(task.tabId);
      _notify();
    });
    _tails[task.tabId] = tracked;
  }

  Future<bool> _waitBeforeStandaloneTask(
    AutomationTask task,
    DateTime deadline,
  ) async {
    const pollInterval = Duration(milliseconds: 100);
    while (!task.stopRequested && task.status != TaskStatus.stopped) {
      final remaining = deadline.difference(DateTime.now());
      if (remaining <= Duration.zero) return true;
      await Future<void>.delayed(
        remaining < pollInterval ? remaining : pollInterval,
      );
    }
    return false;
  }

  Future<void> waitForIdle(String tabId) async {
    await (_tails[tabId] ?? Future<void>.value());
  }

  Future<void> _execute(AutomationTask task, {String? promptOverride}) async {
    if (task.stopRequested || task.status == TaskStatus.stopped) return;
    task.submissionStarted = false;
    task.submittedAt = null;
    task.finishedAt = null;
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
            task.response = await adapter.runPrompt(
              task.tabId,
              promptOverride ?? task.prompt,
              onSubmitted: () {
                task.submissionStarted = true;
                task.submittedAt = DateTime.now();
              },
            );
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
      if (task.submittedAt != null &&
          task.status != TaskStatus.queued &&
          task.status != TaskStatus.running) {
        task.finishedAt = DateTime.now();
      }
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
        response = await adapter.runPrompt(
          task.tabId,
          prompt,
          onSubmitted: () {
            task.submissionStarted = true;
            task.submittedAt = DateTime.now();
          },
        );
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
          response = await adapter.runPrompt(
            task.tabId,
            prompt,
            onSubmitted: () {
              task.submissionStarted = true;
              task.submittedAt = DateTime.now();
            },
          );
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
