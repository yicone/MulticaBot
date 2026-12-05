# MulticaBot

Native Swift 6 + SwiftUI multiplatform client (iOS 17+ / macOS 14+) for managing **Multica** (Cloud or Self-hosted) tasks, agents, runtimes, and review gates — chat-first, inspired by Grok Bot workflows.

## Layout

```text
MulticaBot/
├── App/                    # Multiplatform @main entry (mock stores → MainRootView)
├── MulticaBot.xcodeproj/   # Generated Multiplatform app (see project.yml)
├── project.yml             # XcodeGen spec — regenerate with `xcodegen generate`
├── Packages/MulticaCore/   # Shared models, networking/SSE, stores, utils
├── SharedUI/               # Cross-platform SwiftUI components
├── Platforms/iOS/          # Live Activities (+ Widget Extension sources), AppIntents, notifications
├── Platforms/macOS/        # MenuBarExtra + global hotkey, local daemon, Inspector
├── AGENTS.md               # Agent coding guidelines
└── SPEC.md                 # Product & architecture spec
```

## Build the app

Open `MulticaBot.xcodeproj` in Xcode, or from the CLI:

```bash
# macOS
xcodebuild -project MulticaBot.xcodeproj -scheme MulticaBot \
  -destination 'platform=macOS' -configuration Debug build CODE_SIGNING_ALLOWED=NO

# iOS Simulator (SDK compile; needs a simulator runtime for device destinations)
xcodebuild -project MulticaBot.xcodeproj -scheme MulticaBot \
  -sdk iphonesimulator -configuration Debug build \
  CODE_SIGNING_ALLOWED=NO ONLY_ACTIVE_ARCH=YES ARCHS=arm64
```

Regenerate the Xcode project after editing `project.yml`:

```bash
xcodegen generate
```

## Build MulticaCore (SwiftPM)

```bash
cd Packages/MulticaCore
swift build
swift test
```

## Live Mode Connection

The app starts safely in **Demo (Mock)** mode when no credentials are configured. To connect to a real Multica Cloud or Self-hosted instance:

1. Open **Settings**:
   - **macOS**: `MulticaBot → Settings…` (`⌘,`) → **服务器与连接**
   - **iOS**: tap the gear icon (`⚙︎`) in the top-left toolbar
2. Select **Multica Cloud** (`https://api.multica.ai`) or **Self-Hosted** (enter your API base URL).
3. Enter your Multica Personal Access Token (`mul_...`). Tokens are stored **only in the system Keychain** and are never written to `UserDefaults` or read from `~/.multica`.
4. Click **测试连接** (`GET /api/me` + `GET /api/workspaces`). Diagnostics distinguish **网络不可达**, **鉴权失败**, **JSON 解析不匹配**, and **连接成功** with discovered Workspaces.
5. Pick a target **Workspace**, optionally add a read-only **GitHub PAT** (stored in Keychain) for inline diffs of private repository PRs, and click **保存并启用 Live**.

### Live Protocol & Mapping Summary

- **REST (`/api`) & Realtime (`/ws`)**: `Authorization: Bearer <token>` + `X-Workspace-Slug` / `X-Workspace-ID`. WebSocket authenticates via first-frame `{"type":"auth","payload":{"token":"..."}}` (never in URL query), maintains keepalive pings, and triggers REST catch-up on reconnect.
- **Dual-Track Sessions**: Combines Direct Chat sessions (`/api/chat/sessions`) and Active / In-Review / Blocked Issues (`/api/issues`).
- **PR & Diff (`pr_plus_github_diff`)**: Loads linked PRs via `GET /api/issues/{id}/pull-requests` and fetches unified diff from GitHub (`Accept: application/vnd.github.v3.diff`), falling back cleanly to PR summary + CI status + GitHub link when private/unavailable.
- **Review & Blockers**: Approve / Request Changes / Reject update Issue status (`PUT /api/issues/{id}` respecting `GET /api/issue-statuses`) and post comments (`POST /api/issues/{id}/comments`). **Approve marks the Issue Done and does not merge the GitHub PR.** Blockers support `AppRequest` (`/api/app-requests/{id}/approve|reject`), `blocked` Issue replies, and `chat:quick_actions` chips.

## Native integrations

The app starts in Mock mode, so everything below can be tried without a backend.

| Platform | Feature | Where |
| --- | --- | --- |
| Both | Adaptive `CodeDiffView`: single column in the iOS sheet, side by side in the macOS Inspector (and on any width of 520 pt or more) | `SharedUI/Diff` |
| iOS | Live Activity for a run on the Lock Screen and in the Dynamic Island | `Platforms/iOS/LiveActivities`, target `MulticaBotWidgets` |
| iOS | `DispatchMulticaTaskIntent` for the Action Button, Siri and Shortcuts | `Platforms/iOS/Intents` |
| iOS | `REVIEW_GATE_CATEGORY` notifications with `APPROVE_ACTION` / `REJECT_ACTION` | `Platforms/iOS/Notifications` |
| macOS | Menu bar popover (quick dispatch, active runs, pending reviews) and the ⌘⇧M quick dispatch panel | `Platforms/macOS/MenuBar` |
| macOS | Local `multica` daemon detection and start / restart / stop | `Platforms/macOS/LocalDaemon` |
| macOS | Inspector with the diff and the full terminal log | `Platforms/macOS/Inspector` |

### Project configuration

`project.yml` sets no `DEVELOPMENT_TEAM`. Before running on a device or distributing:

- **Signing**: pick a team for both `MulticaBot` and `MulticaBotWidgets`. The extension's bundle id must stay prefixed by the app's (`com.yicone.MulticaBot.Widgets`).
- **Live Activities**: `NSSupportsLiveActivities` is already set on the app. Activities are updated locally, so they stop updating once iOS suspends the app. Updating them from the server needs the Push Notifications capability, `pushType: .token` in `RunLiveActivityController`, and a backend that sends ActivityKit pushes. iOS only lets a foreground app start an activity, with one exception: `DispatchMulticaTaskIntent` is a `LiveActivityIntent`, so a task dispatched from Shortcuts, Siri or the Action Button gets its activity without the app being opened, provided the run starts within a few seconds of the dispatch. Any other run that begins after the app was left gets its activity when the app next comes forward while the run is still going; starting that one in the background needs push-to-start from the server. A finished run's activity stays on the Lock Screen for two minutes, or until the next run starts. It says how the run ended: 已完成 for a run with no review, and 已批准, 已请求修改 or 已拒绝 once its review is decided, each with its own glyph and colour (`RunActivityStage` in MulticaCore, shared with the widget extension). The data model has no failed run, so there is no failed state to show.
- **Watching a mock run**: the mock run takes a few seconds. Launch with `MULTICABOT_MOCK_STEP_DELAY_MS` (for example `5000`) to stretch each step so the Live Activity and the menu bar can be followed.
- **Notifications**: local review notifications need no capability. Remote ones need the Push Notifications capability (`aps-environment`) and a payload with `"category": "REVIEW_GATE_CATEGORY"` plus `issue_id` and `thread_id` next to `aps`. Add the Time Sensitive Notifications capability if they should break through Focus.
- **App Intents**: no capability. The Action Button binding is made by the user in Settings on a device that has one.
- **macOS App Sandbox**: explicitly disabled (`ENABLE_APP_SANDBOX[sdk=macosx*] = NO` and `Platforms/macOS/MulticaBot.macOS.entitlements` with `com.apple.security.app-sandbox = false`) so Live mode can read `~/.multica`, inspect other processes, and run `multica daemon` commands. When `multica` CLI or `~/.multica` is missing, both the sidebar footer and the macOS Settings window (`⌘,`) surface actionable setup guidance.
- **Daemon control in Mock mode** is a dry run that only reports the command. Real `multica daemon start|restart|stop` runs in Live mode.

### Conversation layout

`ConversationView` lays its rows out in a plain `VStack`, not a `LazyVStack`: a lazy stack anchored to the bottom could spin the main thread when the keyboard came up over a thread that was still streaming. Because every shown row is built, a thread opens on its latest 200 messages (`MessageWindow`) and reveals earlier ones a page at a time, while running pills and streaming indicators track scroll-viewport visibility and pause their animations when off-screen or inactive so off-screen rows consume zero idle CPU. Keep it that way unless the lazy stack is retested against that case.

## Docs

- [SPEC.md](./SPEC.md) — product requirements and roadmap
- [AGENTS.md](./AGENTS.md) — contribution / agent conventions
