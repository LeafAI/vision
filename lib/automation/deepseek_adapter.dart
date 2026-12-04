import 'dart:async';
import 'dart:convert';

import 'browser_automation_service.dart';
import 'prompt_queue.dart';
import 'webview_value.dart';

/// DeepSeek's DOM contract is isolated here so UI changes do not affect the
/// browser, queue, or rule engine. Selectors intentionally have fallbacks.
class DeepSeekAdapter implements PromptAdapter {
  DeepSeekAdapter(
    this._automation, {
    this.responseTimeout = const Duration(minutes: 5),
    this.pollInterval = const Duration(milliseconds: 700),
  });
  final BrowserAutomationService _automation;
  final Duration responseTimeout;
  final Duration pollInterval;
  static const _editorSelectors = <String>[
    'textarea',
    '[contenteditable="true"]',
    '[role="textbox"]',
  ];

  @override
  bool supports(Uri uri) =>
      uri.host == 'deepseek.com' || uri.host.endsWith('.deepseek.com');

  @override
  Future<String> runPrompt(
    String tabId,
    String prompt, {
    void Function()? onSubmitted,
  }) async {
    final composerReady = await _automation.waitForSelector(
      tabId,
      _editorSelectors.join(', '),
      timeout: const Duration(seconds: 30),
    );
    if (!composerReady) {
      throw TimeoutException(
        'DeepSeek composer was not ready within 30 seconds. Check login state and browser rules.',
      );
    }
    final before = await _readAssistantSnapshot(tabId);
    final submitted = await _automation.evaluate(tabId, '''
      (() => {
        const selectors = ${jsonEncode(_editorSelectors)};
        const visible = e => !!(e.offsetWidth || e.offsetHeight || e.getClientRects().length);
        const editors = selectors.flatMap(s => [...document.querySelectorAll(s)])
          .filter(e => visible(e) && !e.disabled && !e.readOnly);
        const editor = editors[editors.length - 1];
        if (!editor) return {ok: false, reason: 'Composer not found'};
        const prompt = ${jsonEncode(prompt)};
        editor.focus();
        if (editor.isContentEditable) editor.textContent = prompt;
        else {
          const prototype = editor instanceof HTMLTextAreaElement
            ? HTMLTextAreaElement.prototype : HTMLInputElement.prototype;
          const setter = Object.getOwnPropertyDescriptor(prototype, 'value')?.set;
          if (setter) setter.call(editor, prompt); else editor.value = prompt;
        }
        editor.dispatchEvent(new InputEvent('input', {bubbles: true, inputType: 'insertText', data: prompt}));
        editor.dispatchEvent(new Event('change', {bubbles: true}));
        const send = [...document.querySelectorAll('button')].find(b => {
          if (!visible(b)) return false;
          const label = [b.innerText, b.getAttribute('aria-label'), b.title,
            b.getAttribute('data-testid')].filter(Boolean).join(' ').toLowerCase();
          return /send|submit|发送|提交/.test(label) && !b.disabled;
        });
        if (send) send.click();
        else {
          const form = editor.closest('form');
          if (form && typeof form.requestSubmit === 'function') form.requestSubmit();
          else editor.dispatchEvent(new KeyboardEvent('keydown', {key: 'Enter', code: 'Enter', bubbles: true, cancelable: true}));
        }
        return {ok: true, usedButton: !!send};
      })()
    ''');
    final result = _asMap(submitted);
    if (result?['ok'] != true) {
      throw StateError(
        'DeepSeek prompt submission failed: ${result?['reason'] ?? 'composer not available'}.',
      );
    }
    // Composer discovery and DOM preparation happen above. Start the timer
    // only after the website accepted the click/submit action.
    onSubmitted?.call();
    return _waitForResponse(tabId, before);
  }

  @override
  Future<bool> isContextLimitReached(String tabId) async {
    final result = await _automation.evaluate(tabId, r'''
      (() => {
        const visible = e => !!(e.offsetWidth || e.offsetHeight || e.getClientRects().length);
        const alerts = [...document.querySelectorAll(
          '[role="alert"], [aria-live="assertive"], [data-testid*="error"], [class*="toast"], [class*="alert"]'
        )].filter(visible).map(e => (e.innerText || e.textContent || '').trim()).filter(Boolean);
        const text = alerts.join('\n').toLowerCase();
        return /context.{0,50}(limit|length|window|full|exceed)|(?:limit|length|window).{0,50}context|maximum context|conversation (is )?too long|too many tokens|上下文(长度|已满|超出|上限)|对话过长/.test(text);
      })()
    ''');
    return result == true;
  }

  @override
  Future<void> startNewSession(
    String tabId, {
    required String handoffNotes,
  }) async {
    final previous = await _readAssistantSnapshot(tabId);
    final previousCount = webViewInteger(previous['assistantCount']);
    final result = await _automation.evaluate(tabId, r'''
      (() => {
        const controls = [...document.querySelectorAll('button, a, [role="button"]')];
        const candidate = controls.find(element => {
          if (!element.offsetWidth && !element.offsetHeight && !element.getClientRects().length) return false;
          if (element.disabled) return false;
          const text = [element.innerText, element.getAttribute('aria-label'),
            element.title, element.getAttribute('data-testid')].filter(Boolean).join(' ').toLowerCase();
          return /new chat|new conversation|start new|新对话|开启新对话/.test(text);
        });
        if (!candidate) return false;
        candidate.click();
        return true;
      })()
    ''');
    if (result != true) {
      throw StateError(
        'Could not locate DeepSeek\'s New chat control; refusing to discard the current session.',
      );
    }

    // Do not submit the handoff while the old conversation is still visible.
    final deadline = DateTime.now().add(const Duration(seconds: 30));
    DateTime? emptySince = previousCount == 0 ? DateTime.now() : null;
    var ready = false;
    while (DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 300));
      final state = await _readResponseState(tabId);
      final count = webViewInteger(state['assistantCount']);
      final text = state['assistantText'] as String? ?? '';
      if (count == 0 || text.isEmpty) {
        emptySince ??= DateTime.now();
      } else {
        emptySince = null;
      }
      final stableEmpty =
          emptySince != null &&
          DateTime.now().difference(emptySince) >=
              const Duration(milliseconds: 900);
      if (stableEmpty &&
          await _automation.hasElement(
            tabId,
            'textarea, [contenteditable="true"], [role="textbox"]',
          )) {
        ready = true;
        break;
      }
    }
    if (!ready) {
      throw TimeoutException(
        'The new DeepSeek session did not clear its previous conversation and become ready.',
      );
    }
    if (handoffNotes.trim().isNotEmpty) {
      await runPrompt(
        tabId,
        'Context handoff from the previous DeepSeek session. Use this as background for the next instructions; do not repeat it unless asked.\n\n$handoffNotes',
      );
    }
  }

  Future<Map<String, dynamic>> _readAssistantSnapshot(String tabId) async {
    final result = await _automation.evaluate(tabId, r'''
      (() => {
        const selectors = [
          '[data-message-author-role="assistant"]',
          '[data-testid*="assistant"]',
          '.ds-markdown',
          '[class*="markdown"]'
        ];
        for (const selector of selectors) {
          const elements = [...document.querySelectorAll(selector)];
          const values = elements.map(e => (e.innerText || e.textContent || '').trim()).filter(Boolean);
          if (values.length) return {assistantText: values.join('\n\n').slice(-24000), assistantCount: values.length};
        }
        return {assistantText: '', assistantCount: 0};
      })()
    ''');
    return _asMap(result) ?? <String, dynamic>{};
  }

  Future<Map<String, dynamic>> _readResponseState(String tabId) async {
    final result = await _automation.evaluate(tabId, r'''
      (() => {
        const selectors = [
          '[data-message-author-role="assistant"]',
          '[data-testid*="assistant"]',
          '.ds-markdown',
          '[class*="markdown"]'
        ];
        let assistantText = '';
        let assistantCount = 0;
        for (const selector of selectors) {
          const elements = [...document.querySelectorAll(selector)];
          const values = elements.map(e => (e.innerText || e.textContent || '').trim()).filter(Boolean);
          if (values.length) {
            assistantText = values.join('\n\n').slice(-24000);
            assistantCount = values.length;
            break;
          }
        }
        const controls = [...document.querySelectorAll('button, [role="button"]')];
        const busy = controls.some(e => {
          const label = [e.innerText, e.getAttribute('aria-label'), e.title,
            e.getAttribute('data-testid')].filter(Boolean).join(' ').toLowerCase();
          return /stop generating|stop response|停止生成|停止回答/.test(label);
        }) || !!document.querySelector('[data-testid*="stop"], [aria-label*="Stop"]');
        const visible = e => !!(e.offsetWidth || e.offsetHeight || e.getClientRects().length);
        const alerts = [...document.querySelectorAll(
          '[role="alert"], [aria-live="assertive"], [data-testid*="error"], [class*="toast"], [class*="alert"]'
        )].filter(visible).map(e => (e.innerText || e.textContent || '').trim()).filter(Boolean);
        const alertText = alerts.join('\n').toLowerCase();
        const contextFull = /context.{0,50}(limit|length|window|full|exceed)|(?:limit|length|window).{0,50}context|maximum context|conversation (is )?too long|too many tokens|上下文(长度|已满|超出|上限)|对话过长/.test(alertText);
        return {assistantText, assistantCount, busy, contextFull};
      })()
    ''');
    return _asMap(result) ?? <String, dynamic>{};
  }

  Future<String> _waitForResponse(
    String tabId,
    Map<String, dynamic> previous,
  ) async {
    final previousText = previous['assistantText'] as String? ?? '';
    final previousCount = webViewInteger(previous['assistantCount']);
    final deadline = DateTime.now().add(responseTimeout);
    var sawBusy = false;
    DateTime? lastChange;
    var lastText = previousText;
    var lastCount = previousCount;
    while (DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(pollInterval);
      final state = await _readResponseState(tabId);
      if (state['contextFull'] == true) {
        throw const ContextLimitReachedException();
      }
      final busy = state['busy'] == true;
      final current = state['assistantText'] as String? ?? '';
      final currentCount = webViewInteger(state['assistantCount']);
      if (busy) sawBusy = true;
      if (current != lastText || currentCount != lastCount) {
        lastText = current;
        lastCount = currentCount;
        lastChange = DateTime.now();
      }
      final isNewResponse =
          currentCount > previousCount || current != previousText;
      if (isNewResponse && current.isNotEmpty && !busy && lastChange != null) {
        final stableFor = DateTime.now().difference(lastChange);
        final requiredStability = sawBusy
            ? const Duration(milliseconds: 1400)
            : const Duration(milliseconds: 2800);
        if (stableFor >= requiredStability) return current;
      }
    }
    throw TimeoutException(
      'DeepSeek did not produce a stable assistant response within ${responseTimeout.inMinutes} minutes. Check page selectors or finish-detection rules.',
    );
  }

  Map<String, dynamic>? _asMap(dynamic value) {
    if (value is Map<String, dynamic>) return value;
    if (value is Map) return value.map((key, value) => MapEntry('$key', value));
    if (value is String) {
      try {
        final decoded = jsonDecode(value);
        if (decoded is Map) {
          return decoded.map((key, value) => MapEntry('$key', value));
        }
      } on FormatException {
        return null;
      }
    }
    return null;
  }
}
