# AGENTS.md — Multica Bot (iOS & macOS Universal Client)

## 1. Project Context & Source of Truth
This repository contains **Multica Bot**, a native Swift 6 + SwiftUI multiplatform client (iOS + macOS) inspired by Grok Bot's chat-first workflow for managing **Multica** (Cloud or Self-hosted) tasks, agents, runtimes, and review gates.

- Always consult `SPEC.md` for product requirements, domain model mappings, UI layout rules, and platform-specific features.
- Keep shared logic strictly separated from platform-specific code:
  - `Packages/MulticaCore`: Shared domain models, networking/SSE stream, state stores (`@Observable`), and utilities.
  - `SharedUI`: Cross-platform SwiftUI components and adaptive layouts.
  - `Platforms/iOS`: iOS-only features (`ActivityKit` Live Activities, `AppIntents`, push actions).
  - `Platforms/macOS`: macOS-only features (`MenuBarExtra`, global shortcuts, local daemon inspection, inspector panel).

---

## 2. Language, Framework & Multiplatform Rules
- **Swift & UI**: Target modern Swift (Swift 6 conventions where applicable) and SwiftUI (`iOS 17+` / `macOS 14+`). Prefer `@Observable` for state stores and clean, composable SwiftUI views.
- **Dual-Platform Compilation Guard**: Every change to shared code (`MulticaCore` or `SharedUI`) must remain compatible with **both iOS and macOS**.
  - Never use iOS-only APIs (`UIKit`, `ActivityKit`, `UIScreen`, `UIImpactFeedbackGenerator`) or macOS-only APIs (`AppKit`, `NSWorkspace`, `MenuBarExtra` global/desktop specifics) in shared modules without `#if os(iOS)` / `#if os(macOS)` guards—and even then, prefer placing platform APIs inside `Platforms/iOS` or `Platforms/macOS`.
- **No Unrequested Scope Creep**: Stick to the current milestone/prompt. Do not refactor unrelated files, invent new architectural layers, or add heavy third-party dependencies unless explicitly requested.

---

## 3. Workflow & Execution Discipline
1. **Plan Before Editing**: Before creating or modifying multiple files, briefly list the target files and responsibilities.
2. **Mock-First Validation**: When building UI and state flows before live backend integration is finalized, ensure a deterministic mock/simulation provider works so views and interactions can be exercised immediately.
3. **Verify & Summarize**: After making edits, summarize what changed, note any assumptions or TODOs clearly, and call out any platform-specific build/signing steps needed in Xcode.
4. **Security & Secrets**: Never hardcode API tokens or secrets. Store credentials via Keychain abstraction (`AuthManager`) and use placeholder/mock values in tests or previews.

---

## 4. Coding & UI Conventions
- Keep SwiftUI views modular: extract subviews and cards rather than dumping large layout trees into a single `body`.
- Design for chat-first clarity on small and large screens:
  - Collapse noisy execution logs into compact status pills by default with expandable detail.
  - Surface human-in-the-loop decisions (`ReviewGateCard`, `BlockerAlertCard`) clearly inside the conversation flow.
  - Keep composer input responsive even when an agent is actively running (supporting real-time steering/follow-up messages).
