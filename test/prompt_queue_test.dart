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
  final List<String> scriptedResponses = [];
  Completer<void>? gate;
  @override
  bool supports(Uri uri) => uri.host == 'chat.deepseek.com';
  @override
  Future<String> runPrompt(String tabId, String prompt) async {
    active++;
    if (active > maxActive) maxActive = active;
    received.add(prompt);
    try {
      await gate?.future;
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
