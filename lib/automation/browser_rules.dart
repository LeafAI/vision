import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import 'browser_automation_service.dart';

enum RuleTrigger { pageLoaded, beforePrompt }

enum RuleActionType { click, fill, waitFor, readText }

class BrowserRuleAction {
  const BrowserRuleAction({
    required this.type,
    required this.selector,
    this.value = '',
    this.timeoutMs = 10000,
  });
  final RuleActionType type;
  final String selector;
  final String value;
  final int timeoutMs;

  factory BrowserRuleAction.fromJson(Map<String, dynamic> json) =>
      BrowserRuleAction(
        type: RuleActionType.values.byName(json['type'] as String),
        selector: json['selector'] as String,
        value: json['value'] as String? ?? '',
        timeoutMs: (json['timeoutMs'] as num?)?.toInt() ?? 10000,
      );
  Map<String, dynamic> toJson() => {
    'type': type.name,
    'selector': selector,
    if (type == RuleActionType.fill) 'value': value,
    if (type == RuleActionType.waitFor) 'timeoutMs': timeoutMs,
  };
}

class BrowserRule {
  const BrowserRule({
    required this.id,
    required this.name,
    required this.hosts,
    required this.trigger,
    required this.actions,
    this.pathPrefix = '',
    this.enabled = true,
  });
  final String id;
  final String name;
  final List<String> hosts;
  final String pathPrefix;
  final RuleTrigger trigger;
  final List<BrowserRuleAction> actions;
  final bool enabled;

  factory BrowserRule.fromJson(Map<String, dynamic> json) => BrowserRule(
    id: json['id'] as String,
    name: json['name'] as String,
    hosts: (json['hosts'] as List<dynamic>).cast<String>(),
    pathPrefix: json['pathPrefix'] as String? ?? '',
    trigger: RuleTrigger.values.byName(json['trigger'] as String),
    actions: (json['actions'] as List<dynamic>)
        .map((v) => BrowserRuleAction.fromJson(v as Map<String, dynamic>))
        .toList(),
    enabled: json['enabled'] as bool? ?? true,
  );

  bool matches(Uri uri, RuleTrigger requestedTrigger) {
    if (!enabled || trigger != requestedTrigger) return false;
    if (pathPrefix.isNotEmpty && !uri.path.startsWith(pathPrefix)) return false;
    return hosts.any((pattern) {
      final host = pattern.toLowerCase();
      final actual = uri.host.toLowerCase();
      if (host.startsWith('*.')) {
        final suffix = host.substring(1);
        return actual.endsWith(suffix) && actual.length > suffix.length;
      }
      return actual == host;
    });
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'hosts': hosts,
    if (pathPrefix.isNotEmpty) 'pathPrefix': pathPrefix,
    'trigger': trigger.name,
    'enabled': enabled,
    'actions': actions.map((action) => action.toJson()).toList(),
  };
}

class BrowserRuleStore {
  BrowserRuleStore({String namespace = 'default'})
    : _storageKey = namespace == 'default'
          ? 'vision.browser.rules.v1'
          : 'vision.$namespace.browser.rules.v1';

  final String _storageKey;
  Future<List<BrowserRule>> load() async {
    final preferences = await SharedPreferences.getInstance();
    final raw = preferences.getString(_storageKey);
    if (raw == null || raw.isEmpty) return [];
    return (jsonDecode(raw) as List<dynamic>)
        .map((item) => BrowserRule.fromJson(item as Map<String, dynamic>))
        .toList();
  }

  Future<void> save(List<BrowserRule> rules) async {
    final preferences = await SharedPreferences.getInstance();
    await preferences.setString(
      _storageKey,
      jsonEncode(rules.map((rule) => rule.toJson()).toList()),
    );
  }
}

class BrowserRuleEngine {
  BrowserRuleEngine(this._automation);
  final BrowserAutomationService _automation;

  Future<List<String>> run({
    required String tabId,
    required Uri uri,
    required RuleTrigger trigger,
    required List<BrowserRule> rules,
  }) async {
    final outputs = <String>[];
    for (final rule in rules.where((rule) => rule.matches(uri, trigger))) {
      for (final action in rule.actions) {
        switch (action.type) {
          case RuleActionType.click:
            if (!await _automation.click(tabId, action.selector)) {
              throw StateError(
                'Rule "${rule.name}": element not found: ${action.selector}',
              );
            }
          case RuleActionType.fill:
            if (!await _automation.fill(tabId, action.selector, action.value)) {
              throw StateError(
                'Rule "${rule.name}": element cannot be filled: ${action.selector}',
              );
            }
          case RuleActionType.waitFor:
            final found = await _automation.waitForSelector(
              tabId,
              action.selector,
              timeout: Duration(milliseconds: action.timeoutMs),
            );
            if (!found) {
              throw StateError(
                'Rule "${rule.name}": timed out waiting for ${action.selector}',
              );
            }
          case RuleActionType.readText:
            final text = await _automation.readText(tabId, action.selector);
            if (text != null && text.isNotEmpty) {
              outputs.add('${rule.name}: $text');
            }
        }
      }
    }
    return outputs;
  }
}
