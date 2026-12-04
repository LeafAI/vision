import 'package:flutter_test/flutter_test.dart';
import 'package:vision/browser/browser_tab_manager.dart';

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
