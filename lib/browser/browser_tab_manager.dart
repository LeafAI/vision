import 'package:flutter/foundation.dart';
import 'package:flutter_inappwebview_forge/flutter_inappwebview_forge.dart';

import '../models/browser_tab.dart';

const String defaultBrowserUrl = 'https://chat.deepseek.com/';

class BrowserTabManager extends ChangeNotifier {
  BrowserTabManager({
    String initialUrl = defaultBrowserUrl,
    bool createInitialTab = true,
  }) {
    if (createInitialTab) openTab(initialUrl);
  }
  final List<BrowserTab> _tabs = [];
  final Map<String, InAppWebViewController> _controllers = {};
  int _nextId = 1;
  String? _activeTabId;
  List<BrowserTab> get tabs => List.unmodifiable(_tabs);
  String? get activeTabId => _activeTabId;
  BrowserTab? get activeTab => tabById(_activeTabId);

  BrowserTab? tabById(String? id) {
    if (id == null) return null;
    for (final tab in _tabs) {
      if (tab.id == id) return tab;
    }
    return null;
  }

  InAppWebViewController? controllerFor(String tabId) => _controllers[tabId];

  BrowserTab openTab([String url = 'about:blank']) => _createTab(url);

  /// Replaces the initial tab set with a validated persisted browser session.
  /// WebView controllers are intentionally recreated for every restored tab.
  void restoreSession(List<BrowserTab> restoredTabs, String? activeTabId) {
    _tabs.clear();
    _controllers.clear();
    _nextId = 1;
    for (final restored in restoredTabs) {
      if (_tabs.any((tab) => tab.id == restored.id)) continue;
      final url = normalizeBrowserUrl(restored.url);
      final tab = BrowserTab(
        id: restored.id,
        url: url,
        title: restored.title,
        workspacePath: restored.workspacePath,
      );
      _tabs.add(tab);
      final suffix = RegExp(r'^tab-([0-9]+)$').firstMatch(tab.id);
      final number = int.tryParse(suffix?.group(1) ?? '') ?? 0;
      if (number >= _nextId) _nextId = number + 1;
    }
    if (_tabs.isEmpty) {
      openTab(defaultBrowserUrl);
      return;
    }
    _activeTabId = _tabs.any((tab) => tab.id == activeTabId)
        ? activeTabId
        : _tabs.last.id;
    notifyListeners();
  }

  BrowserTab openPopupTab(String url, {required int windowId}) =>
      _createTab(url, windowId: windowId);

  BrowserTab _createTab(String url, {int? windowId}) {
    final normalized = normalizeBrowserUrl(url);
    final tab = BrowserTab(
      id: 'tab-${_nextId++}',
      url: normalized,
      windowId: windowId,
      title: normalized == 'about:blank'
          ? 'New tab'
          : Uri.parse(normalized).host,
    );
    _tabs.add(tab);
    _activeTabId = tab.id;
    notifyListeners();
    return tab;
  }

  void selectTab(String tabId) {
    if (tabById(tabId) == null || _activeTabId == tabId) return;
    _activeTabId = tabId;
    notifyListeners();
  }

  void closeTab(String tabId) {
    final index = _tabs.indexWhere((tab) => tab.id == tabId);
    if (index < 0) return;
    _tabs.removeAt(index);
    _controllers.remove(tabId);
    if (_activeTabId == tabId) {
      if (_tabs.isEmpty) {
        openTab();
        return;
      }
      _activeTabId = _tabs[index.clamp(0, _tabs.length - 1)].id;
    }
    notifyListeners();
  }

  void attachController(String tabId, InAppWebViewController controller) {
    if (tabById(tabId) != null) _controllers[tabId] = controller;
  }

  String? tabIdForController(InAppWebViewController controller) {
    for (final entry in _controllers.entries) {
      if (identical(entry.value, controller)) return entry.key;
    }
    return null;
  }

  void updateWorkspace(String tabId, String? workspacePath) {
    final tab = tabById(tabId);
    if (tab == null || tab.workspacePath == workspacePath) return;
    tab.workspacePath = workspacePath;
    notifyListeners();
  }

  void updateTab(
    String tabId, {
    String? url,
    String? title,
    int? progress,
    bool? isLoading,
    bool? canGoBack,
    bool? canGoForward,
    String? error,
    bool clearError = false,
  }) {
    final tab = tabById(tabId);
    if (tab == null) return;
    if (url != null && url.isNotEmpty) tab.url = url;
    if (title != null && title.isNotEmpty) tab.title = title;
    if (progress != null) tab.progress = progress.clamp(0, 100);
    if (isLoading != null) tab.isLoading = isLoading;
    if (canGoBack != null) tab.canGoBack = canGoBack;
    if (canGoForward != null) tab.canGoForward = canGoForward;
    if (clearError) tab.error = null;
    if (error != null) tab.error = error;
    notifyListeners();
  }

  Future<void> navigate(String input, {String? tabId}) async {
    final id = tabId ?? _activeTabId;
    final tab = tabById(id);
    if (tab == null) return;
    final url = normalizeBrowserUrl(input);
    updateTab(tab.id, url: url, isLoading: true, progress: 0, clearError: true);
    final controller = _controllers[tab.id];
    if (controller != null) {
      await controller.loadUrl(urlRequest: URLRequest(url: WebUri(url)));
    }
  }

  Future<void> goBack([String? tabId]) async {
    final controller = _controllerFor(tabId);
    if (controller != null && await controller.canGoBack()) {
      await controller.goBack();
    }
  }

  Future<void> goForward([String? tabId]) async {
    final controller = _controllerFor(tabId);
    if (controller != null && await controller.canGoForward()) {
      await controller.goForward();
    }
  }

  Future<void> reload([String? tabId]) async {
    final controller = _controllerFor(tabId);
    if (controller != null) await controller.reload();
  }

  Future<void> refreshNavigationState(String tabId) async {
    final controller = _controllers[tabId];
    if (controller == null || tabById(tabId) == null) return;
    final values = await Future.wait([
      controller.canGoBack(),
      controller.canGoForward(),
    ]);
    updateTab(tabId, canGoBack: values[0], canGoForward: values[1]);
  }

  InAppWebViewController? _controllerFor(String? tabId) =>
      _controllers[tabId ?? _activeTabId];

  static String normalizeBrowserUrl(String input) {
    final value = input.trim();
    if (value.isEmpty || value == 'about:blank') return 'about:blank';
    final candidate = value.contains('://') ? value : 'https://$value';
    final uri = Uri.tryParse(candidate);
    if (uri == null ||
        !uri.hasAuthority ||
        uri.host.isEmpty ||
        uri.host.contains(RegExp(r'[\s/%]'))) {
      throw FormatException('Enter a valid website URL.', input);
    }
    if (uri.scheme != 'http' && uri.scheme != 'https') {
      throw FormatException(
        'Only HTTP and HTTPS websites are supported.',
        input,
      );
    }
    return uri.toString();
  }
}
