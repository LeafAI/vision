import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../automation/prompt_queue.dart';
import '../models/browser_tab.dart';

class BrowserSession {
  const BrowserSession({
    required this.tabs,
    required this.activeTabId,
    required this.tasks,
    this.queueLoops = const [],
  });

  final List<BrowserTab> tabs;
  final String? activeTabId;
  final List<AutomationTask> tasks;
  final List<QueueLoopRun> queueLoops;

  Map<String, dynamic> toJson() => {
    'version': 1,
    'tabs': tabs.map((tab) => tab.toSessionJson()).toList(),
    'activeTabId': activeTabId,
    'tasks': tasks.map((task) => task.toJson()).toList(),
    'queueLoops': queueLoops.map((run) => run.toJson()).toList(),
  };

  factory BrowserSession.fromJson(Map<String, dynamic> json) {
    if (json['version'] != 1) {
      throw const FormatException('Unsupported browser session version.');
    }
    final rawTabs = json['tabs'];
    final rawTasks = json['tasks'];
    final rawQueueLoops = json['queueLoops'];
    if (rawTabs is! List ||
        rawTasks is! List ||
        (rawQueueLoops != null && rawQueueLoops is! List)) {
      throw const FormatException('Invalid browser session structure.');
    }

    final tabs = rawTabs
        .whereType<Map>()
        .map(
          (tab) => BrowserTab.fromSessionJson(Map<String, dynamic>.from(tab)),
        )
        .toList();
    final tabIds = tabs.map((tab) => tab.id).toSet();
    final tasks = rawTasks
        .whereType<Map>()
        .map((task) => AutomationTask.fromJson(Map<String, dynamic>.from(task)))
        .where((task) => tabIds.contains(task.tabId))
        .toList();
    final queueLoops = (rawQueueLoops as List? ?? const [])
        .whereType<Map>()
        .map((run) => QueueLoopRun.fromJson(Map<String, dynamic>.from(run)))
        .where((run) => tabIds.contains(run.tabId))
        .toList();
    final activeTabId = json['activeTabId'];

    return BrowserSession(
      tabs: tabs,
      activeTabId: activeTabId is String && tabIds.contains(activeTabId)
          ? activeTabId
          : tabs.lastOrNull?.id,
      tasks: tasks,
      queueLoops: queueLoops,
    );
  }
}

/// Stores only local browser session state. Persisted queued instructions are
/// restored paused so an app restart can never silently submit a prompt again.
class BrowserSessionStore {
  BrowserSessionStore({String namespace = 'default'})
    : _sessionPreferenceKey = namespace == 'default'
          ? 'vision.browser.session.v1'
          : 'vision.$namespace.browser.session.v1';

  final String _sessionPreferenceKey;

  Future<BrowserSession?> load() async {
    final preferences = await SharedPreferences.getInstance();
    final encoded = preferences.getString(_sessionPreferenceKey);
    if (encoded == null || encoded.isEmpty) return null;
    final decoded = jsonDecode(encoded);
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('Browser session must be a JSON object.');
    }
    return BrowserSession.fromJson(decoded);
  }

  Future<void> save(BrowserSession session) async {
    final preferences = await SharedPreferences.getInstance();
    final tabs = session.tabs.toList();
    final tabIds = tabs.map((tab) => tab.id).toSet();
    final pending = session.tasks
        .where((task) => tabIds.contains(task.tabId))
        .where(
          (task) =>
              task.status == TaskStatus.queued ||
              task.status == TaskStatus.running ||
              task.status == TaskStatus.interrupted,
        )
        .toList();
    final terminal = session.tasks
        .where((task) => tabIds.contains(task.tabId))
        .where(
          (task) =>
              task.status == TaskStatus.completed ||
              task.status == TaskStatus.failed ||
              task.status == TaskStatus.review ||
              task.status == TaskStatus.stopped,
        )
        .toList();
    // Retain recent history for context handoff without allowing the session
    // preference to grow without bound. Never trim pending instructions.
    final retainedTasks = [
      ...terminal.skip(terminal.length > 50 ? terminal.length - 50 : 0),
      ...pending,
    ];
    final queueLoops = session.queueLoops
        .where((run) => tabIds.contains(run.tabId))
        .toList();
    final boundedSession = BrowserSession(
      tabs: tabs,
      activeTabId: tabIds.contains(session.activeTabId)
          ? session.activeTabId
          : tabs.lastOrNull?.id,
      tasks: retainedTasks,
      queueLoops: queueLoops,
    );
    final saved = await preferences.setString(
      _sessionPreferenceKey,
      jsonEncode(boundedSession.toJson()),
    );
    if (!saved) throw StateError('The browser session could not be saved.');
  }

  Future<void> clear() async {
    final preferences = await SharedPreferences.getInstance();
    await preferences.remove(_sessionPreferenceKey);
  }
}
