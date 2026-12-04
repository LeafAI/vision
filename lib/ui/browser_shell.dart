import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_inappwebview_forge/flutter_inappwebview_forge.dart';

import '../automation/browser_automation_service.dart';
import '../automation/browser_rules.dart';
import '../automation/deepseek_adapter.dart';
import '../automation/prompt_queue.dart';
import '../browser/browser_tab_manager.dart';
import '../models/browser_tab.dart';
import '../persistence/browser_session_store.dart';
import '../workspace/instance_config.dart';

class BrowserShell extends StatefulWidget {
  const BrowserShell({required this.instanceConfig, super.key});

  final VisionInstanceConfig instanceConfig;
  @override
  State<BrowserShell> createState() => _BrowserShellState();
}

class _BrowserShellState extends State<BrowserShell> {
  late final BrowserTabManager _tabs;
  late final WorkspaceService _workspaceService;
  late final BrowserAutomationService _automation;
  late final DeepSeekAdapter _deepSeek;
  late final PromptQueue _queue;
  late final BrowserRuleStore _ruleStore;
  late final BrowserRuleEngine _ruleEngine;
  late final BrowserSessionStore _sessionStore;
  final TextEditingController _addressController = TextEditingController();
  final TextEditingController _promptController = TextEditingController();
  Timer? _sessionSaveTimer;
  Future<void> _sessionSaveTail = Future<void>.value();
  bool _sessionReady = false;
  bool _loopMode = true;
  final TextEditingController _loopRoundsController = TextEditingController(
    text: '5',
  );
  final TextEditingController _loopIntervalController = TextEditingController(
    text: '0',
  );
  List<BrowserRule> _rules = [];
  String? _notice;
  String? _lastSyncedTabId;
  String? _lastSyncedUrl;

  @override
  void initState() {
    super.initState();
    _workspaceService = const WorkspaceService();
    _tabs = BrowserTabManager(createInitialTab: false);
    _automation = BrowserAutomationService(_tabs);
    _deepSeek = DeepSeekAdapter(_automation);
    _ruleStore = BrowserRuleStore(namespace: widget.instanceConfig.profileId);
    _ruleEngine = BrowserRuleEngine(_automation);
    _sessionStore = BrowserSessionStore(
      namespace: widget.instanceConfig.profileId,
    );
    _queue = PromptQueue(
      adapterForTab: (_) => _deepSeek,
      uriForTab: (id) {
        final url = _tabs.tabById(id)?.url;
        return url == null ? null : Uri.tryParse(url);
      },
      beforePrompt: (id) => _runRules(id, RuleTrigger.beforePrompt),
    );
    _tabs.addListener(_syncAddress);
    unawaited(_loadRules());
    unawaited(_restoreSession());
  }

  Future<void> _restoreSession() async {
    try {
      final session = await _sessionStore.load();
      if (!mounted) return;
      if (session == null) {
        _tabs.openTab(defaultBrowserUrl);
      } else {
        _tabs.restoreSession(session.tabs, session.activeTabId);
        _queue.restoreTasks(session.tasks);
        _queue.restoreQueueLoops(session.queueLoops);
        final paused = _tabs.tabs.fold<int>(
          0,
          (count, tab) => count + _queue.pausedTaskCountForTab(tab.id),
        );
        final interruptedLoops = _queue.queueLoops
            .where((run) => run.status == QueueLoopStatus.interrupted)
            .length;
        _notice = interruptedLoops > 0
            ? 'Restored ${_tabs.tabs.length} tab(s). $interruptedLoops queue loop(s) were interrupted. Inspect the current DeepSeek response before restarting to avoid duplicate prompts.'
            : paused == 0
            ? 'Restored ${_tabs.tabs.length} browser tab(s).'
            : 'Restored ${_tabs.tabs.length} tab(s). $paused queued instruction(s) are paused; resume when ready.';
      }
      if (widget.instanceConfig.nativeWorkspaceSupported) {
        for (final tab in _tabs.tabs) {
          try {
            final restoredWorkspace = await _workspaceService.restoreWorkspace(
              tab.id,
            );
            _tabs.updateWorkspace(tab.id, restoredWorkspace);
            if (tab.workspacePath != null && restoredWorkspace == null) {
              _notice =
                  'Workspace access for ${tab.displayTitle} needs to be selected again.';
            }
          } catch (error) {
            // A stale or revoked folder permission must not discard the saved
            // browser tabs, prompts, or queue progress.
            _tabs.updateWorkspace(tab.id, null);
            _notice = 'Could not restore a tab workspace: $error';
          }
        }
      }
      if (widget.instanceConfig.profileId != 'default' &&
          !widget.instanceConfig.webStorageIsolationSupported) {
        _notice =
            'This macOS version does not support isolated WebKit profiles. Upgrade to macOS 14 or later to isolate browser storage between Vision instances.';
      }
      final activeTab = _tabs.activeTab;
      if (activeTab != null &&
          activeTab.workspacePath == null &&
          widget.instanceConfig.launchWorkspacePath != null &&
          widget.instanceConfig.nativeWorkspaceSupported) {
        try {
          final selectedWorkspace = await _workspaceService.chooseWorkspace(
            tabId: activeTab.id,
            initialPath: widget.instanceConfig.launchWorkspacePath,
          );
          if (selectedWorkspace != null) {
            _tabs.updateWorkspace(activeTab.id, selectedWorkspace);
          }
        } catch (error) {
          _notice = 'Could not authorize the startup workspace: $error';
        }
      }
    } catch (error) {
      if (!mounted) return;
      _tabs.openTab(defaultBrowserUrl);
      _notice = 'Could not restore the previous browser session: $error';
    }
    if (!mounted) return;
    _tabs.addListener(_scheduleSessionSave);
    _queue.addListener(_scheduleSessionSave);
    _syncAddress();
    if (mounted) setState(() => _sessionReady = true);
    _scheduleSessionSave();
  }

  void _scheduleSessionSave() {
    if (!_sessionReady) return;
    _sessionSaveTimer?.cancel();
    _sessionSaveTimer = Timer(
      const Duration(milliseconds: 400),
      () => unawaited(_saveSessionNow()),
    );
  }

  Future<void> _saveSessionNow() {
    final snapshot = BrowserSession(
      tabs: _tabs.tabs,
      activeTabId: _tabs.activeTabId,
      tasks: _queue.tasks,
      queueLoops: _queue.queueLoops,
    );
    final save = _sessionSaveTail
        .catchError((Object _) {})
        .then((_) => _sessionStore.save(snapshot));
    _sessionSaveTail = save.catchError((Object error) {
      _showNotice('Could not save browser session: $error');
    });
    return _sessionSaveTail;
  }

  Future<void> _loadRules() async {
    try {
      final rules = await _ruleStore.load();
      if (mounted) setState(() => _rules = rules);
    } catch (error) {
      _showNotice('Could not load browser rules: $error');
    }
  }

  void _syncAddress() {
    final tab = _tabs.activeTab;
    if (tab == null) return;
    if (_lastSyncedTabId != tab.id || _lastSyncedUrl != tab.url) {
      _lastSyncedTabId = tab.id;
      _lastSyncedUrl = tab.url;
      _addressController.text = tab.url;
    }
  }

  @override
  void dispose() {
    _sessionSaveTimer?.cancel();
    if (_sessionReady) unawaited(_saveSessionNow());
    _tabs.removeListener(_syncAddress);
    _tabs.removeListener(_scheduleSessionSave);
    _queue.removeListener(_scheduleSessionSave);
    _tabs.dispose();
    _queue.dispose();
    _addressController.dispose();
    _promptController.dispose();
    _loopRoundsController.dispose();
    _loopIntervalController.dispose();
    super.dispose();
  }

  void _showNotice(String message) {
    if (!mounted) return;
    setState(() => _notice = message);
  }

  Future<void> _chooseWorkspace(String tabId) async {
    final tab = _tabs.tabById(tabId);
    if (tab == null) return;
    try {
      final path = await _workspaceService.chooseWorkspace(
        tabId: tabId,
        initialPath: tab.workspacePath,
      );
      if (path == null || !mounted) return;
      _tabs.updateWorkspace(tabId, path);
      _showNotice('Workspace for this tab set to $path');
    } catch (error) {
      _showNotice('Could not set the tab workspace: $error');
    }
  }

  Future<void> _closeTab(String tabId) async {
    if (_tabs.tabById(tabId)?.workspacePath != null) {
      try {
        await _workspaceService.clearWorkspace(tabId);
      } catch (error) {
        _showNotice('Could not release the tab workspace: $error');
      }
    }
    _tabs.closeTab(tabId);
  }

  Future<void> _clearWorkspace(String tabId) async {
    try {
      await _workspaceService.clearWorkspace(tabId);
      _tabs.updateWorkspace(tabId, null);
      _showNotice('The tab workspace has been cleared.');
    } catch (error) {
      _showNotice('Could not clear the tab workspace: $error');
    }
  }

  String _workspaceLabel(String? path) {
    if (path == null || path.isEmpty) return 'Set workdir';
    final normalized = path.replaceAll('\\', '/');
    final name = normalized
        .split('/')
        .where((part) => part.isNotEmpty)
        .lastOrNull;
    return name ?? path;
  }

  Future<void> _navigate() async {
    try {
      await _tabs.navigate(_addressController.text);
      if (mounted) FocusScope.of(context).unfocus();
    } on FormatException catch (error) {
      _showNotice(error.message.toString());
    } catch (error) {
      _showNotice('Navigation failed: $error');
    }
  }

  Future<void> _submitPrompt() async {
    final tab = _tabs.activeTab;
    final prompt = _promptController.text.trim();
    if (tab == null || prompt.isEmpty) return;
    final uri = Uri.tryParse(tab.url);
    if (uri == null || !_deepSeek.supports(uri)) {
      _showNotice(
        'Prompt automation is currently enabled on DeepSeek tabs. Additional website adapters can be added independently.',
      );
      return;
    }
    try {
      if (_loopMode) {
        _queue.enqueueDeferred(tab.id, prompt);
      } else {
        final intervalSeconds = int.tryParse(
          _loopIntervalController.text.trim(),
        );
        if (intervalSeconds == null || intervalSeconds < 0) {
          _showNotice(
            'Enter zero or a positive whole number for the message interval.',
          );
          return;
        }
        _queue.enqueue(tab.id, prompt, intervalSeconds: intervalSeconds);
      }
      _promptController.clear();
      FocusScope.of(context).unfocus();
    } catch (error) {
      _showNotice('Could not enqueue prompt: $error');
    }
  }

  Future<void> _resumeQueueLoop(String runId) async {
    try {
      final resumed = await _queue.resumeQueueLoop(runId);
      if (resumed) {
        _showNotice('Resumed the queue loop from the next unsent message.');
      } else {
        _showNotice('This queue loop is no longer in a resumable state.');
      }
    } catch (error) {
      _showNotice('Could not resume queue loop: $error');
    }
  }

  Future<void> _restartQueueLoop(String runId) async {
    try {
      final restarted = await _queue.restartQueueLoop(runId);
      if (restarted) {
        _showNotice(
          'Restarted the completed queue loop from the first message.',
        );
      } else {
        _showNotice('This completed queue loop can no longer be restarted.');
      }
    } catch (error) {
      _showNotice('Could not restart the queue loop: $error');
    }
  }

  void _startQueueLoop(String tabId) {
    final maxRounds = int.tryParse(_loopRoundsController.text.trim());
    if (maxRounds == null || maxRounds < 1) {
      _showNotice('Enter a positive whole number for maximum queue rounds.');
      return;
    }
    final intervalSeconds = int.tryParse(_loopIntervalController.text.trim());
    if (intervalSeconds == null || intervalSeconds < 0) {
      _showNotice(
        'Enter zero or a positive whole number for the message interval.',
      );
      return;
    }
    try {
      final run = _queue.startQueueLoop(
        tabId,
        maxRounds: maxRounds,
        intervalSeconds: intervalSeconds,
      );
      _showNotice(
        'Started ${run.taskIds.length} queued instruction(s) for ${run.maxRounds} round(s), with a ${run.intervalSeconds}s pause after each reply.',
      );
    } catch (error) {
      _showNotice('Could not start queue loop: $error');
    }
  }

  Future<void> _editQueuedTask(AutomationTask task) async {
    final controller = TextEditingController(text: task.prompt);
    final updatedPrompt = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Edit queue message'),
        content: SizedBox(
          width: 440,
          child: TextField(
            controller: controller,
            autofocus: true,
            minLines: 2,
            maxLines: 8,
            decoration: const InputDecoration(
              hintText: 'Instruction to send in each queue round',
              border: OutlineInputBorder(),
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(controller.text),
            child: const Text('Save'),
          ),
        ],
      ),
    );
    controller.dispose();
    if (!mounted || updatedPrompt == null) return;
    if (!_queue.editQueuedTask(task.id, updatedPrompt)) {
      _showNotice(
        'This message can no longer be edited because its queue loop has started.',
      );
    }
  }

  Future<void> _runRules(String tabId, RuleTrigger trigger) async {
    final tab = _tabs.tabById(tabId);
    if (tab == null) return;
    final uri = Uri.tryParse(tab.url);
    if (uri == null) return;
    try {
      final outputs = await _ruleEngine.run(
        tabId: tabId,
        uri: uri,
        trigger: trigger,
        rules: _rules,
      );
      if (outputs.isNotEmpty) {
        _showNotice(outputs.join('\n').characters.take(500).toString());
      }
    } catch (error) {
      _showNotice('Browser rule failed: $error');
      if (trigger == RuleTrigger.beforePrompt) rethrow;
    }
  }

  Future<void> _editRules() async {
    final controller = TextEditingController(
      text: JsonEncoder.withIndent(
        '  ',
      ).convert(_rules.map((rule) => rule.toJson()).toList()),
    );
    final rules = await showDialog<List<BrowserRule>>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Browser rules'),
        content: SizedBox(
          width: 680,
          height: 460,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'Rules are JSON and run on matching page loads or before prompts. Supported actions: click, fill, waitFor, readText.',
                style: TextStyle(color: Colors.white70, fontSize: 12),
              ),
              const SizedBox(height: 12),
              Expanded(
                child: TextField(
                  controller: controller,
                  expands: true,
                  minLines: null,
                  maxLines: null,
                  textAlignVertical: TextAlignVertical.top,
                  style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
                  decoration: const InputDecoration(
                    border: OutlineInputBorder(),
                    hintText:
                        '[{"id":"ready","name":"Wait for composer","hosts":["chat.deepseek.com"],"trigger":"beforePrompt","actions":[{"type":"waitFor","selector":"textarea","timeoutMs":15000}]}]',
                  ),
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () {
              try {
                final decoded = jsonDecode(controller.text) as List<dynamic>;
                final parsed = decoded
                    .map(
                      (item) =>
                          BrowserRule.fromJson(item as Map<String, dynamic>),
                    )
                    .toList();
                Navigator.pop(dialogContext, parsed);
              } catch (error) {
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(content: Text('Invalid rules JSON: $error')),
                );
              }
            },
            child: const Text('Save rules'),
          ),
        ],
      ),
    );
    controller.dispose();
    if (rules == null) return;
    try {
      await _ruleStore.save(rules);
      if (mounted) setState(() => _rules = rules);
      _showNotice('${rules.length} browser rule(s) saved.');
    } catch (error) {
      _showNotice('Could not save rules: $error');
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    body: !_sessionReady
        ? const Center(child: CircularProgressIndicator())
        : SafeArea(
            child: Column(
              children: [
                _buildTabBar(),
                _buildNavigationBar(),
                if (_notice != null) _buildNotice(),
                Expanded(child: _buildWebViews()),
                _buildPromptWorkspace(),
              ],
            ),
          ),
  );

  Widget _buildTabBar() => AnimatedBuilder(
    animation: _tabs,
    builder: (context, _) => Container(
      height: 46,
      padding: const EdgeInsets.symmetric(horizontal: 8),
      decoration: const BoxDecoration(
        color: Color(0xFF171A21),
        border: Border(bottom: BorderSide(color: Color(0xFF292D36))),
      ),
      child: Row(
        children: [
          Expanded(
            child: ListView.builder(
              scrollDirection: Axis.horizontal,
              itemCount: _tabs.tabs.length,
              itemBuilder: (context, index) {
                final tab = _tabs.tabs[index];
                final selected = tab.id == _tabs.activeTabId;
                return Padding(
                  padding: const EdgeInsets.only(right: 4, top: 5, bottom: 5),
                  child: InkWell(
                    borderRadius: BorderRadius.circular(7),
                    onTap: () => _tabs.selectTab(tab.id),
                    child: Container(
                      width: 190,
                      padding: const EdgeInsets.only(left: 10, right: 4),
                      decoration: BoxDecoration(
                        color: selected
                            ? const Color(0xFF292E3A)
                            : Colors.transparent,
                        borderRadius: BorderRadius.circular(7),
                        border: Border.all(
                          color: selected
                              ? const Color(0xFF3B465D)
                              : Colors.transparent,
                        ),
                      ),
                      child: Row(
                        children: [
                          Icon(
                            tab.isLoading ? Icons.public : Icons.language,
                            size: 15,
                            color: selected
                                ? const Color(0xFF8FAEFF)
                                : Colors.white54,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              tab.displayTitle,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 12,
                                color: selected ? Colors.white : Colors.white70,
                              ),
                            ),
                          ),
                          InkWell(
                            borderRadius: BorderRadius.circular(4),
                            onTap: () => unawaited(_closeTab(tab.id)),
                            child: const Padding(
                              padding: EdgeInsets.all(4),
                              child: Icon(
                                Icons.close,
                                size: 13,
                                color: Colors.white60,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
          IconButton(
            onPressed: () => _tabs.openTab(),
            icon: const Icon(Icons.add, size: 20),
            tooltip: 'New tab',
            visualDensity: VisualDensity.compact,
          ),
          if (widget.instanceConfig.profileId != 'default') ...[
            const SizedBox(width: 8),
            Tooltip(
              message: 'Isolated Vision instance profile',
              child: Text(
                widget.instanceConfig.profileName,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 11, color: Colors.white54),
              ),
            ),
            const SizedBox(width: 8),
          ],
        ],
      ),
    ),
  );

  Widget _buildNavigationBar() => AnimatedBuilder(
    animation: _tabs,
    builder: (context, _) {
      final tab = _tabs.activeTab;
      return Container(
        height: 54,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
        color: const Color(0xFF1C2029),
        child: Row(
          children: [
            IconButton(
              onPressed: tab?.canGoBack == true ? () => _tabs.goBack() : null,
              icon: const Icon(Icons.arrow_back, size: 19),
              tooltip: 'Back',
              visualDensity: VisualDensity.compact,
            ),
            IconButton(
              onPressed: tab?.canGoForward == true
                  ? () => _tabs.goForward()
                  : null,
              icon: const Icon(Icons.arrow_forward, size: 19),
              tooltip: 'Forward',
              visualDensity: VisualDensity.compact,
            ),
            IconButton(
              onPressed: () => _tabs.reload(),
              icon: const Icon(Icons.refresh, size: 19),
              tooltip: 'Reload',
              visualDensity: VisualDensity.compact,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: TextField(
                controller: _addressController,
                onSubmitted: (_) => _navigate(),
                keyboardType: TextInputType.url,
                style: const TextStyle(fontSize: 13),
                decoration: InputDecoration(
                  isDense: true,
                  filled: true,
                  fillColor: const Color(0xFF11141B),
                  hintText: 'Search or enter website address',
                  prefixIcon: const Icon(Icons.language, size: 16),
                  contentPadding: const EdgeInsets.symmetric(vertical: 11),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(20),
                    borderSide: BorderSide.none,
                  ),
                ),
              ),
            ),
            const SizedBox(width: 6),
            if (widget.instanceConfig.nativeWorkspaceSupported) ...[
              PopupMenuButton<String>(
                tooltip: tab?.workspacePath ?? 'Set a workspace for this tab',
                onSelected: (value) {
                  if (tab == null) return;
                  if (value == 'choose') {
                    unawaited(_chooseWorkspace(tab.id));
                  } else if (value == 'clear') {
                    unawaited(_clearWorkspace(tab.id));
                  }
                },
                itemBuilder: (context) => [
                  PopupMenuItem(
                    value: 'choose',
                    child: Text(
                      tab?.workspacePath == null
                          ? 'Choose tab workspace…'
                          : 'Change tab workspace…',
                    ),
                  ),
                  if (tab?.workspacePath != null)
                    const PopupMenuItem(
                      value: 'clear',
                      child: Text('Clear tab workspace'),
                    ),
                ],
                child: Container(
                  constraints: const BoxConstraints(maxWidth: 138),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 6,
                  ),
                  decoration: BoxDecoration(
                    color: const Color(0xFF11141B),
                    borderRadius: BorderRadius.circular(16),
                    border: Border.all(color: const Color(0xFF343A47)),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(
                        Icons.folder_open,
                        size: 15,
                        color: Color(0xFF9BB3FF),
                      ),
                      const SizedBox(width: 5),
                      Flexible(
                        child: Text(
                          _workspaceLabel(tab?.workspacePath),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 11),
                        ),
                      ),
                      const Icon(
                        Icons.arrow_drop_down,
                        size: 15,
                        color: Colors.white54,
                      ),
                    ],
                  ),
                ),
              ),
            ],
            const SizedBox(width: 4),
            IconButton(
              onPressed: _editRules,
              icon: const Icon(Icons.rule, size: 20),
              tooltip: 'Browser rules',
            ),
            const SizedBox(width: 3),
            Text(
              '${_rules.length} rules',
              style: const TextStyle(fontSize: 11, color: Colors.white54),
            ),
          ],
        ),
      );
    },
  );

  Widget _buildNotice() => Material(
    color: const Color(0xFF353044),
    child: InkWell(
      onTap: () => setState(() => _notice = null),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
        child: Row(
          children: [
            const Icon(Icons.info_outline, size: 15, color: Color(0xFFC3B4FF)),
            const SizedBox(width: 8),
            Expanded(
              child: Text(_notice!, style: const TextStyle(fontSize: 12)),
            ),
            const Icon(Icons.close, size: 14, color: Colors.white54),
          ],
        ),
      ),
    ),
  );

  Widget _buildWebViews() => AnimatedBuilder(
    animation: _tabs,
    builder: (context, _) {
      final tabs = _tabs.tabs;
      final activeIndex = tabs.indexWhere((tab) => tab.id == _tabs.activeTabId);
      if (tabs.isEmpty || activeIndex < 0) return const SizedBox.shrink();
      return IndexedStack(
        index: activeIndex,
        children: tabs.map(_buildWebView).toList(),
      );
    },
  );

  Widget _buildWebView(BrowserTab tab) => Stack(
    children: [
      InAppWebView(
        key: ValueKey(tab.id),
        windowId: tab.windowId,
        initialUrlRequest: URLRequest(url: WebUri(tab.url)),
        initialSettings: InAppWebViewSettings(
          containerId: widget.instanceConfig.webContainerId,
          javaScriptEnabled: true,
          useShouldOverrideUrlLoading: true,
          mediaPlaybackRequiresUserGesture: true,
          supportMultipleWindows: true,
          javaScriptCanOpenWindowsAutomatically: true,
          transparentBackground: false,
        ),
        onWebViewCreated: (controller) =>
            _tabs.attachController(tab.id, controller),
        onCreateWindow: (controller, action) async {
          try {
            final url = action.request.url?.toString() ?? 'about:blank';
            _tabs.openPopupTab(url, windowId: action.windowId);
            return true;
          } on FormatException {
            _showNotice('This site tried to open an unsupported URL scheme.');
            return false;
          }
        },
        onCloseWindow: (controller) {
          final popupTabId = _tabs.tabIdForController(controller);
          if (popupTabId != null) unawaited(_closeTab(popupTabId));
        },
        onLoadStart: (controller, url) => _tabs.updateTab(
          tab.id,
          url: url?.toString(),
          isLoading: true,
          progress: 0,
          clearError: true,
        ),
        onProgressChanged: (controller, progress) =>
            _tabs.updateTab(tab.id, progress: progress),
        onTitleChanged: (controller, title) =>
            _tabs.updateTab(tab.id, title: title),
        onLoadStop: (controller, url) async {
          final actualUrl = url?.toString() ?? tab.url;
          _tabs.updateTab(
            tab.id,
            url: actualUrl,
            isLoading: false,
            progress: 100,
          );
          await _tabs.refreshNavigationState(tab.id);
          await _runRules(tab.id, RuleTrigger.pageLoaded);
        },
        onUpdateVisitedHistory: (controller, url, isReload) {
          if (url != null) {
            _tabs.updateTab(tab.id, url: url.toString());
            unawaited(_tabs.refreshNavigationState(tab.id));
          }
        },
        onReceivedError: (controller, request, error) {
          if (request.isForMainFrame == true) {
            _tabs.updateTab(tab.id, isLoading: false, error: error.description);
          }
        },
        shouldOverrideUrlLoading: (controller, action) async {
          final uri = action.request.url;
          if (uri == null || (uri.scheme != 'https' && uri.scheme != 'http')) {
            return NavigationActionPolicy.CANCEL;
          }
          return NavigationActionPolicy.ALLOW;
        },
      ),
      if (tab.isLoading && tab.progress < 100)
        Align(
          alignment: Alignment.topCenter,
          child: LinearProgressIndicator(
            value: tab.progress == 0 ? null : tab.progress / 100,
            minHeight: 2,
            backgroundColor: Colors.transparent,
          ),
        ),
      if (tab.error != null)
        Positioned(
          left: 16,
          right: 16,
          bottom: 16,
          child: Material(
            color: const Color(0xFF3B2630),
            borderRadius: BorderRadius.circular(8),
            child: Padding(
              padding: const EdgeInsets.all(10),
              child: Text(
                'Page error: ${tab.error}',
                style: const TextStyle(fontSize: 12),
              ),
            ),
          ),
        ),
    ],
  );

  Widget _buildPromptWorkspace() => Container(
    height: 218,
    decoration: const BoxDecoration(
      color: Color(0xFF191D25),
      border: Border(top: BorderSide(color: Color(0xFF303643))),
    ),
    child: Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 7, 14, 3),
          child: Row(
            children: [
              const Icon(
                Icons.auto_awesome,
                size: 16,
                color: Color(0xFF9BB3FF),
              ),
              const SizedBox(width: 8),
              const Text(
                'Instruction queue',
                style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
              ),
              const SizedBox(width: 8),
              const Text(
                'Sequential per tab',
                style: TextStyle(fontSize: 11, color: Colors.white54),
              ),
              const SizedBox(width: 10),
              const Text(
                'Loop queue',
                style: TextStyle(fontSize: 11, color: Colors.white70),
              ),
              Transform.scale(
                scale: 0.75,
                child: Switch(
                  value: _loopMode,
                  onChanged: (value) => setState(() => _loopMode = value),
                  materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
              ),
              if (_loopMode) ...[
                const Text(
                  'Max rounds',
                  style: TextStyle(fontSize: 11, color: Colors.white70),
                ),
                const SizedBox(width: 5),
                SizedBox(
                  width: 66,
                  child: TextField(
                    controller: _loopRoundsController,
                    keyboardType: TextInputType.number,
                    inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                    textAlign: TextAlign.center,
                    style: const TextStyle(fontSize: 12, color: Colors.white),
                    decoration: const InputDecoration(
                      hintText: '5',
                      hintStyle: TextStyle(color: Colors.white38),
                      isDense: true,
                      contentPadding: EdgeInsets.symmetric(
                        horizontal: 7,
                        vertical: 8,
                      ),
                      border: OutlineInputBorder(),
                    ),
                  ),
                ),
              ],
              const SizedBox(width: 8),
              const Tooltip(
                message:
                    'Wait this many seconds after the previous DeepSeek reply before sending the next queued message.',
                child: Text(
                  'Delay (s)',
                  style: TextStyle(fontSize: 11, color: Colors.white70),
                ),
              ),
              const SizedBox(width: 5),
              SizedBox(
                width: 56,
                child: TextField(
                  controller: _loopIntervalController,
                  keyboardType: TextInputType.number,
                  inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                  textAlign: TextAlign.center,
                  style: const TextStyle(fontSize: 12, color: Colors.white),
                  decoration: const InputDecoration(
                    hintText: '0',
                    hintStyle: TextStyle(color: Colors.white38),
                    isDense: true,
                    contentPadding: EdgeInsets.symmetric(
                      horizontal: 7,
                      vertical: 8,
                    ),
                    border: OutlineInputBorder(),
                  ),
                ),
              ),
              const Spacer(),
              AnimatedBuilder(
                animation: Listenable.merge([_tabs, _queue]),
                builder: (context, _) {
                  final tabId = _tabs.activeTabId;
                  if (tabId == null) return const SizedBox.shrink();
                  final tasks = _queue.tasks.where(
                    (task) => task.tabId == tabId,
                  );
                  final pendingCount = tasks
                      .where(
                        (task) =>
                            task.status == TaskStatus.queued ||
                            task.status == TaskStatus.running ||
                            task.status == TaskStatus.interrupted,
                      )
                      .length;
                  final run = _queue.latestQueueLoopForTab(tabId);
                  return Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        '$pendingCount pending',
                        style: const TextStyle(
                          fontSize: 11,
                          color: Colors.white54,
                        ),
                      ),
                      if (run?.status == QueueLoopStatus.running ||
                          run?.status == QueueLoopStatus.queued) ...[
                        const SizedBox(width: 8),
                        Text(
                          'Round ${run!.completedRounds + 1}/${run.maxRounds} · ${run.intervalSeconds}s pause',
                          style: const TextStyle(
                            fontSize: 11,
                            color: Color(0xFF9BB3FF),
                          ),
                        ),
                        if (run.delayPending) ...[
                          const SizedBox(width: 8),
                          Text(
                            'Waiting ${run.intervalSeconds}s after reply',
                            style: const TextStyle(
                              fontSize: 11,
                              color: Color(0xFFE5B978),
                            ),
                          ),
                        ],
                        if (run.stopRequested) ...[
                          const SizedBox(width: 8),
                          const Text(
                            'Pausing…',
                            style: TextStyle(
                              fontSize: 11,
                              color: Color(0xFFE5B978),
                            ),
                          ),
                          const IconButton(
                            onPressed: null,
                            icon: Icon(Icons.hourglass_top, size: 16),
                            tooltip: 'Waiting for the current response',
                            visualDensity: VisualDensity.compact,
                            constraints: BoxConstraints.tightFor(
                              width: 26,
                              height: 26,
                            ),
                          ),
                        ] else
                          IconButton(
                            onPressed: () => _queue.pauseQueueLoop(run.id),
                            icon: const Icon(
                              Icons.pause_circle_outline,
                              size: 16,
                            ),
                            tooltip: 'Pause queue loop after current response',
                            visualDensity: VisualDensity.compact,
                            constraints: const BoxConstraints.tightFor(
                              width: 26,
                              height: 26,
                            ),
                          ),
                      ] else if (run?.status == QueueLoopStatus.paused) ...[
                        const SizedBox(width: 8),
                        Text(
                          'Paused · Round ${run!.completedRounds + 1}/${run.maxRounds}',
                          style: const TextStyle(
                            fontSize: 11,
                            color: Color(0xFFE5B978),
                          ),
                        ),
                        TextButton.icon(
                          onPressed: () => _resumeQueueLoop(run.id),
                          icon: const Icon(Icons.play_arrow, size: 14),
                          label: const Text('Resume'),
                          style: TextButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                            padding: const EdgeInsets.symmetric(horizontal: 8),
                            textStyle: const TextStyle(fontSize: 11),
                          ),
                        ),
                      ] else if (run?.status ==
                          QueueLoopStatus.interrupted) ...[
                        const SizedBox(width: 8),
                        const Tooltip(
                          message:
                              'The current prompt may have been submitted without a confirmed response. Inspect DeepSeek before manually retrying to avoid duplicates.',
                          child: Icon(
                            Icons.warning_amber_rounded,
                            size: 16,
                            color: Color(0xFFE5B978),
                          ),
                        ),
                      ] else if (run?.status == QueueLoopStatus.completed &&
                          _loopMode) ...[
                        const SizedBox(width: 8),
                        Text(
                          'Completed · ${run!.completedRounds}/${run.maxRounds} rounds',
                          style: const TextStyle(
                            fontSize: 11,
                            color: Colors.white54,
                          ),
                        ),
                        TextButton.icon(
                          onPressed: () => _restartQueueLoop(run.id),
                          icon: const Icon(Icons.replay, size: 14),
                          label: const Text('Restart'),
                          style: TextButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                            padding: const EdgeInsets.symmetric(horizontal: 8),
                            textStyle: const TextStyle(fontSize: 11),
                          ),
                        ),
                        if (_queue.hasQueuedTasksForTab(tabId))
                          TextButton.icon(
                            onPressed: () => _startQueueLoop(tabId),
                            icon: const Icon(Icons.play_arrow, size: 14),
                            label: const Text('Start new'),
                            style: TextButton.styleFrom(
                              visualDensity: VisualDensity.compact,
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                              ),
                              textStyle: const TextStyle(fontSize: 11),
                            ),
                          ),
                      ] else if (_loopMode &&
                          _queue.hasQueuedTasksForTab(tabId))
                        TextButton.icon(
                          onPressed: () => _startQueueLoop(tabId),
                          icon: const Icon(Icons.play_arrow, size: 14),
                          label: const Text('Start loop'),
                          style: TextButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                            padding: const EdgeInsets.symmetric(horizontal: 8),
                            textStyle: const TextStyle(fontSize: 11),
                          ),
                        )
                      else if (!_loopMode && _queue.hasPausedTasksForTab(tabId))
                        TextButton.icon(
                          onPressed: () => _queue.resumePending(tabId),
                          icon: const Icon(Icons.play_arrow, size: 14),
                          label: const Text('Resume'),
                          style: TextButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                            padding: const EdgeInsets.symmetric(horizontal: 8),
                            textStyle: const TextStyle(fontSize: 11),
                          ),
                        ),
                    ],
                  );
                },
              ),
            ],
          ),
        ),
        Expanded(
          child: AnimatedBuilder(
            animation: Listenable.merge([_tabs, _queue]),
            builder: (context, _) {
              final activeTabId = _tabs.activeTabId;
              final tabTasks = _queue.tasks
                  .where((task) => task.tabId == activeTabId)
                  .toList();
              final tasks = _loopMode
                  ? tabTasks.where((task) => task.deferred).toList()
                  : tabTasks.reversed.take(4).toList();
              if (tasks.isEmpty) {
                return const Center(
                  child: Text(
                    'Queue instructions for DeepSeek here. Each one runs after the previous response finishes.',
                    style: TextStyle(color: Colors.white38, fontSize: 12),
                    textAlign: TextAlign.center,
                  ),
                );
              }
              return ListView.builder(
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 2,
                ),
                itemCount: tasks.length,
                itemBuilder: (context, index) {
                  final task = tasks[index];
                  final (
                    icon,
                    color,
                    label,
                  ) = task.status == TaskStatus.running && task.stopRequested
                      ? (
                          Icons.hourglass_top,
                          const Color(0xFFE5B978),
                          'Stopping',
                        )
                      : switch (task.status) {
                          TaskStatus.queued => (
                            Icons.schedule,
                            Colors.white54,
                            'Queued',
                          ),
                          TaskStatus.running => (
                            Icons.sync,
                            const Color(0xFF9BB3FF),
                            'Running',
                          ),
                          TaskStatus.completed => (
                            Icons.check_circle_outline,
                            const Color(0xFF76C69A),
                            'Done',
                          ),
                          TaskStatus.failed => (
                            Icons.error_outline,
                            const Color(0xFFE58A91),
                            'Failed',
                          ),
                          TaskStatus.interrupted => (
                            Icons.pause_circle_outline,
                            const Color(0xFFE5B978),
                            'Paused',
                          ),
                          TaskStatus.review => (
                            Icons.fact_check_outlined,
                            const Color(0xFFE5B978),
                            'Review',
                          ),
                          TaskStatus.stopped => (
                            Icons.stop_circle_outlined,
                            const Color(0xFFE5B978),
                            'Stopped',
                          ),
                        };
                  return Padding(
                    padding: const EdgeInsets.symmetric(vertical: 3),
                    child: Row(
                      children: [
                        Icon(icon, color: color, size: 15),
                        const SizedBox(width: 8),
                        SizedBox(
                          width: 56,
                          child: Text(
                            label,
                            style: TextStyle(color: color, fontSize: 11),
                          ),
                        ),
                        Expanded(
                          child: Text(
                            task.prompt,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 11,
                              color: Colors.white70,
                            ),
                          ),
                        ),
                        if (_loopMode && _queue.canEditQueuedTask(task.id)) ...[
                          IconButton(
                            onPressed: () => _editQueuedTask(task),
                            icon: const Icon(Icons.edit_outlined, size: 14),
                            tooltip: 'Edit this queue message',
                            visualDensity: VisualDensity.compact,
                            constraints: const BoxConstraints.tightFor(
                              width: 25,
                              height: 25,
                            ),
                          ),
                          IconButton(
                            onPressed: _queue.canMoveQueuedTask(task.id, -1)
                                ? () => _queue.moveQueuedTask(task.id, -1)
                                : null,
                            icon: const Icon(Icons.arrow_upward, size: 13),
                            tooltip: 'Move message earlier',
                            visualDensity: VisualDensity.compact,
                            constraints: const BoxConstraints.tightFor(
                              width: 23,
                              height: 25,
                            ),
                          ),
                          IconButton(
                            onPressed: _queue.canMoveQueuedTask(task.id, 1)
                                ? () => _queue.moveQueuedTask(task.id, 1)
                                : null,
                            icon: const Icon(Icons.arrow_downward, size: 13),
                            tooltip: 'Move message later',
                            visualDensity: VisualDensity.compact,
                            constraints: const BoxConstraints.tightFor(
                              width: 23,
                              height: 25,
                            ),
                          ),
                          IconButton(
                            onPressed: () => _queue.removeQueuedTask(task.id),
                            icon: const Icon(Icons.delete_outline, size: 14),
                            tooltip: 'Remove this queue message',
                            visualDensity: VisualDensity.compact,
                            constraints: const BoxConstraints.tightFor(
                              width: 25,
                              height: 25,
                            ),
                          ),
                        ],
                        if (task.error != null)
                          Tooltip(
                            message: task.error!,
                            child: const Icon(
                              Icons.info_outline,
                              size: 14,
                              color: Color(0xFFE58A91),
                            ),
                          ),
                        if (task.iteration > 0)
                          Text(
                            'R${task.iteration}',
                            style: const TextStyle(
                              fontSize: 10,
                              color: Colors.white54,
                            ),
                          ),
                        if (!task.deferred &&
                            (task.status == TaskStatus.failed ||
                                task.status == TaskStatus.interrupted ||
                                task.status == TaskStatus.review ||
                                task.status == TaskStatus.stopped))
                          IconButton(
                            onPressed: () => _queue.retry(task.id),
                            icon: const Icon(Icons.replay, size: 14),
                            tooltip: 'Retry instruction',
                            visualDensity: VisualDensity.compact,
                            constraints: const BoxConstraints.tightFor(
                              width: 26,
                              height: 26,
                            ),
                          ),
                        if (!task.deferred &&
                            (task.status == TaskStatus.queued ||
                                task.status == TaskStatus.running) &&
                            !task.stopRequested)
                          IconButton(
                            onPressed: () => _queue.stop(task.id),
                            icon: const Icon(
                              Icons.stop_circle_outlined,
                              size: 14,
                            ),
                            tooltip: task.status == TaskStatus.running
                                ? 'Stop after current response'
                                : 'Stop queued instruction',
                            visualDensity: VisualDensity.compact,
                            constraints: const BoxConstraints.tightFor(
                              width: 26,
                              height: 26,
                            ),
                          ),
                      ],
                    ),
                  );
                },
              );
            },
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 5, 12, 10),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Expanded(
                child: TextField(
                  controller: _promptController,
                  minLines: 1,
                  maxLines: 3,
                  onSubmitted: (_) => _submitPrompt(),
                  decoration: InputDecoration(
                    hintText: _loopMode
                        ? 'Add an instruction to the queue…'
                        : 'Send an instruction to the active DeepSeek session…',
                    hintStyle: const TextStyle(
                      fontSize: 12,
                      color: Colors.white38,
                    ),
                    isDense: true,
                    filled: true,
                    fillColor: const Color(0xFF11141B),
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: 13,
                      vertical: 11,
                    ),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(10),
                      borderSide: BorderSide.none,
                    ),
                  ),
                  style: const TextStyle(fontSize: 13),
                ),
              ),
              const SizedBox(width: 8),
              FilledButton.icon(
                onPressed: _submitPrompt,
                icon: const Icon(Icons.arrow_upward, size: 16),
                label: Text(_loopMode ? 'Add' : 'Queue'),
                style: FilledButton.styleFrom(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 12,
                  ),
                  visualDensity: VisualDensity.compact,
                ),
              ),
            ],
          ),
        ),
      ],
    ),
  );
}
