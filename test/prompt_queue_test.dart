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
      return 'response to $prompt';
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
        expect(task.response, 'response to continue work');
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
