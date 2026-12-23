# Silicon — Native AI Coding Agent for macOS

[![macOS build](https://github.com/akashmahlaz/swift-coding-agent/actions/workflows/tests.yml/badge.svg)](https://github.com/akashmahlaz/swift-coding-agent/actions/workflows/tests.yml)
[![GitHub license](https://img.shields.io/github/license/akashmahlaz/swift-coding-agent)](LICENSE)
[![GitHub stars](https://img.shields.io/github/stars/akashmahlaz/swift-coding-agent?style=social)](https://github.com/akashmahlaz/swift-coding-agent/stargazers)

Silicon is an open-source, native macOS coding agent and workspace editor built with Swift and SwiftUI. Work with your code, terminal, and AI models in one app—with multi-provider support, on-device model support where available, and tools for safer code edits.

## Screenshots

| Workspace and agent | Conversation history |
|:---:|:---:|
| ![Silicon workspace with project files and an active coding-agent conversation](docs/screenshots/workspace-agent.png) | ![Silicon conversation list and recent agent activity](docs/screenshots/conversation-history.png) |
| Provider settings | Agent session |
| ![Native provider settings with available model providers](docs/screenshots/provider-settings.png) | ![An agent conversation in the Silicon workspace](docs/screenshots/agent-session.png) |
| Developer workflow | Performance profile |
| ![Silicon workspace showing a coding-agent developer workflow](docs/screenshots/developer-workflow.png) | ![Silicon process memory profile in Xcode Instruments](docs/screenshots/performance-profile.png) |

<p align="center">
  <a href="#try-it">Quick start</a> ·
  <a href="#highlights">Features</a> ·
  <a href="CONTRIBUTING.md">Contributing</a> ·
  <a href="#architecture-details">Architecture</a>
</p>

> Part of the [AgenticOS ecosystem](https://github.com/akashmahlaz/AgenticOS), maintained as a separate, standalone coding-agent project.

## Highlights

- Native workspace with code editor, file browser, conversations, and integrated terminal.
- Connect external/custom model providers; Apple Foundation Models support is available on compatible Apple software and hardware.
- Built-in code search and analysis, workspace tools, MCP integration, and edit checkpoints.
- APFS copy-on-write shadow verification can test proposed changes in an isolated workspace before promoting them.

## Try it

**Requirements:** Apple Silicon Mac, Xcode 27.3 or later, and macOS 27.3 or later (the project deployment target). Some model and system integrations have additional Apple platform or provider requirements. Provider credentials are needed only for providers that require them.

```sh
git clone https://github.com/akashmahlaz/swift-coding-agent.git
cd swift-coding-agent
open agent.xcodeproj
```

In Xcode, select the `agent` scheme and run with **⌘R**. Build from Terminal with:

```sh
xcodebuild build -project agent.xcodeproj -target agent CODE_SIGNING_ALLOWED=NO
```

The repository includes an `agentTests` target, but its test action is not currently configured for `xcodebuild test`; CI currently verifies that the app builds. Contributions that repair and enable the test workflow are welcome.

## Contributing

Contributions are welcome, including bug reports, tests, docs, accessibility improvements, and provider integrations. Start with [CONTRIBUTING.md](CONTRIBUTING.md), browse issues labeled [`good first issue`](https://github.com/akashmahlaz/swift-coding-agent/labels/good%20first%20issue), or open an issue to discuss a larger change. Please report security concerns privately rather than posting exploit details publicly.

## Project map

`agent/Runtime/` contains the agent runtime and model adapters; `agent/Services/` contains workspace and macOS integrations; `agent/Models/` defines persistence and domain types; `agent/Views/` contains SwiftUI UI; and `agentTests/` contains unit tests.

## Architecture details

The following sections document the project’s implementation and algorithms for contributors who want to dig deeper.

### Core Algorithms & Power

Every retrieval, verification, diffing, and safety algorithm below runs **natively in-process on macOS** with zero external index databases or hidden files written to your repository.

### 1. Hybrid Personalized PageRank (PPR) Context Oracle
*File:* [`agent/Services/FrontierAlgorithms.swift`](agent/Services/FrontierAlgorithms.swift)

A live, in-memory code graph ranker (`rank_context`) that fuses three signals into one stationary distribution:
- **Static symbol & import reference edges** (`theta_ref = 1.0`, reverse edge weight `0.35`)
- **Git temporal co-change edges** from `GitCoChangeEngine` (`theta_co = 1.4 * log(1 + support)`)
- **Personalization teleportation vector** seeded by q-log RSJ-odds BM25 (`q = 0.05`) plus explicit seed files (`3x` weight)

Solves:
$$V_{t+1} = (1 - \alpha + \alpha \cdot \text{danglingMass}) V_0 + \alpha M V_t \quad (\alpha = 0.85)$$
using **Apple Silicon NEON-vectorized `Accelerate`** (`vDSP_vsubD` + `vDSP_svemgD`) with L1 convergence threshold `< 1e-6` (max 25 iterations).

### 2. q-Log RSJ-Odds IDF BM25 Ranker
*File:* [`agent/Services/WorkspaceIntelligence.swift`](agent/Services/WorkspaceIntelligence.swift)

Ranks candidate code search hit groups using BM25 with q-log Robertson–Sparck Jones odds IDF (`q = 0.05`), amplifying rare code symbols while preserving `snake_case` identifier integrity during tokenization.

### 3. APFS Copy-on-Write Shadow Workspaces & Speculative Racing
*File:* [`agent/Services/APFSShadowWorkspace.swift`](agent/Services/APFSShadowWorkspace.swift)

Uses Darwin `copyfile(3)` with `COPYFILE_CLONE | COPYFILE_RECURSIVE` to materialize instant, ~0 MB extra-disk shadow clones on the same APFS volume:
- **`verify_in_shadow`**: Applies risky multi-file patches inside the clone, runs test/build commands (`swift test`, `xcodebuild`, `pytest`, `npm test`, etc.), and atomically promotes **only modified files** back to the real workspace on success — or discards the clone with zero working-tree pollution.
- **`race_in_shadow`**: Races candidate patches in isolated APFS shadow clones and promotes the winning verified patch.
- Automatically cleans up stale shadow clones for a workspace.

### 4. Histogram Diff Engine
*File:* [`agent/Services/WorkspaceIntelligence.swift`](agent/Services/WorkspaceIntelligence.swift)

Pure-Swift implementation of `git diff --histogram` (`imara-diff` approach): finds the lowest-frequency common line (occurrence cap `64`) forming the longest contiguous anchor block, splits recursively around it, and falls back to Myers/LCS when no low-frequency anchor exists. Produces clean, function-aligned hunks without brace (`}`) tangling.

### 5. Hashline Line-Checksum Store
*File:* [`agent/Services/WorkspaceIntelligence.swift`](agent/Services/WorkspaceIntelligence.swift)

Tracks per-file **FNV-1a line hashes** and 4-hex `[PATH#TAG]` version tags on `read_file`:
- Guards against stale overwrites when files change outside the agent.
- Uses a 3-tuple neighbor guard for edit verification.
- Automatically strips echoed `42:a9f | ` display prefixes from model edit payloads.

### 6. FSEvents Zero-Polling Workspace Watcher
*File:* [`agent/Services/WorkspaceIntelligence.swift`](agent/Services/WorkspaceIntelligence.swift)

Single-stream macOS `FSEvents` watcher (`FileEvents | UseExtendedData`) capable of monitoring 100K+ files with one descriptor. Handles `MustScanSubDirs` full invalidation and automatically invalidates stale line-hash snapshots and git co-change caches whenever external tools (`git`, Xcode, formatters) mutate files.

### 7. Git Co-Change / Temporal Coupling Engine
*File:* [`agent/Services/WorkspaceIntelligence.swift`](agent/Services/WorkspaceIntelligence.swift)

Builds an in-memory sparse co-change graph from `git log --first-parent` (last `1,000` commits, filtering out noisy bulk/formatting commits touching `> 25` files). Cached by `HEAD` SHA and invalidated automatically via FSEvents. Powers `related_files` and feeds the Hybrid PPR Context Oracle.

### 8. Structural AST Skeletonizer & ARISE Lazy Def-Use Slicer
*File:* [`agent/Services/WorkspaceIntelligence.swift`](agent/Services/WorkspaceIntelligence.swift)

Zero-dependency code reduction tools:
- **`read_skeleton`**: Extracts structural outlines (types, signatures, imports) while stripping implementation bodies to fit large files in context.
- **`dataflow_slice`**: Cross-file lazy def-use slicing (`ARISE`-style) around a target symbol to trace definitions and usages without reading entire files.

### 9. Serialized On-Demand LSP Actor
*File:* [`agent/Services/WorkspaceIntelligence.swift`](agent/Services/WorkspaceIntelligence.swift)

On-demand JSON-RPC client supporting `SourceKit-LSP`, `clangd`, `pyright`, and `tsserver`. Strictly serializes **1 in-flight request per language server** to prevent stdio deadlocks, applies `±2` line declaration tolerance for `callHierarchy`, and auto-reaps idle servers after `180s` to minimize memory usage.

### 10. Compiler Error Deduplication + Auto-Anchored Diagnostic Windows
*File:* [`agent/Services/FrontierAlgorithms.swift`](agent/Services/FrontierAlgorithms.swift)

Parses compiler and test diagnostics across **Swift, Clang/C/C++, Rust, TypeScript, Go, and Python**, collapses cascading duplicates per file to the root-cause line(s), and automatically inlines `±10`-line FNV-1a hash-anchored code windows (`42:a9f | >>> ...`) inside the failing tool response — eliminating an extra `read_file` round-trip.

### 11. Online Thrashing / Cycle Detector
*File:* [`agent/Services/FrontierAlgorithms.swift`](agent/Services/FrontierAlgorithms.swift)

Lock-protected rolling 16-event ring buffer that detects repeated conceptual errors on the same file or command (`>= 2` occurrences) and injects a concise `<thrashing_guard>` directive to force a strategy shift before tokens are wasted looping on a dead-end fix.

### 12. Live Context Telemetry & Adaptive Compaction
*File:* [`agent/Services/FrontierAlgorithms.swift`](agent/Services/FrontierAlgorithms.swift)

Zero-allocation telemetry store tracking estimated prompt tokens, masked tool outputs, and compacted marathon turns so the UI can surface context pressure and token savings live.

### 13. Turn-Level & Hunk-Level Atomic Checkpoints
*File:* [`agent/Services/CodingWorkspaceEngine.swift`](agent/Services/CodingWorkspaceEngine.swift)

Every agent turn and batch edit records pre-edit snapshots supporting:
- **1-click turn rewind** (`revertTurn`)
- **Per-file revert** (`revertFile`)
- **Individual hunk revert** (`revertHunk`)
- **Batch rollback** (`revertLastBatch`)
- **Unified checkpoint diffs** (`diffTurnFile`, `diffAgainstCheckpoint`)

---

## Built-In Agent Tools

| Category | Tools |
| :--- | :--- |
| **Workspace & Search** | `repo_map`, `find_files`, `search_code`, `rank_context`, `related_files` |
| **Code Reading & Analysis** | `read_file`, `read_skeleton`, `dataflow_slice`, `lsp_query`, `project_diagnostics` |
| **Editing & Patching** | `edit_file`, `apply_patch` |
| **Shadow Verification** | `verify_in_shadow`, `race_in_shadow` |
| **Execution & Terminal** | `run_shell`, `start_process`, `read_process_output`, `stop_process`, `read_terminal_buffer` |
| **Git & Subagents** | `git_inspect`, `spawn_subagent` |
| **General & Web** | `get_current_datetime`, `search_web`, `fetch_webpage`, `calculate`, `search_conversations`, `open_url` |
| **Extensibility** | Dynamic tools from connected **MCP** servers (`stdio` JSON-RPC) |

---

## Native macOS Workspace Features

- **Integrated Coding Editor**: Native code editor pane (`CodeEditorView`), file explorer outline (`FileExplorerOutlineView`), and split workspace view (`WorkspaceEditorPaneView`).
- **Multi-Tab Terminal Drawer (`⌘J`)**: Native VT100 PTY terminal with multiple tabs, maximize, kill, and buffer inspection (`read_terminal_buffer`).
- **Multi-Provider & On-Device Runtime**: Apple `FoundationModels` (on-device & private cloud) alongside external/custom providers with Keychain-backed credentials and OAuth sign-in support.
- **Persistent Isolated Store**: SwiftData SQLite store at `~/Library/Application Support/akash.silicon/SiliconStore.sqlite`, isolated from other apps.
- **Native Integrations**: Voice dictation (on-device Speech), ScreenCaptureKit, App Intents, Core Spotlight indexing, menu bar quick agent, global hotkey panel, and Markdown conversation export.
- **Evaluation Harness**: Built-in APFS-backed evaluation runner (`AgentEvalHarness`).

---

## Project Structure

```text
.
├── agent/
│   ├── agentApp.swift                  # App entry, SwiftData store, teardown lifecycle
│   ├── ContentView.swift               # Main split workspace & agent canvas
│   ├── Intents/                        # App Intents integration
│   ├── Models/                         # SwiftData & provider/trace models
│   ├── Runtime/                        # AgentRuntime, AgentTools, FoundationModels & external clients
│   ├── Services/
│   │   ├── FrontierAlgorithms.swift    # Hybrid PPR, diagnostic anchoring, thrashing guard, telemetry
│   │   ├── WorkspaceIntelligence.swift # FSEvents, hashlines, Histogram diff, co-change, BM25, AST, LSP
│   │   ├── APFSShadowWorkspace.swift   # APFS CoW shadow verify & parallel patch racing
│   │   ├── CodingWorkspaceEngine.swift # Checkpoints, hunk revert, bounded subprocesses, shell/git/diag
│   │   ├── NativeMCPClient.swift       # Native MCP client & dynamic tool bridge
│   │   ├── AgentEvalHarness.swift      # Built-in evaluation harness
│   │   └── ...                         # Terminal, editor store, Keychain, Voice, ScreenCapture, Spotlight
│   └── Views/                          # SwiftUI editor, sidebar, terminal drawer, trace & diff views
├── agentTests/
│   └── AgentCoreTests.swift            # Swift Testing unit tests
├── skills/                             # Bundled workflow skills
└── agent.xcodeproj/                    # Xcode project (macOS 27.3+)
```

---

## Build & Run

**Requirements:**
- Apple Silicon Mac
- macOS **27.3+** (deployment target in `agent.xcodeproj/project.xcproj`)
- Xcode with Swift & Apple `FoundationModels` SDK support

**Steps:**
1. Clone this repository:
   ```bash
   git clone https://github.com/akashmahlaz/swift-coding-agent.git
   cd swift-coding-agent
   ```
2. Open `agent.xcodeproj` in Xcode.
3. Select the **`agent`** scheme and build/run (`⌘R`).
4. Run unit tests (`agentTests`) with `⌘U`.

---

## Relationship to AgenticOS

- **Parent ecosystem:** [akashmahlaz/AgenticOS](https://github.com/akashmahlaz/AgenticOS) — the low-level hardware control OS layer for LLMs.
- **This repository:** [akashmahlaz/swift-coding-agent](https://github.com/akashmahlaz/swift-coding-agent) — a **separate, standalone native macOS coding agent** built in Swift.
