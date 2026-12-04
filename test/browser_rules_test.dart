import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vision/automation/browser_rules.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));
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
    test('isolates browser rules by Vision instance profile', () async {
      const apexesRule = BrowserRule(
        id: 'apexes-only',
        name: 'Apexes only',
        hosts: ['chat.deepseek.com'],
        trigger: RuleTrigger.pageLoaded,
        actions: [
          BrowserRuleAction(type: RuleActionType.waitFor, selector: '#apexes'),
        ],
      );
      const visionRule = BrowserRule(
        id: 'vision-only',
        name: 'Vision only',
        hosts: ['chat.deepseek.com'],
        trigger: RuleTrigger.pageLoaded,
        actions: [
          BrowserRuleAction(type: RuleActionType.waitFor, selector: '#vision'),
        ],
      );
      final apexesStore = BrowserRuleStore(namespace: 'apexes');
      final visionStore = BrowserRuleStore(namespace: 'vision');
      await apexesStore.save([apexesRule]);
      await visionStore.save([visionRule]);

      expect((await apexesStore.load()).single.id, 'apexes-only');
      expect((await visionStore.load()).single.id, 'vision-only');
      expect(await BrowserRuleStore().load(), isEmpty);
    });

    test('round-trips declarative actions through JSON', () {
      final restored = BrowserRule.fromJson(rule.toJson());
      expect(restored.id, rule.id);
      expect(restored.actions.single.type, RuleActionType.waitFor);
      expect(restored.actions.single.selector, 'textarea');
    });
  });
}
