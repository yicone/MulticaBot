# MulticaBot

Native Swift 6 + SwiftUI multiplatform client (iOS 17+ / macOS 14+) for managing **Multica** (Cloud or Self-hosted) tasks, agents, runtimes, and review gates — chat-first, inspired by Grok Bot workflows.

## Layout

```text
MulticaBot/
├── Packages/MulticaCore/   # Shared models, networking/SSE, stores, utils
├── SharedUI/               # Cross-platform SwiftUI components
├── Platforms/iOS/          # Live Activities, AppIntents, notifications
├── Platforms/macOS/        # MenuBarExtra, local daemon, inspector
├── AGENTS.md               # Agent coding guidelines
└── SPEC.md                 # Product & architecture spec
```

## Build MulticaCore

```bash
cd Packages/MulticaCore
swift build
swift test
```

iOS/macOS app targets still need an Xcode Multiplatform project that links `MulticaCore` and the SharedUI/Platform sources (Step 1 ships the package + UI/platform stubs).

## Docs

- [SPEC.md](./SPEC.md) — product requirements and roadmap
- [AGENTS.md](./AGENTS.md) — contribution / agent conventions
