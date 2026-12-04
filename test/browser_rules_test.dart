import 'package:flutter_test/flutter_test.dart';
import 'package:vision/automation/browser_rules.dart';

void main() {
  group('BrowserRule', () {
    const rule = BrowserRule(
      id: 'deepseek-ready',
      name: 'Wait for composer',
      hosts: ['chat.deepseek.com', '*.example.org'],
      pathPrefix: '/chat',
      trigger: RuleTrigger.beforePrompt,
      actions: [
        BrowserRuleAction(type: RuleActionType.waitFor, selector: 'textarea'),
      ],
    );
    test(
      'matches exact and wildcard hosts with path and trigger constraints',
      () {
        expect(
          rule.matches(
            Uri.parse('https://chat.deepseek.com/chat/1'),
            RuleTrigger.beforePrompt,
          ),
          isTrue,
        );
        expect(
          rule.matches(
            Uri.parse('https://docs.example.org/chat'),
            RuleTrigger.beforePrompt,
          ),
          isTrue,
        );
        expect(
          rule.matches(
            Uri.parse('https://example.org/chat'),
            RuleTrigger.beforePrompt,
          ),
          isFalse,
        );
        expect(
          rule.matches(
            Uri.parse('https://chat.deepseek.com/settings'),
            RuleTrigger.beforePrompt,
          ),
          isFalse,
        );
        expect(
          rule.matches(
            Uri.parse('https://chat.deepseek.com/chat'),
            RuleTrigger.pageLoaded,
          ),
          isFalse,
        );
      },
    );
    test('round-trips declarative actions through JSON', () {
      final restored = BrowserRule.fromJson(rule.toJson());
      expect(restored.id, rule.id);
      expect(restored.actions.single.type, RuleActionType.waitFor);
      expect(restored.actions.single.selector, 'textarea');
    });
  });
}
