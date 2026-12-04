import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:vision/automation/prompt_queue.dart';

class FakeAdapter implements PromptAdapter {
  int active = 0;
  int maxActive = 0;
  bool contextFull = false;
  int rollovers = 0;
  int failWithContext = 0;
  final List<String> received = [];
  final List<DateTime> receivedAt = [];
  final List<String> scriptedResponses = [];
  Completer<void>? gate;
  Duration responseDelay = Duration.zero;
  Duration preparationDelay = Duration.zero;
  @override
  bool supports(Uri uri) => uri.host == 'chat.deepseek.com';
  @override
  Future<String> runPrompt(
    String tabId,
    String prompt, {
    void Function()? onSubmitted,
  }) async {
    active++;
    if (active > maxActive) maxActive = active;
    try {
      if (preparationDelay > Duration.zero) {
        await Future<void>.delayed(preparationDelay);
      }
      onSubmitted?.call();
      received.add(prompt);
      receivedAt.add(DateTime.now());
      await gate?.future;
      if (responseDelay > Duration.zero) {
        await Future<void>.delayed(responseDelay);
      }
      if (failWithContext > 0) {
        failWithContext--;
        throw const ContextLimitReachedException();
      }
      if (contextFull) {
        contextFull = false;
        throw const ContextLimitReachedException();
      }
      if (scriptedResponses.isNotEmpty) return scriptedResponses.removeAt(0);
      return 'generic response';
    } finally {
      active--;
    }
  }

  @override
  Future<bool> isContextLimitReached(String tabId) async => contextFull;
  @override
  Future<void> startNewSession(
    String tabId, {
    required String handoffNotes,
  }) async {
    rollovers++;
    contextFull = false;
  }
}

void main() {
  group('PromptQueue', () {
    late FakeAdapter adapter;
    late PromptQueue queue;
    setUp(() {
      adapter = FakeAdapter();
      queue = PromptQueue(
        adapterForTab: (_) => adapter,
        uriForTab: (_) => Uri.parse('https://chat.deepseek.com/'),
      );
    });
    tearDown(() => queue.dispose());

    test('executes prompts sequentially per tab in FIFO order', () async {
      final gate = Completer<void>();
      adapter.gate = gate;
      final first = queue.enqueue('tab-1', 'first');
      final second = queue.enqueue('tab-1', 'second');
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(first.status, TaskStatus.running);
      expect(second.status, TaskStatus.queued);
      expect(adapter.received, ['first']);
      gate.complete();
      await queue.waitForIdle('tab-1');
      expect(adapter.received, ['first', 'second']);
      expect(adapter.maxActive, 1);
      expect(first.status, TaskStatus.completed);
      expect(second.status, TaskStatus.completed);
    });

    test('applies the configured interval to one-shot FIFO messages', () async {
      adapter.responseDelay = const Duration(milliseconds: 300);
      final first = queue.enqueue('tab-1', 'First one-shot');
      final second = queue.enqueue(
        'tab-1',
        'Second one-shot',
        intervalSeconds: 1,
      );
      await queue.waitForIdle('tab-1');

      expect(first.status, TaskStatus.completed);
      expect(second.status, TaskStatus.completed);
      expect(second.delayBeforeSendSeconds, 1);
      expect(
        adapter.receivedAt[1].difference(adapter.receivedAt[0]),
        greaterThanOrEqualTo(const Duration(milliseconds: 1250)),
      );
      expect(
        AutomationTask.fromJson(second.toJson()).delayBeforeSendSeconds,
        1,
      );
    });

    test(
      'keeps one-shot message spacing when the prior task already finished',
      () async {
        final first = queue.enqueue('tab-1', 'First completed message');
        await queue.waitForIdle('tab-1');
        await Future<void>.delayed(const Duration(milliseconds: 300));
        final second = queue.enqueue(
          'tab-1',
          'Second message entered later',
          intervalSeconds: 1,
        );
        await queue.waitForIdle('tab-1');

        expect(first.submittedAt, isNotNull);
        expect(second.submittedAt, isNotNull);
        expect(
          second.submittedAt!.difference(first.submittedAt!),
          greaterThanOrEqualTo(const Duration(milliseconds: 950)),
        );
      },
    );

    test('records submission time after browser-adapter preparation', () async {
      adapter.preparationDelay = const Duration(milliseconds: 350);
      final task = queue.enqueue('tab-1', 'Measure the actual send');
      await queue.waitForIdle('tab-1');

      expect(task.submittedAt, isNotNull);
      expect(adapter.receivedAt, hasLength(1));
      expect(
        task.submittedAt!.difference(adapter.receivedAt.single).abs(),
        lessThan(const Duration(milliseconds: 100)),
      );
      expect(task.finishedAt, isNotNull);
      expect(task.finishedAt!.isAfter(task.submittedAt!), isTrue);
    });

    test(
      'rolls over a full context before retrying the current task',
      () async {
        adapter.contextFull = true;
        final task = queue.enqueue('tab-1', 'continue work');
        await queue.waitForIdle('tab-1');
        expect(adapter.rollovers, 1);
        expect(task.status, TaskStatus.completed);
        expect(task.response, 'generic response');
        expect(task.attempts, 1);
      },
    );

    test(
      'rolls over and retries when the submitted prompt hits the context limit',
      () async {
        adapter.failWithContext = 1;
        final task = queue.enqueue('tab-1', 'continue work');
        await queue.waitForIdle('tab-1');
        expect(adapter.rollovers, 1);
        expect(adapter.received, ['continue work', 'continue work']);
        expect(task.status, TaskStatus.completed);
        expect(task.attempts, 2);
      },
    );

    test('edits, reorders and removes loop messages independently', () async {
      final first = queue.enqueueDeferred('tab-1', 'First message');
      final second = queue.enqueueDeferred('tab-1', 'Second message');
      final third = queue.enqueueDeferred('tab-1', 'Third message');
      final fourth = queue.enqueueDeferred('tab-1', 'Fourth message');

      expect(queue.editQueuedTask(second.id, '  Revised second  '), isTrue);
      expect(second.prompt, 'Revised second');
      expect(queue.moveQueuedTask(fourth.id, -1), isTrue);
      expect(queue.moveQueuedTask(fourth.id, -1), isTrue);
      expect(queue.removeQueuedTask(second.id), isTrue);
      expect(
        queue.tasks.where((task) => task.deferred).map((task) => task.id),
        [first.id, fourth.id, third.id],
      );

      final run = queue.startQueueLoop('tab-1', maxRounds: 1);
      await queue.waitForIdle('tab-1');
      expect(run.status, QueueLoopStatus.completed);
      expect(adapter.received, hasLength(3));
      expect(adapter.received[0], contains('First message'));
      expect(adapter.received[1], contains('Fourth message'));
      expect(adapter.received[2], contains('Third message'));
      expect(queue.canEditQueuedTask(first.id), isFalse);
    });

    test('accepts positive whole-number round counts above twenty', () async {
      final repeatedTask = queue.enqueueDeferred(
        'tab-1',
        'Repeat this instruction',
      );
      final run = queue.startQueueLoop('tab-1', maxRounds: 21);
      await queue.waitForIdle('tab-1');

      expect(run.status, QueueLoopStatus.completed);
      expect(run.maxRounds, 21);
      expect(run.completedRounds, 21);
      expect(adapter.received, hasLength(21));
      expect(QueueLoopRun.fromJson(run.toJson()).maxRounds, 21);
      expect(AutomationTask.fromJson(repeatedTask.toJson()).iteration, 21);
    });

    test('rejects invalid queue rounds and negative message intervals', () {
      queue.enqueueDeferred('tab-1', 'A queued instruction');
      expect(
        () => queue.startQueueLoop('tab-1', maxRounds: 0),
        throwsArgumentError,
      );
      expect(
        () => queue.startQueueLoop('tab-1', maxRounds: -1),
        throwsArgumentError,
      );
      expect(
        () => queue.startQueueLoop('tab-1', intervalSeconds: -1),
        throwsArgumentError,
      );
    });

    test(
      'waits the configured interval before sending the next message',
      () async {
        queue.enqueueDeferred('tab-1', 'First message');
        queue.enqueueDeferred('tab-1', 'Second message');
        final run = queue.startQueueLoop(
          'tab-1',
          maxRounds: 1,
          intervalSeconds: 1,
        );
        await queue.waitForIdle('tab-1');

        expect(run.intervalSeconds, 1);
        expect(adapter.received, hasLength(2));
        expect(
          adapter.receivedAt[1].difference(adapter.receivedAt[0]),
          greaterThanOrEqualTo(const Duration(milliseconds: 900)),
        );
      },
    );

    test(
      'waits the full configured interval after the previous response',
      () async {
        adapter.responseDelay = const Duration(seconds: 1);
        queue.enqueueDeferred('tab-1', 'First message');
        queue.enqueueDeferred('tab-1', 'Second message');
        final run = queue.startQueueLoop(
          'tab-1',
          maxRounds: 1,
          intervalSeconds: 2,
        );
        await queue.waitForIdle('tab-1');

        expect(run.intervalSeconds, 2);
        final sendGap = adapter.receivedAt[1].difference(adapter.receivedAt[0]);
        expect(
          sendGap,
          greaterThanOrEqualTo(const Duration(milliseconds: 2900)),
        );
        expect(sendGap, lessThan(const Duration(milliseconds: 3900)));
      },
    );

    test(
      'restarts a completed queue loop from the first item and round',
      () async {
        final first = queue.enqueueDeferred(
          'tab-1',
          'First restartable message',
        );
        final second = queue.enqueueDeferred(
          'tab-1',
          'Second restartable message',
        );
        final run = queue.startQueueLoop('tab-1', maxRounds: 2);
        await queue.waitForIdle('tab-1');

        expect(run.status, QueueLoopStatus.completed);
        expect(run.completedRounds, 2);
        expect(first.iteration, 2);
        expect(second.iteration, 2);
        expect(adapter.received, hasLength(4));
        expect(queue.queueLoopForTab('tab-1'), isNull);
        expect(queue.latestQueueLoopForTab('tab-1')?.id, run.id);

        expect(await queue.restartQueueLoop(run.id), isTrue);
        expect(
          run.status,
          anyOf(QueueLoopStatus.queued, QueueLoopStatus.running),
        );
        expect(run.currentRound, 1);
        expect(run.currentTaskIndex, 0);
        expect(run.completedRounds, 0);
        expect(first.status, anyOf(TaskStatus.queued, TaskStatus.running));
        expect(second.status, TaskStatus.queued);
        expect(first.iteration, 0);
        expect(first.iterationResponses, isEmpty);
        expect(second.iterationResponses, isEmpty);

        await queue.waitForIdle('tab-1');
        expect(run.status, QueueLoopStatus.completed);
        expect(run.completedRounds, 2);
        expect(first.iteration, 2);
        expect(second.iteration, 2);
        expect(adapter.received, hasLength(8));
        expect(adapter.received[4], contains('round 1/2'));
        expect(adapter.received[4], contains('First restartable message'));
        expect(adapter.received[5], contains('Second restartable message'));
      },
    );

    test('does not restart a queue loop that is not completed', () async {
      final task = queue.enqueueDeferred('tab-1', 'Not completed yet');
      final run = queue.startQueueLoop('tab-1', maxRounds: 1);
      expect(await queue.restartQueueLoop(run.id), isFalse);
      await queue.waitForIdle('tab-1');
      expect(task.status, TaskStatus.completed);
      expect(await queue.restartQueueLoop('missing-loop'), isFalse);
    });

    test(
      'pausing during an inter-message delay skips the next instruction until resumed',
      () async {
        final first = queue.enqueueDeferred('tab-1', 'First message');
        final second = queue.enqueueDeferred('tab-1', 'Second message');
        final run = queue.startQueueLoop(
          'tab-1',
          maxRounds: 2,
          intervalSeconds: 5,
        );
        await Future<void>.delayed(const Duration(milliseconds: 50));

        expect(first.status, TaskStatus.completed);
        expect(queue.pauseQueueLoop(run.id), isTrue);
        await queue.waitForIdle('tab-1');

        expect(run.status, QueueLoopStatus.paused);
        expect(run.delayPending, isTrue);
        expect(second.status, TaskStatus.queued);
        expect(adapter.received, hasLength(1));
        expect(await queue.resumeQueueLoop(run.id), isTrue);
        await queue.waitForIdle('tab-1');
        expect(run.status, QueueLoopStatus.completed);
        expect(adapter.received, hasLength(4));
      },
    );

    test(
      'whole-queue loop excludes instructions submitted in one-shot mode',
      () async {
        final oneShot = queue.enqueue('tab-1', 'Immediate one-shot');
        await queue.waitForIdle('tab-1');
        final deferred = queue.enqueueDeferred('tab-1', 'Loop-only message');

        expect(queue.hasQueuedTasksForTab('tab-1'), isTrue);
        final run = queue.startQueueLoop('tab-1', maxRounds: 1);
        await queue.waitForIdle('tab-1');

        expect(oneShot.status, TaskStatus.completed);
        expect(run.taskIds, [deferred.id]);
        expect(adapter.received, hasLength(2));
        expect(adapter.received.first, 'Immediate one-shot');
        expect(adapter.received.last, contains('Loop-only message'));
      },
    );

    test(
      'repeats the complete deferred queue in FIFO order for each round',
      () async {
        final first = queue.enqueueDeferred('tab-1', 'Step one: plan');
        final second = queue.enqueueDeferred('tab-1', 'Step two: implement');

        expect(adapter.received, isEmpty);
        expect(queue.hasQueuedTasksForTab('tab-1'), isTrue);
        final run = queue.startQueueLoop('tab-1', maxRounds: 3);
        await queue.waitForIdle('tab-1');

        expect(run.status, QueueLoopStatus.completed);
        expect(run.completedRounds, 3);
        expect(run.maxRounds, 3);
        expect(first.iteration, 3);
        expect(second.iteration, 3);
        expect(first.iterationResponses, hasLength(3));
        expect(second.iterationResponses, hasLength(3));
        expect(adapter.received, hasLength(6));
        expect(adapter.received[0], contains('round 1/3'));
        expect(adapter.received[0], contains('Step one: plan'));
        expect(adapter.received[1], contains('Step two: implement'));
        expect(adapter.received[2], contains('round 2/3'));
        expect(adapter.received[2], contains('Step one: plan'));
        expect(adapter.received[3], contains('Step two: implement'));
        expect(adapter.received[4], contains('round 3/3'));
        expect(adapter.received[5], contains('Step two: implement'));
        expect(first.status, TaskStatus.completed);
        expect(second.status, TaskStatus.completed);
      },
    );

    test(
      'pauses and resumes a whole queue loop after the current instruction response',
      () async {
        final gate = Completer<void>();
        adapter.gate = gate;
        final first = queue.enqueueDeferred('tab-1', 'First item');
        final second = queue.enqueueDeferred('tab-1', 'Second item');
        final run = queue.startQueueLoop('tab-1', maxRounds: 5);
        await Future<void>.delayed(const Duration(milliseconds: 20));

        expect(queue.stopQueueLoop(run.id), isTrue);
        expect(queue.editQueuedTask(second.id, 'Changed mid-run'), isFalse);
        expect(queue.removeQueuedTask(second.id), isFalse);
        expect(queue.moveQueuedTask(second.id, -1), isFalse);
        gate.complete();
        await queue.waitForIdle('tab-1');

        expect(run.status, QueueLoopStatus.paused);
        expect(first.status, TaskStatus.completed);
        expect(first.iteration, 1);
        expect(second.status, TaskStatus.queued);
        expect(run.currentTaskIndex, 1);
        expect(adapter.received, hasLength(1));

        expect(await queue.resumeQueueLoop(run.id), isTrue);
        await queue.waitForIdle('tab-1');
        expect(run.status, QueueLoopStatus.completed);
        expect(first.iteration, 5);
        expect(second.iteration, 5);
        expect(adapter.received, hasLength(10));
      },
    );

    test(
      'pausing before website submission safely retries that same item',
      () async {
        final beforePromptGate = Completer<void>();
        final guarded = PromptQueue(
          adapterForTab: (_) => adapter,
          uriForTab: (_) => Uri.parse('https://chat.deepseek.com/'),
          beforePrompt: (_) => beforePromptGate.future,
        );
        addTearDown(guarded.dispose);
        final first = guarded.enqueueDeferred('tab-1', 'First message');
        final second = guarded.enqueueDeferred('tab-1', 'Second message');
        final run = guarded.startQueueLoop('tab-1', maxRounds: 1);
        await Future<void>.delayed(const Duration(milliseconds: 20));

        expect(guarded.pauseQueueLoop(run.id), isTrue);
        beforePromptGate.complete();
        await guarded.waitForIdle('tab-1');
        expect(run.status, QueueLoopStatus.paused);
        expect(run.currentTaskIndex, 0);
        expect(first.status, TaskStatus.queued);
        expect(first.submissionStarted, isFalse);
        expect(adapter.received, isEmpty);

        expect(await guarded.resumeQueueLoop(run.id), isTrue);
        await guarded.waitForIdle('tab-1');
        expect(run.status, QueueLoopStatus.completed);
        expect(adapter.received, hasLength(2));
        expect(first.status, TaskStatus.completed);
        expect(second.status, TaskStatus.completed);
      },
    );

    test('pauses a scheduled queue before submission and resumes it', () async {
      final first = queue.enqueueDeferred('tab-1', 'First message');
      final second = queue.enqueueDeferred('tab-1', 'Second message');
      final run = queue.startQueueLoop('tab-1', maxRounds: 1);

      expect(queue.pauseQueueLoop(run.id), isTrue);
      await queue.waitForIdle('tab-1');
      expect(run.status, QueueLoopStatus.paused);
      expect(adapter.received, isEmpty);

      expect(await queue.resumeQueueLoop(run.id), isTrue);
      await queue.waitForIdle('tab-1');
      expect(run.status, QueueLoopStatus.completed);
      expect(adapter.received, hasLength(2));
      expect(first.status, TaskStatus.completed);
      expect(second.status, TaskStatus.completed);
    });

    test(
      'restores a queued loop as paused and resumes it explicitly',
      () async {
        final task = AutomationTask(
          id: 'tab-7-task-1',
          tabId: 'tab-7',
          prompt: 'Restore this queued instruction',
          deferred: true,
        );
        final run = QueueLoopRun(
          id: 'tab-7-loop-1',
          tabId: 'tab-7',
          taskIds: [task.id],
          maxRounds: 1,
          intervalSeconds: 3,
        );
        final restored = PromptQueue(
          adapterForTab: (_) => adapter,
          uriForTab: (_) => Uri.parse('https://chat.deepseek.com/'),
        );
        addTearDown(restored.dispose);

        restored.restoreTasks([task]);
        restored.restoreQueueLoops([run]);
        expect(run.status, QueueLoopStatus.paused);
        expect(run.intervalSeconds, 3);
        expect(adapter.received, isEmpty);

        expect(await restored.resumeQueueLoop(run.id), isTrue);
        await restored.waitForIdle('tab-7');
        expect(run.status, QueueLoopStatus.completed);
        expect(adapter.received, hasLength(1));
      },
    );

    test(
      'migrates a stopped run with a confirmed response to resumable state',
      () async {
        final completed =
            AutomationTask(
                id: 'tab-8-task-1',
                tabId: 'tab-8',
                prompt: 'Already responded',
                deferred: true,
              )
              ..status = TaskStatus.stopped
              ..response = 'The first message finished'
              ..submissionStarted = true;
        final next = AutomationTask(
          id: 'tab-8-task-2',
          tabId: 'tab-8',
          prompt: 'Next message',
          deferred: true,
        );
        final run = QueueLoopRun(
          id: 'tab-8-loop-1',
          tabId: 'tab-8',
          taskIds: [completed.id, next.id],
          maxRounds: 2,
        )..status = QueueLoopStatus.stopped;
        final restored = PromptQueue(
          adapterForTab: (_) => adapter,
          uriForTab: (_) => Uri.parse('https://chat.deepseek.com/'),
        );
        addTearDown(restored.dispose);

        restored.restoreTasks([completed, next]);
        restored.restoreQueueLoops([run]);
        expect(run.status, QueueLoopStatus.paused);
        expect(run.currentTaskIndex, 1);
        expect(completed.status, TaskStatus.completed);
        expect(completed.iterationResponses, ['The first message finished']);

        expect(await restored.resumeQueueLoop(run.id), isTrue);
        await restored.waitForIdle('tab-8');
        expect(run.status, QueueLoopStatus.completed);
        expect(adapter.received, hasLength(3));
        expect(adapter.received[0], contains('Next message'));
        expect(adapter.received[1], contains('Queue loop round 2/2'));
        expect(adapter.received[1], contains('Already responded'));
      },
    );

    test('restores an interrupted queue loop without replaying it', () async {
      final activeTask = AutomationTask(
        id: 'tab-6-task-1',
        tabId: 'tab-6',
        prompt: 'Possibly submitted step',
        deferred: true,
      )..status = TaskStatus.running;
      final nextTask = AutomationTask(
        id: 'tab-6-task-2',
        tabId: 'tab-6',
        prompt: 'Next step',
        deferred: true,
      );
      final run =
          QueueLoopRun(
              id: 'tab-6-loop-1',
              tabId: 'tab-6',
              taskIds: [activeTask.id, nextTask.id],
              maxRounds: 4,
            )
            ..currentRound = 2
            ..currentTaskIndex = 0
            ..completedRounds = 1
            ..status = QueueLoopStatus.running;
      final restored = PromptQueue(
        adapterForTab: (_) => adapter,
        uriForTab: (_) => Uri.parse('https://chat.deepseek.com/'),
      );
      addTearDown(restored.dispose);

      restored.restoreTasks([activeTask, nextTask]);
      restored.restoreQueueLoops([run]);
      restored.resumePending('tab-6');
      await restored.waitForIdle('tab-6');

      expect(run.status, QueueLoopStatus.interrupted);
      expect(activeTask.status, TaskStatus.interrupted);
      expect(nextTask.status, TaskStatus.queued);
      expect(adapter.received, isEmpty);
    });

    test('does not resume deferred loop items as standalone prompts', () async {
      final deferred = queue.enqueueDeferred('tab-1', 'Whole queue item');
      expect(queue.hasPausedTasksForTab('tab-1'), isFalse);
      queue.resumePending('tab-1');
      await Future<void>.delayed(const Duration(milliseconds: 20));

      expect(deferred.status, TaskStatus.queued);
      expect(adapter.received, isEmpty);
    });

    test('runs a loop until the acceptance marker is returned', () async {
      adapter.scriptedResponses.addAll([
        'First pass: inspect the problem and identify gaps.',
        'Second pass: address the gaps and verify. [[VISION_LOOP_DONE]]',
      ]);
      final task = queue.enqueueLoop(
        'tab-1',
        'Implement feature X',
        acceptanceCriteria: '- Tests pass\n- Docs updated',
        maxIterations: 4,
      );

      await queue.waitForIdle('tab-1');

      expect(task.status, TaskStatus.completed);
      expect(task.iteration, 2);
      expect(task.iterationResponses, hasLength(2));
      expect(task.response, contains('Second pass'));
      expect(task.response, isNot(contains('[[VISION_LOOP_DONE]]')));
      expect(adapter.received, hasLength(2));
      expect(adapter.received.first, contains('Acceptance criteria'));
      expect(adapter.received.last, contains('Previous iteration response'));
      expect(adapter.received.last, contains('First pass'));
    });

    test('rolls over context and retries the same loop iteration', () async {
      adapter.failWithContext = 1;
      adapter.scriptedResponses.add(
        'Completed after rollover [[VISION_LOOP_DONE]]',
      );
      final task = queue.enqueueLoop(
        'tab-1',
        'Continue the task',
        acceptanceCriteria: 'The task is complete',
        maxIterations: 3,
      );

      await queue.waitForIdle('tab-1');

      expect(adapter.rollovers, 1);
      expect(adapter.received, hasLength(2));
      expect(task.status, TaskStatus.completed);
      expect(task.iteration, 1);
    });

    test('moves an unfinished loop to review at its iteration limit', () async {
      adapter.scriptedResponses.addAll(['Still working', 'More work remains']);
      final task = queue.enqueueLoop(
        'tab-1',
        'Improve the project',
        acceptanceCriteria: 'All tests pass',
        maxIterations: 2,
      );

      await queue.waitForIdle('tab-1');

      expect(task.status, TaskStatus.review);
      expect(task.iteration, 2);
      expect(task.error, contains('Maximum iterations'));
      expect(adapter.received, hasLength(2));
      expect(queue.retry(task.id), isTrue);
      await queue.waitForIdle('tab-1');
      expect(task.status, TaskStatus.review);
      expect(task.iteration, 2);
    });

    test('rejects loops without criteria or outside iteration bounds', () {
      expect(
        () => queue.enqueueLoop('tab-1', 'goal', acceptanceCriteria: '  '),
        throwsArgumentError,
      );
      expect(
        () => queue.enqueueLoop(
          'tab-1',
          'goal',
          acceptanceCriteria: 'done',
          maxIterations: 21,
        ),
        throwsRangeError,
      );
    });

    test('stops a queued task before it is submitted', () async {
      final gate = Completer<void>();
      adapter.gate = gate;
      final active = queue.enqueue('tab-1', 'active prompt');
      final queued = queue.enqueue('tab-1', 'queued prompt');
      await Future<void>.delayed(const Duration(milliseconds: 20));

      expect(queue.stop(queued.id), isTrue);
      expect(queued.status, TaskStatus.stopped);
      gate.complete();
      await queue.waitForIdle('tab-1');

      expect(active.status, TaskStatus.completed);
      expect(queued.status, TaskStatus.stopped);
      expect(adapter.received, hasLength(1));
      expect(queue.retry(queued.id), isTrue);
      await queue.waitForIdle('tab-1');
      expect(queued.status, TaskStatus.completed);
    });

    test('stops during before-prompt rules without submitting', () async {
      final gate = Completer<void>();
      final guarded = PromptQueue(
        adapterForTab: (_) => adapter,
        uriForTab: (_) => Uri.parse('https://chat.deepseek.com/'),
        beforePrompt: (_) => gate.future,
      );
      addTearDown(guarded.dispose);
      final task = guarded.enqueue('tab-1', 'wait for setup');
      await Future<void>.delayed(const Duration(milliseconds: 20));

      expect(task.status, TaskStatus.running);
      expect(guarded.stop(task.id), isTrue);
      gate.complete();
      await guarded.waitForIdle('tab-1');

      expect(task.status, TaskStatus.stopped);
      expect(adapter.received, isEmpty);
    });

    test('stops a running loop after its current response', () async {
      final gate = Completer<void>();
      adapter.gate = gate;
      adapter.scriptedResponses.addAll(['First response', 'Must not be sent']);
      final task = queue.enqueueLoop(
        'tab-1',
        'Build the feature',
        acceptanceCriteria: 'All requirements are satisfied',
        maxIterations: 5,
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(task.status, TaskStatus.running);
      expect(queue.stop(task.id), isTrue);
      expect(task.stopRequested, isTrue);
      gate.complete();
      await queue.waitForIdle('tab-1');

      expect(task.status, TaskStatus.stopped);
      expect(task.iteration, 1);
      expect(task.response, 'First response');
      expect(adapter.received, hasLength(1));
      expect(queue.stop(task.id), isFalse);
    });

    test('stops a single prompt after its current response', () async {
      final gate = Completer<void>();
      adapter.gate = gate;
      final task = queue.enqueue('tab-1', 'one instruction');
      await Future<void>.delayed(const Duration(milliseconds: 20));

      expect(queue.stop(task.id), isTrue);
      gate.complete();
      await queue.waitForIdle('tab-1');

      expect(task.status, TaskStatus.stopped);
      expect(task.response, 'generic response');
    });

    test('allows independent tabs to execute concurrently', () async {
      final gate = Completer<void>();
      adapter.gate = gate;
      queue.enqueue('tab-1', 'first tab');
      queue.enqueue('tab-2', 'second tab');
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(adapter.received, ['first tab', 'second tab']);
      expect(adapter.maxActive, 2);
      gate.complete();
      await Future.wait([
        queue.waitForIdle('tab-1'),
        queue.waitForIdle('tab-2'),
      ]);
      expect(
        queue.tasks.every((task) => task.status == TaskStatus.completed),
        isTrue,
      );
    });

    test('blocks a prompt when a before-prompt rule fails', () async {
      final guarded = PromptQueue(
        adapterForTab: (_) => adapter,
        uriForTab: (_) => Uri.parse('https://chat.deepseek.com/'),
        beforePrompt: (_) async => throw StateError('Composer is not ready'),
      );
      final task = guarded.enqueue('tab-guarded', 'do not send');
      await guarded.waitForIdle('tab-guarded');
      expect(task.status, TaskStatus.failed);
      expect(task.error, contains('Composer is not ready'));
      expect(adapter.received, isEmpty);
      guarded.dispose();
    });

    test(
      'does not send to a different website after before-prompt rules',
      () async {
        var host = 'chat.deepseek.com';
        final guarded = PromptQueue(
          adapterForTab: (_) => adapter,
          uriForTab: (_) => Uri.parse('https://$host/'),
          beforePrompt: (_) async {
            host = 'example.com';
          },
        );
        final task = guarded.enqueue('tab-navigated', 'do not send elsewhere');
        await guarded.waitForIdle('tab-navigated');
        expect(task.status, TaskStatus.failed);
        expect(task.error, contains('navigated away'));
        expect(adapter.received, isEmpty);
        guarded.dispose();
      },
    );

    test(
      'restores pending tasks paused and resumes them in FIFO order',
      () async {
        final first = AutomationTask(
          id: 'tab-10-task-1',
          tabId: 'tab-10',
          prompt: 'first restored prompt',
        );
        final second = AutomationTask(
          id: 'tab-10-task-2',
          tabId: 'tab-10',
          prompt: 'second restored prompt',
        )..status = TaskStatus.running;
        final restored = PromptQueue(
          adapterForTab: (_) => adapter,
          uriForTab: (_) => Uri.parse('https://chat.deepseek.com/'),
        );
        addTearDown(restored.dispose);
        restored.restoreTasks([first, second]);

        expect(first.status, TaskStatus.queued);
        expect(second.status, TaskStatus.interrupted);
        expect(restored.hasPausedTasksForTab('tab-10'), isTrue);
        expect(adapter.received, isEmpty);

        restored.resumePending('tab-10');
        await restored.waitForIdle('tab-10');
        expect(adapter.received, [
          'first restored prompt',
          'second restored prompt',
        ]);
        expect(first.status, TaskStatus.completed);
        expect(second.status, TaskStatus.completed);
        expect(restored.hasPausedTasksForTab('tab-10'), isFalse);

        final third = restored.enqueue('tab-10', 'third restored prompt');
        expect(third.id, 'tab-10-task-3');
        await restored.waitForIdle('tab-10');
        expect(third.status, TaskStatus.completed);
      },
    );

    test(
      'retries an interrupted instruction only after explicit request',
      () async {
        final interrupted = AutomationTask(
          id: 'tab-11-task-1',
          tabId: 'tab-11',
          prompt: 'possibly interrupted prompt',
        )..status = TaskStatus.interrupted;
        final restored = PromptQueue(
          adapterForTab: (_) => adapter,
          uriForTab: (_) => Uri.parse('https://chat.deepseek.com/'),
        );
        addTearDown(restored.dispose);
        restored.restoreTasks([interrupted]);

        expect(adapter.received, isEmpty);
        expect(restored.retry(interrupted.id), isTrue);
        await restored.waitForIdle('tab-11');
        expect(adapter.received, ['possibly interrupted prompt']);
        expect(interrupted.status, TaskStatus.completed);
      },
    );

    test('records unsupported websites as failed tasks', () async {
      final unsupported = PromptQueue(
        adapterForTab: (_) => adapter,
        uriForTab: (_) => Uri.parse('https://example.com'),
      );
      final task = unsupported.enqueue('tab-2', 'hello');
      await unsupported.waitForIdle('tab-2');
      expect(task.status, TaskStatus.failed);
      expect(task.error, contains('No automation adapter'));
      unsupported.dispose();
    });
  });
}
