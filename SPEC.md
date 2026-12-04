# Project Spec: Multica Bot (iOS & macOS Universal Client)

## 1. 产品愿景与核心交互范式
构建一个类似 **Grok Bot** 交互形态的原生多端客户端（iOS + macOS），连接 **Multica**（Cloud 或 Self-hosted 实例）。

- **核心理念**：去看板化（De-boardify），强对话流（Chat-first）。将 Multica 的 Agent 映射为即时通讯软件中的“AI 同事”，将 Issue/Task 映射为对话线程，将工具调用与运行日志折叠为动态胶囊，将 Review 门禁映射为聊天流中的原生交互审批卡片。
- **双端协同定位**：
  - **iOS 端**：主打“碎片触发与随时拍板”——锁屏灵动岛（Live Activities）盯盘、Action Button 语音派单、通知栏快捷 Approve、单栏移动端精简 Diff 预览。
  - **macOS 端**：主打“桌面常驻与深度检视”——菜单栏（MenuBarExtra）极速唤起、全局快捷键（`⌘⇧M`）随手派活、三栏式（会话列表 + 对话流 + 实时代码 Diff/终端日志检视器）分屏布局、直接检测并管理本机运行的 Multica Daemon 状态。

---

## 2. 技术栈与项目工程结构（供 Cursor 初始化使用）

### 2.1 技术选型
- **语言与框架**：Swift 6.0, SwiftUI (iOS 17.0+ / macOS 14.0+), SwiftData（本地消息与会话缓存）, Observation (`@Observable`)。
- **网络与实时通信**：`URLSession` + `AsyncSequence` 实现 SSE (Server-Sent Events) / WebSocket 流式事件订阅，支持断点重连与多 Workspace 切换。
- **跨端代码复用策略**：采用单个 Xcode Multiplatform Target（或 `MulticaCore` 本地 Swift Package + iOS/macOS App Targets），确保数据模型、API Client、SSE 状态机、Markdown 渲染引擎 100% 共享，仅在导航容器与系统原生特性（Live Activities vs. MenuBarExtra）做条件编译（`#if os(iOS)` / `#if os(macOS)`）。

### 2.2 目录结构规范
```text
MulticaBot/
├── Packages/
│   └── MulticaCore/                  # 跨端共享核心层 (100% Shared)
│       ├── Models/                   # Workspace, Agent, Runtime, Issue, Run, Message, DiffSummary
│       ├── Networking/               # MulticaAPIClient, SSEEventStream, AuthManager (Keychain)
│       ├── Store/                    # ChatStore, AgentStore, RuntimeStore (@Observable)
│       └── Utils/                    # DiffParser, RelativeTimeFormatter
├── SharedUI/                         # 跨端共享 SwiftUI 视图组件
│   ├── Components/
│   │   ├── ChatBubbleView.swift      # 用户指令与 Agent 回复气泡
│   │   ├── LiveRunPillView.swift     # 折叠式工具调用/终端执行进度胶囊
│   │   ├── ReviewGateCard.swift      # 嵌入式代码审查与 Approve/Reject 交互卡片
│   │   ├── BlockerAlertCard.swift    # 权限请求/人工介入阻塞卡片
│   │   └── OmniComposerView.swift    # 支持 @Agent/@Skill/图片上传/语音转文字的输入框
│   ├── Diff/
│   │   └── CodeDiffView.swift        # 自适应双端的代码差异渲染器（iOS单栏 / macOS并排）
│   └── Navigation/
│       └── MainRootView.swift        # 响应式导航外壳
├── Platforms/
│   ├── iOS/
│   │   ├── LiveActivities/           # ActivityKit 灵动岛与锁屏实时进度组件
│   │   ├── Intents/                  # AppIntents (Action Button 语音派单 & Siri 快捷指令)
│   │   └── Notifications/            # UNNotificationAction (锁屏长按直接 Approve)
│   └── macOS/
│       ├── MenuBar/                  # MenuBarExtra 顶部状态栏常驻悬浮窗与全局快捷键
│       ├── LocalDaemon/              # 检测本机 multica daemon 进程状态与快捷重启
│       └── Inspector/                # macOS 右侧可折叠 Inspector 面板（完整终端日志 & Diff）
```

---

## 3. 核心领域模型映射 (Domain Models)

在 `MulticaCore/Models` 中定义以下核心数据结构，映射 Multica 后端实体：

1. **`ServerProfile`**:
   - `id: UUID`
   - `name: String`
   - `baseURL: URL`（支持官方 Cloud 或自托管地址）
   - `apiToken: String`（存 Keychain）
   - `workspaceId: String`
2. **`AgentContact`**（映射 Multica Agent）:
   - `id: String`
   - `name: String`
   - `role: String`（e.g., `claude`, `codex`, `cursor`）
   - `model: String`
   - `runtimeId: String`
   - `status: AgentStatus`（`.idle`, `.running`, `.waitingReview`, `.offline`）
   - `avatarSymbol: String`
3. **`RuntimeNode`**（映射宿主执行机）:
   - `id: String`
   - `hostname: String`
   - `os: String`
   - `status: RuntimeStatus`（`.online`, `.unstable`, `.offline`）
   - `activeRunCount: Int`
   - `maxConcurrency: Int`
4. **`ChatThread`**（映射单聊 Agent 或 Squad 群聊）:
   - `id: String`
   - `title: String`
   - `isGroup: Bool`
   - `participants: [AgentContact]`
   - `activeIssueId: String?`
   - `unreadCount: Int`
   - `lastActivityAt: Date`
5. **`ChatMessageItem`**（对话流中的多态消息项，遵循 `Identifiable`）:
   - `.userPrompt(text: String, attachments: [URL])`
   - `.agentText(markdown: String, isStreaming: Bool)`
   - `.liveRunStatus(runId: String, currentStep: String, elapsedSeconds: Int, logs: [String], isCompleted: Bool)`
   - `.reviewGate(issueId: String, title: String, filesChanged: Int, additions: Int, deletions: Int, summary: String, status: ReviewDecision)`
   - `.blockerQuestion(issueId: String, prompt: String, options: [String], selectedOption: String?)`

---

## 4. 界面与交互规范 (UI/UX Specifications)

### 4.1 响应式导航布局 (`MainRootView`)
- **iOS (`horizontalSizeClass == .compact`)**:
  - 底部三 Tab 导航：**`消息 (Chats)`**、**`团队与算力 (Agents & Runtimes)`**、**`审批收件箱 (Inbox)`**。
  - 顶部保留紧凑状态胶囊，显示在线 Runtime 数量及待审批数量。
- **macOS (`NavigationSplitView` 三栏布局)**:
  - **左栏 (Sidebar, 240pt)**：Workspace 切换器 + 置顶“总调度 Bot (Lead Agent)” + 在线 Agent 会话列表 + Squad 群聊 + 底部本机 Runtime 状态指示灯。
  - **中栏 (Primary Chat, 自适应宽度)**：高密度对话流 + 底部多行输入框（支持 `⌘+Enter` 发送、`@` 唤起 Agent/Skill 自动补全浮层）。
  - **右栏 (Detail Inspector, 可折叠, 380pt+)**：点击对话中的 `LiveRunPillView` 或 `ReviewGateCard` 时，在右侧直接展开完整的语法高亮 Diff 对比视图或实时 ANSI 终端输出流，无需遮挡主对话。

### 4.2 核心组件设计细节
1. **`LiveRunPillView`（执行进度折叠胶囊）**：
   - 默认收起为单行高信息密度状态条：`[旋转微光图标] 正在执行: npm run test · 已耗时 38s [展开日志 ⌄]`。
   - 避免终端长文本刷屏破坏对话阅读节奏；用户点击后平滑展开等宽字体（Monospaced）滚动日志框。
2. **`ReviewGateCard`（嵌入式审批卡片）**：
   - 当 Issue 进入 `in_review` 状态时自动插入对话流底部。
   - 展示核心变更摘要、修改文件数、增删行数徽章（`+124` 绿色 / `-38` 红色）。
   - 提供三个操作按钮：
     - **`Approve & Merge`**（主色调实心按钮，调用 API 推进状态并触发乐观 UI 更新）。
     - **`View Diff`**（iOS 弹出全屏单栏 Diff Sheet；macOS 在右侧 Inspector 栏打开并排 Diff）。
     - **`Request Changes`**（点击后自动将输入框聚焦并填入 `@Agent 修改意见: ` 前缀）。
3. **运行中插话纠偏 (Steer Running Agent)**：
   - 当 Agent 处于 `.running` 状态时，输入框不禁用，占位符变为 `Agent 正在运行中，发送消息可实时插话纠偏...`。发送后调用 Multica 的 Steer/Comment 接口将新指令注入当前 Run 上下文。

---

## 5. 平台专属原生特性 (Platform-Specific Features)

### 5.1 iOS 专属能力 (`Platforms/iOS`)
1. **灵动岛与锁屏实时活动 (`ActivityKit`)**：
   - 当发起耗时 Run 时启动 `MulticaRunAttributes` Live Activity。
   - 灵动岛紧凑态（Compact）：左侧 Agent 图标，右侧圆形进度指示器或当前步骤简写。
   - 锁屏横幅态：显示 Issue 标题、当前执行命令、已耗时，以及当状态变为 `in_review` 时变为高亮提醒状态。
2. **Action Button 极速语音派单 (`AppIntents`)**：
   - 实现 `DispatchMulticaTaskIntent`，支持在 iOS 设置中绑定到侧边 Action Button 或锁屏小组件。
   - 触发后直接调用系统语音识别录制需求，确认后静默创建 Issue 并指派给默认 Lead Agent。
3. **可交互推送通知 (`UNUserNotificationCenter`)**：
   - 注册 `REVIEW_GATE_CATEGORY`，包含 `APPROVE_ACTION` 与 `REJECT_ACTION`，允许用户在锁屏界面长按推送直接批准 PR。

### 5.2 macOS 专属能力 (`Platforms/macOS`)
1. **菜单栏常驻助手 (`MenuBarExtra`)**：
   - 在 macOS 顶部状态栏显示 Multica 图标及待审批角标数字。
   - 点击弹出精简 Popover（`400x520`）：支持快速输入一句话派发任务、查看当前正在跑的 Run 进度、一键处理待办 Review。
   - 支持注册全局热键（如 `Option + Space` 或 `Command + Shift + M`）在任何应用上层呼出快速派单浮窗。
2. **本地 Runtime 感知 (`LocalDaemonMonitor`)**：
   - 定期检测本机是否存在活跃的 `multica` daemon 进程（通过检查本地端口或进程状态）。
   - 若本机作为 Runtime 节点，在状态栏提供一键启动/重启本地 Agent Runtime 的快捷开关。

---

## 6. 给 Cursor 的分步实现指令 (Implementation Roadmap)

请按以下阶段顺序生成代码，每完成一个阶段确保双端均能无报错编译（`Build Succeeded`）：

- **Step 1: 骨架与核心模型**：搭建 Multiplatform SwiftUI 工程结构，完成 `MulticaCore` 中的数据模型定义及 Mock 数据生成器（用于无后端时的 UI 预览）。
- **Step 2: 网络层与 SSE 事件流**：实现 `MulticaAPIClient`（支持配置 Server URL 与 Token）及基于 `URLSession.bytes` 的 SSE 实时流解析器，将后端事件映射为 `ChatMessageItem` 更新。
- **Step 3: 跨端对话流与核心卡片**：实现 `MainRootView` 的双端自适应布局，完成 `ChatBubbleView`、`LiveRunPillView`、`ReviewGateCard` 和支持 `@` 提及的 `OmniComposerView`。
- **Step 4: Diff 渲染器与原生特性接入**：实现自适应双端的 `CodeDiffView`，随后分别接入 iOS 的 `ActivityKit` 灵动岛组件与 macOS 的 `MenuBarExtra` 菜单栏模块。
