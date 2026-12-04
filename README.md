# Vision

Vision is a Flutter desktop browser built around a simple idea: each browser tab can have its own rules and serialized instruction queue. The first website adapter targets DeepSeek, so incremental instructions can be sent to one authenticated session without racing each other. When a conversation reaches its context limit, the queue can open a fresh session and carry forward recent task history.

## Current foundation

- Multi-tab browser workspace with independent native WebView instances.
- Address bar, navigation history, page progress, and per-tab page state.
- One WebView API across macOS, Windows, and Linux (Linux uses WPE WebKit).
- A JavaScript automation API for selector-based clicks, filling, reading text, waiting for elements, and evaluating page scripts.
- JSON rules scoped to hosts, optional path prefixes, and page-load / before-prompt triggers.
- FIFO prompt queues per tab; different tabs can execute independently.
- Initial DeepSeek adapter for waiting on the composer, prompt submission, response-stability detection, context-limit detection, and new-session handoff.

## Requirements

- Flutter 3.38.6 or newer and Dart 3.8 or newer.
- macOS: Xcode and supported CocoaPods / Swift Package Manager tooling.
- Windows: WebView2 Runtime.
- Linux: WPE WebKit 2.0 development packages required by the WebView Linux implementation.

## Run

```bash
flutter pub get
flutter run -d macos
```

On first use, sign in to DeepSeek in the browser tab. Add instructions in the lower queue panel. Prompts run sequentially for that tab; other tabs have independent queues.

## Browser rules

Open **Browser rules** in the navigation bar to edit the locally persisted JSON rule set. For example:

```json
[
  {
    "id": "deepseek-composer-ready",
    "name": "Wait for the DeepSeek composer",
    "hosts": ["chat.deepseek.com"],
    "trigger": "beforePrompt",
    "enabled": true,
    "actions": [
      { "type": "waitFor", "selector": "textarea", "timeoutMs": 15000 }
    ]
  }
]
```

Host patterns may be exact names or `*.example.com`. Supported triggers are `pageLoaded` and `beforePrompt`; actions are `click`, `fill`, `waitFor`, and `readText`. Rules are stored locally with SharedPreferences. `readText` results appear in the browser notice area. Rule actions cannot execute arbitrary code.

## Architecture

- `lib/browser/`: browser tabs and native controller lifecycle.
- `lib/automation/`: selector-based JavaScript bridge, declarative rule engine, serialized task queue, and website adapters.
- `lib/ui/`: browser workspace and queue UI.
- `lib/models/`: UI-facing tab state.

The cross-platform WebView dependency is an actively maintained community fork of Flutter InAppWebView whose pub.dev publisher is not verified. It is isolated behind `BrowserTabManager` and `BrowserAutomationService` so it can be replaced or specialized without changing website adapters.

## Current limitations

- DeepSeek's composer, response, and session controls use fallback DOM selectors and accessible labels. DeepSeek can change its DOM; built-in selectors currently use conservative fallbacks, while user rules can add readiness checks and page-specific actions.
- Context handoff currently carries a bounded history of completed prompts and responses. It is not yet an LLM-generated semantic summary.
- Tabs and queued tasks are not yet restored after application restart. Durable queue recovery, per-site permission policies, downloads, and richer rule management are follow-up work.
- Response completion uses assistant DOM text and a stability window. Validate it against live DeepSeek sessions before unattended use.
