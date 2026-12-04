import 'package:flutter_test/flutter_test.dart';
import 'package:vision/browser/browser_tab_manager.dart';
import 'package:vision/models/browser_tab.dart';

void main() {
  group('BrowserTabManager', () {
    test('opens a DeepSeek tab by default', () {
      final manager = BrowserTabManager();
      expect(manager.tabs, hasLength(1));
      expect(manager.activeTab?.url, 'https://chat.deepseek.com/');
      expect(manager.activeTabId, manager.tabs.single.id);
      manager.dispose();
    });
    test('keeps independent tabs and restores selection on close', () {
      final manager = BrowserTabManager();
      final first = manager.activeTab!;
      final second = manager.openTab('example.com');
      expect(second.url, 'https://example.com');
      expect(manager.activeTabId, second.id);
      manager.selectTab(first.id);
      manager.closeTab(first.id);
      expect(manager.activeTabId, second.id);
      manager.dispose();
    });
    test('creates popup tabs with their WebView window identifier', () {
      final manager = BrowserTabManager();
      final popup = manager.openPopupTab(
        'https://example.com/popup',
        windowId: 42,
      );
      expect(popup.windowId, 42);
      expect(manager.activeTabId, popup.id);
      expect(manager.tabs, hasLength(2));
      manager.closeTab(popup.id);
      expect(manager.activeTab?.url, 'https://chat.deepseek.com/');
      manager.dispose();
    });

    test('always leaves one tab open', () {
      final manager = BrowserTabManager();
      manager.closeTab(manager.activeTab!.id);
      expect(manager.tabs, hasLength(1));
      expect(manager.activeTab?.url, 'about:blank');
      manager.dispose();
    });
    test('restores multiple persisted tabs and the selected tab', () {
      final manager = BrowserTabManager(createInitialTab: false);
      manager.restoreSession([
        BrowserTab(id: 'tab-2', url: 'https://example.com', title: 'Example'),
        BrowserTab(
          id: 'tab-7',
          url: 'https://chat.deepseek.com/',
          title: 'Chat',
        ),
      ], 'tab-2');

      expect(manager.tabs, hasLength(2));
      expect(manager.activeTabId, 'tab-2');
      expect(manager.openTab().id, 'tab-8');
      manager.dispose();
    });

    test('restores each tab workspace association independently', () {
      final manager = BrowserTabManager(createInitialTab: false);
      manager.restoreSession([
        BrowserTab(
          id: 'tab-1',
          url: 'https://chat.deepseek.com/',
          workspacePath: '/work/apexes',
        ),
        BrowserTab(
          id: 'tab-2',
          url: 'https://chat.deepseek.com/',
          workspacePath: '/work/vision',
        ),
      ], 'tab-1');

      expect(manager.tabById('tab-1')?.workspacePath, '/work/apexes');
      expect(manager.tabById('tab-2')?.workspacePath, '/work/vision');
      manager.updateWorkspace('tab-1', '/work/securl');
      expect(manager.tabById('tab-1')?.workspacePath, '/work/securl');
      expect(manager.tabById('tab-2')?.workspacePath, '/work/vision');
      manager.dispose();
    });

    test('opens a default browser tab when the saved tab list is empty', () {
      final manager = BrowserTabManager(createInitialTab: false);
      manager.restoreSession([], null);
      expect(manager.tabs, hasLength(1));
      expect(manager.activeTab?.url, 'https://chat.deepseek.com/');
      manager.dispose();
    });

    test('rejects non-web schemes and malformed URLs', () {
      expect(
        () => BrowserTabManager.normalizeBrowserUrl('javascript:alert(1)'),
        throwsFormatException,
      );
      expect(
        () => BrowserTabManager.normalizeBrowserUrl('not a host'),
        throwsFormatException,
      );
      expect(
        BrowserTabManager.normalizeBrowserUrl('https://example.com'),
        'https://example.com',
      );
    });
  });
}
