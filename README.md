# Vision

Vision is a Flutter desktop browser built around a simple idea: each browser tab can have its own rules and serialized instruction queue. The first website adapter targets DeepSeek, so incremental instructions can be sent to one authenticated session without racing each other. When a conversation reaches its context limit, the queue can open a fresh session and carry forward recent task history.

## Current foundation

- Multi-tab browser workspace with independent native WebView instances.
- Per-tab workspace folders, selected through the native macOS folder picker and retained with security-scoped bookmarks.
- Optional named Vision instance profiles: session history and browser rules use separate preference namespaces, and macOS 14+ uses a separate persistent WebKit data container for each named profile. Tabs in one instance continue to share that instance's website login.
- Address bar, navigation history, page progress, and per-tab page state.
- One WebView API across macOS, Windows, and Linux (Linux uses WPE WebKit).
- A JavaScript automation API for selector-based clicks, filling, reading text, waiting for elements, and evaluating page scripts.
- JSON rules scoped to hosts, optional path prefixes, and page-load / before-prompt triggers.
- FIFO prompt queues per tab; different tabs can execute independently.
- Queue-wide loop mode (enabled by default): process all queued instructions in FIFO order, then repeat the entire queue for a configurable number of rounds and an optional interval between messages; active work can be paused and resumed safely.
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

On first use, sign in to DeepSeek in the browser tab. Use the folder button beside the address bar to assign a different local workspace folder to each tab; macOS asks for access and Vision saves a security-scoped bookmark so access can be restored after relaunch. The folder association is native app context. The current DeepSeek WebView automation does not include a local shell or agent bridge, so the website itself cannot read files from the selected folder yet.

For separate browser processes, launch named profiles with a workspace path:

```bash
open -n -a /Applications/Vision.app --args --profile apexes --workspace "$HOME/src/oss/apexes"
open -n -a /Applications/Vision.app --args --profile vision --workspace "$HOME/src/oss/vision"
```

A `--workspace` argument without `--profile` derives a stable profile name from the absolute workspace path. The first launch asks you to authorize that folder. Use a distinct profile name for each independently isolated instance; launching the same profile again intentionally reuses its browser data and saved session. The original default profile keeps the existing Vision session and WebKit cookies. Named WebKit storage isolation requires macOS 14 or newer; on macOS 12–13, Vision displays a warning and named profiles still isolate saved app preferences but fall back to the default WebKit storage container.

On first use, sign in to DeepSeek in the browser tab. Loop queue mode is enabled by default: add several instructions, edit, reorder, or remove each unsent message independently, enter any positive whole number of complete queue rounds (default 5) in loop mode, and configure the delay in seconds between queued messages (default 0) in either mode. The message list is shown in execution order, and edits are locked once a loop starts. Vision sends each instruction once per round, one by one in FIFO order, and automatically repeats the full queue until the selected round limit is reached. In both loop and one-shot FIFO modes, the optional delay is applied between every pair of messages, including the boundary between rounds; set it to 0 to send the next message as soon as the previous response finishes. In loop mode, press **Start loop** to begin the configured rounds. Each next round continues in the same DeepSeek conversation with all earlier queue responses in context. Turn **Loop queue** off to use one-shot FIFO behavior while keeping the same inter-message delay setting. Use **Pause** to finish the current website response and suspend the queue, then **Resume** to continue from the next unsent message without repeating the completed response; an uncertain in-flight request is marked interrupted for manual inspection before retrying. Queue loops interrupted by an app restart are paused for review and are never automatically replayed. This is an LLM-driven browser conversation loop: Vision does not itself access local repositories, run shell commands or tests, or independently verify external acceptance criteria. For engineering workflows, ask the model to use tools available in that DeepSeek session and state the evidence it checked.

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
- Browser tabs, per-tab workspace associations, instance-scoped browser rules, and instruction history are restored from local application preferences. Restored pending instructions remain paused until the user resumes them; work that was in flight at shutdown is marked interrupted to avoid silently duplicating a submission.
- Response completion uses assistant DOM text and a stability window. Validate it against live DeepSeek sessions before unattended use.

## Build a macOS installer

Vision can be packaged as a standard macOS installer package, following the same component-package layout used by Leaf Commander. The installer places `Vision.app` in `/Applications`.

Requirements: Flutter 3.47.4 (or compatible), a full Xcode installation, and the `pkgbuild` tool. When multiple Xcode versions are installed, the Makefile selects an `/Applications/Xcode*.app` installation automatically; override `DEVELOPER_DIR` to choose another one.

```bash
make pkg
```

The output is `dist/vision_1.0.0_darwin.pkg` (the version is read from `pubspec.yaml`). The app bundle targets macOS 12.0 or newer. Inspect it with `make verify`, or install it with `make install`. To build only the Release app bundle, run `make macos`.

The package is currently unsigned, matching the local-development package workflow used by Commander. It is suitable for local testing but is not a Developer ID–signed or notarized public release. The packaging target also normalizes bundle permissions so an app built under a restrictive shell `umask` remains readable and executable after installation by the root-owned Installer service.

## Session recovery and local data

Open tabs, their last HTTP(S) URLs, and recent instruction history are saved locally and restored at the next launch. Pending tasks are deliberately not sent automatically after a restart: press **Resume** in the affected tab's queue. A task that was running when the app stopped is marked **Paused**; retrying it is an explicit action because the website may already have received it. Up to 50 recent completed/failed tasks are retained per saved session; completed responses are available for future context handoff.

Session data is stored using the operating system's application-preferences storage through `shared_preferences`; it is local to the current user profile but is not encrypted by Vision. Prompts, responses, and URLs may contain sensitive data, so use an appropriately protected OS account. URL-embedded username/password credentials are removed before a URL is saved.
