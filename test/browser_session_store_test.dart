import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vision/automation/prompt_queue.dart';
import 'package:vision/models/browser_tab.dart';
import 'package:vision/persistence/browser_session_store.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('BrowserSessionStore', () {
    test('round-trips tabs, active selection and task history', () async {
      final store = BrowserSessionStore();
      final tab = BrowserTab(
        id: 'tab-3',
        url: 'https://chat.deepseek.com/chat',
        title: 'DeepSeek',
        workspacePath: '/Users/test/work/apexes',
      );
      final completed =
          AutomationTask(
              id: 'tab-3-task-1',
              tabId: 'tab-3',
              prompt: 'summarize the paper',
              createdAt: DateTime.utc(2026, 12, 4),
            )
            ..status = TaskStatus.completed
            ..response = 'The paper proposes a new method.'
            ..submittedAt = DateTime.utc(2026, 12, 4, 9, 59)
            ..finishedAt = DateTime.utc(2026, 12, 4, 10);
      final queued = AutomationTask(
        id: 'tab-3-task-2',
        tabId: 'tab-3',
        prompt: 'compare it with prior work',
        delayBeforeSendSeconds: 4,
        submittedAt: DateTime.utc(2026, 12, 4, 10),
      );

      await store.save(
        BrowserSession(
          tabs: [tab],
          activeTabId: tab.id,
          tasks: [completed, queued],
        ),
      );
      final restored = await store.load();

      expect(restored, isNotNull);
      expect(restored!.tabs.single.url, tab.url);
      expect(restored.tabs.single.workspacePath, tab.workspacePath);
      expect(restored.activeTabId, tab.id);
      expect(restored.tasks, hasLength(2));
      expect(restored.tasks.first.response, completed.response);
      expect(restored.tasks.first.finishedAt, completed.finishedAt);
      expect(restored.tasks.last.status, TaskStatus.queued);
      expect(restored.tasks.last.delayBeforeSendSeconds, 4);
      expect(restored.tasks.last.submittedAt, DateTime.utc(2026, 12, 4, 10));
    });

    test('isolates persisted sessions by Vision instance profile', () async {
      final apexesStore = BrowserSessionStore(namespace: 'apexes');
      final visionStore = BrowserSessionStore(namespace: 'vision');
      final apexesTab = BrowserTab(
        id: 'tab-1',
        url: 'https://chat.deepseek.com/',
        workspacePath: '/work/apexes',
      );
      final visionTab = BrowserTab(
        id: 'tab-1',
        url: 'https://chat.deepseek.com/',
        workspacePath: '/work/vision',
      );

      await apexesStore.save(
        BrowserSession(
          tabs: [apexesTab],
          activeTabId: apexesTab.id,
          tasks: const [],
        ),
      );
      await visionStore.save(
        BrowserSession(
          tabs: [visionTab],
          activeTabId: visionTab.id,
          tasks: const [],
        ),
      );

      expect(
        (await apexesStore.load())!.tabs.single.workspacePath,
        '/work/apexes',
      );
      expect(
        (await visionStore.load())!.tabs.single.workspacePath,
        '/work/vision',
      );
      expect((await BrowserSessionStore().load()), isNull);
    });

    test('persists whole-queue loop configuration and progress', () async {
      final store = BrowserSessionStore();
      final tab = BrowserTab(id: 'tab-1', url: 'https://chat.deepseek.com/');
      final first = AutomationTask(
        id: 'tab-1-task-1',
        tabId: 'tab-1',
        prompt: 'First step',
        deferred: true,
      );
      final second = AutomationTask(
        id: 'tab-1-task-2',
        tabId: 'tab-1',
        prompt: 'Second step',
        deferred: true,
      );
      final run =
          QueueLoopRun(
              id: 'tab-1-loop-1',
              tabId: 'tab-1',
              taskIds: [first.id, second.id],
              maxRounds: 7,
              intervalSeconds: 12,
            )
            ..currentRound = 2
            ..currentTaskIndex = 1
            ..completedRounds = 1
            ..delayPending = true
            ..nextMessageNotBefore = DateTime.utc(2026, 12, 4, 10, 1)
            ..status = QueueLoopStatus.running;

      await store.save(
        BrowserSession(
          tabs: [tab],
          activeTabId: tab.id,
          tasks: [first, second],
          queueLoops: [run],
        ),
      );
      final restored = await store.load();
      final saved = restored!.queueLoops.single;

      expect(saved.maxRounds, 7);
      expect(saved.intervalSeconds, 12);
      expect(saved.taskIds, [first.id, second.id]);
      expect(saved.currentRound, 2);
      expect(saved.currentTaskIndex, 1);
      expect(saved.completedRounds, 1);
      expect(saved.delayPending, isTrue);
      expect(saved.nextMessageNotBefore, DateTime.utc(2026, 12, 4, 10, 1));
      expect(saved.status, QueueLoopStatus.running);
      expect(restored.tasks.every((task) => task.deferred), isTrue);
    });

    test('persists loop task settings and iteration history', () async {
      final store = BrowserSessionStore();
      final tab = BrowserTab(id: 'tab-1', url: 'https://chat.deepseek.com/');
      final task =
          AutomationTask(
              id: 'tab-1-task-1',
              tabId: 'tab-1',
              prompt: 'Improve the codebase',
              mode: TaskMode.loop,
              acceptanceCriteria: 'All tests pass',
              maxIterations: 4,
            )
            ..iteration = 2
            ..iterationResponses.addAll(['First pass', 'Second pass'])
            ..status = TaskStatus.stopped
            ..stopRequested = true;

      await store.save(
        BrowserSession(tabs: [tab], activeTabId: tab.id, tasks: [task]),
      );
      final restored = await store.load();
      final saved = restored!.tasks.single;

      expect(saved.mode, TaskMode.loop);
      expect(saved.acceptanceCriteria, 'All tests pass');
      expect(saved.maxIterations, 4);
      expect(saved.iteration, 2);
      expect(saved.iterationResponses, ['First pass', 'Second pass']);
      expect(saved.status, TaskStatus.stopped);
      expect(saved.stopRequested, isTrue);
    });

    test(
      'strips URL credentials and ignores instructions for closed tabs',
      () async {
        final store = BrowserSessionStore();
        final tab = BrowserTab(
          id: 'tab-1',
          url: 'https://user:secret@example.com/private',
        );
        final orphanTask = AutomationTask(
          id: 'tab-2-task-1',
          tabId: 'tab-2',
          prompt: 'belongs to a closed tab',
        );

        await store.save(
          BrowserSession(tabs: [tab], activeTabId: tab.id, tasks: [orphanTask]),
        );
        final restored = await store.load();

        expect(restored!.tabs.single.url, 'https://example.com/private');
        expect(restored.tasks, isEmpty);
      },
    );

    test(
      'migrates WebView number-cast failures to interrupted to prevent duplicates',
      () async {
        final store = BrowserSessionStore();
        final tab = BrowserTab(
          id: 'tab-1',
          url: 'https://chat.deepseek.com/a/chat/example',
        );
        final task =
            AutomationTask(
                id: 'tab-1-task-1',
                tabId: 'tab-1',
                prompt: 'continue the analysis',
              )
              ..status = TaskStatus.failed
              ..error =
                  "type 'double' is not a subtype of type 'int?' in type cast";

        await store.save(
          BrowserSession(tabs: [tab], activeTabId: tab.id, tasks: [task]),
        );
        final restored = await store.load();

        expect(restored!.tasks.single.status, TaskStatus.interrupted);
        expect(
          restored.tasks.single.error,
          contains('may already have been sent'),
        );
        expect(restored.tasks.single.error, contains('avoid a duplicate'));
      },
    );

    test(
      'retains at most 50 completed tasks but never trims pending work',
      () async {
        final store = BrowserSessionStore();
        final tab = BrowserTab(id: 'tab-1', url: 'https://example.com');
        final tasks = List.generate(60, (index) {
          return AutomationTask(
            id: 'tab-1-task-${index + 1}',
            tabId: 'tab-1',
            prompt: 'completed $index',
          )..status = TaskStatus.completed;
        });
        final pending = List.generate(55, (index) {
          return AutomationTask(
            id: 'tab-1-task-${index + 61}',
            tabId: 'tab-1',
            prompt: 'pending $index',
          );
        });

        await store.save(
          BrowserSession(
            tabs: [tab],
            activeTabId: tab.id,
            tasks: [...tasks, ...pending],
          ),
        );
        final restored = await store.load();

        expect(restored!.tasks, hasLength(105));
        expect(
          restored.tasks.where((task) => task.status == TaskStatus.completed),
          hasLength(50),
        );
        expect(
          restored.tasks.where((task) => task.status == TaskStatus.queued),
          hasLength(55),
        );
      },
    );
  });
}
