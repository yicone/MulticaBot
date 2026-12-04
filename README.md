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
├── Platforms/iOS/          # Live Activities, AppIntents, notifications (iOS only)
├── Platforms/macOS/        # MenuBarExtra, local daemon, inspector (macOS only)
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

## Docs

- [SPEC.md](./SPEC.md) — product requirements and roadmap
- [AGENTS.md](./AGENTS.md) — contribution / agent conventions
