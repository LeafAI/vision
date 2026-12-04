import 'dart:convert';

import '../browser/browser_tab_manager.dart';

/// Selector-based DOM operations shared by website adapters and user rules.
class BrowserAutomationService {
  BrowserAutomationService(this._tabs);
  final BrowserTabManager _tabs;

  Future<dynamic> evaluate(String tabId, String source) async {
    final controller = _tabs.controllerFor(tabId);
    if (controller == null) {
      throw StateError('The browser tab is not ready for JavaScript.');
    }
    return controller.evaluateJavascript(source: source);
  }

  Future<bool> hasElement(String tabId, String selector) async {
    final encoded = jsonEncode(selector);
    final result = await evaluate(
      tabId,
      '(() => document.querySelector($encoded) !== null)()',
    );
    return result == true;
  }

  Future<bool> click(String tabId, String selector) async {
    final encoded = jsonEncode(selector);
    final result = await evaluate(tabId, '''
      (() => {
        const element = document.querySelector($encoded);
        if (!element) return false;
        element.scrollIntoView({block: 'center'});
        element.click();
        return true;
      })()
    ''');
    return result == true;
  }

  Future<bool> fill(String tabId, String selector, String value) async {
    final encodedSelector = jsonEncode(selector);
    final encodedValue = jsonEncode(value);
    final result = await evaluate(tabId, '''
      (() => {
        const element = document.querySelector($encodedSelector);
        if (!element || element.disabled || element.readOnly) return false;
        element.focus();
        if (element.isContentEditable) {
          element.textContent = $encodedValue;
        } else {
          const prototype = element instanceof HTMLTextAreaElement
            ? HTMLTextAreaElement.prototype
            : element instanceof HTMLInputElement ? HTMLInputElement.prototype : null;
          const setter = prototype && Object.getOwnPropertyDescriptor(prototype, 'value')?.set;
          if (setter) setter.call(element, $encodedValue); else element.value = $encodedValue;
        }
        element.dispatchEvent(new InputEvent('input', {bubbles: true, inputType: 'insertText', data: $encodedValue}));
        element.dispatchEvent(new Event('change', {bubbles: true}));
        return true;
      })()
    ''');
    return result == true;
  }

  Future<String?> readText(String tabId, String selector) async {
    final encoded = jsonEncode(selector);
    final result = await evaluate(tabId, '''
      (() => {
        const element = document.querySelector($encoded);
        return element ? (element.innerText || element.textContent || '').trim() : null;
      })()
    ''');
    return result is String ? result : null;
  }

  Future<String> readPageText(String tabId) async {
    final result = await evaluate(
      tabId,
      'document.body ? document.body.innerText : ""',
    );
    return result is String ? result : '';
  }

  Future<bool> waitForSelector(
    String tabId,
    String selector, {
    Duration timeout = const Duration(seconds: 10),
    Duration pollInterval = const Duration(milliseconds: 200),
  }) async {
    final deadline = DateTime.now().add(timeout);
    while (DateTime.now().isBefore(deadline)) {
      if (_tabs.tabById(tabId) == null) return false;
      if (_tabs.controllerFor(tabId) == null) {
        await Future<void>.delayed(pollInterval);
        continue;
      }
      if (await hasElement(tabId, selector)) return true;
      await Future<void>.delayed(pollInterval);
    }
    return hasElement(tabId, selector);
  }
}
