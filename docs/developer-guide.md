# Pi Agent Rust — Developer Guide

## Table of Contents

1. [Project Overview](#project-overview)
2. [Repository Layout](#repository-layout)
3. [How It Works](#how-it-works)
   - [Application Startup](#application-startup)
   - [The Agent Loop](#the-agent-loop)
   - [Provider Streaming](#provider-streaming)
   - [Tool Execution](#tool-execution)
   - [Session Persistence](#session-persistence)
   - [Extension System](#extension-system)
4. [Core Modules Reference](#core-modules-reference)
5. [Key Types & Abstractions](#key-types--abstractions)
6. [Configuration Options](#configuration-options)
   - [Settings File](#settings-file-pipagentsettingsjson)
   - [CLI Arguments](#cli-arguments)
   - [Environment Variables](#environment-variables)
7. [Adding a New Provider](#adding-a-new-provider)
8. [Adding a New Tool](#adding-a-new-tool)
9. [Testing](#testing)
10. [Performance Notes](#performance-notes)

---

## Project Overview

`pi_agent_rust` is a high-performance Rust port of the Pi Agent CLI — an AI coding assistant that orchestrates LLM calls, file-system tools, and extensions to autonomously complete developer tasks.

**Goals of the Rust port:**
- Sub-100ms cold start (vs. 1–3s for the Node.js original)
- 4–12× faster on realistic workflows
- No unsafe code (`#![forbid(unsafe_code)]` enforced globally)
- Full feature parity with `pi-mono` (JSONL session format v3, same CLI flags)

---

## Repository Layout

```
pi_agent_rust/
├── Cargo.toml                  # Workspace manifest & feature flags
├── build.rs                    # Embeds git version via vergen-gix
├── src/
│   ├── main.rs                 # Binary entry point
│   ├── lib.rs                  # Library re-exports, jemalloc config
│   ├── cli.rs                  # Clap CLI definitions + extension flag parsing
│   ├── app.rs                  # Startup helpers (model selection, first-run auth)
│   ├── config.rs               # Config struct + settings.json loader
│   ├── auth.rs                 # Credential storage, OAuth flows
│   ├── models.rs               # Model registry (built-in + models.json overrides)
│   ├── provider.rs             # Provider trait, Context, ToolDef, StreamEvent
│   ├── providers/              # Provider back-ends (Anthropic, OpenAI, Gemini, …)
│   ├── agent.rs                # Core agent orchestration loop (~7 000 lines)
│   ├── tools.rs                # Built-in tools + ToolRegistry (~3 000 lines)
│   ├── session.rs              # JSONL session persistence (v3 format)
│   ├── session_store_v2.rs     # SQLite session index & fast resume
│   ├── extensions.rs           # Extension protocol, policy engine, WASM host
│   ├── extensions_js.rs        # QuickJS (rquickjs) runtime for JS extensions
│   ├── extension_dispatcher.rs # Request routing + dual-execution sampling
│   ├── tui.rs                  # Terminal UI (rich_rust)
│   ├── interactive/            # Interactive REPL (16 sub-modules)
│   ├── http/                   # HTTP client + SSE parser
│   ├── compaction.rs           # Message compaction to reduce context size
│   ├── conformance.rs          # Extension conformance test harness
│   ├── error.rs                # Unified error types
│   └── …                       # crypto, scheduler, keybindings, theme, etc.
├── tests/                      # ~150 integration test files
├── benches/                    # Criterion benchmarks
├── fuzz/                       # libFuzzer harnesses
├── docs/                       # Extensive documentation
└── legacy_pi_mono_code/        # Original TypeScript source (reference only)
```

---

## How It Works

### Application Startup

```
main()
 └─ main_impl()
     ├─ parse_cli_args()          # Clap + extension-flag extraction
     ├─ load_config()             # ~/.pi/agent/settings.json
     ├─ load_auth()               # ~/.pi/agent/auth.json
     ├─ resolve_session()         # Open or create JSONL session
     ├─ resolve_model()           # Select provider + model (interactive if unset)
     ├─ create_provider()         # Instantiate the chosen Provider impl
     ├─ create_agent()            # Wire up Agent with tools & extensions
     └─ run_mode()                # Dispatch: interactive | print | rpc
```

`app.rs:resolve_selection_with_auth()` drives the first-run flow: it loops until a valid (model, API key) pair is confirmed, supporting both API-key entry and OAuth device flows.

---

### The Agent Loop

`agent.rs` contains the main `run_loop()` method. High-level:

```
1. Append user message to conversation history
2. Emit AgentStart event
3. Loop (up to max_iterations):
   a. Build Context  (system prompt + messages + tool definitions)
   b. Stream completion from Provider
      → emit MessageStart / MessageUpdate / MessageEnd
   c. For each tool call in the response:
      → emit ToolExecutionStart
      → execute tool (possibly streaming partial results)
      → emit ToolExecutionEnd
      → append ToolResultMessage to history
   d. Run extension hooks (input / output / tool-call / tool-result)
   e. Drain steering/follow-up message queues
   f. Decide: loop again (tools returned) | idle | abort
4. Emit AgentEnd
5. Persist to session
6. Return final AssistantMessage
```

**Message queues** let callers inject mid-conversation messages:
- **Steering** — delivered after the current tool completes; good for corrections.
- **Follow-up** — delivered when the agent goes idle; good for new topics.

Both queues are configurable as `OneAtATime` or `All` (drain all queued messages at once).

---

### Provider Streaming

Every LLM back-end implements the `Provider` trait:

```rust
pub trait Provider: Send + Sync {
    fn name(&self) -> &str;
    fn api(&self) -> &str;
    fn model_id(&self) -> &str;

    async fn stream(
        &self,
        context: &Context,
        options: &StreamOptions,
    ) -> Result<Pin<Box<dyn Stream<Item = Result<StreamEvent>>>>>;
}
```

`StreamEvent` variants the agent consumes:

| Variant | Description |
|---|---|
| `TextDelta(text)` | Incremental text token |
| `ThinkingDelta(text)` | Extended-thinking token |
| `ToolCallStart(ToolCall)` | Beginning of a tool call |
| `ToolCallProgress(args)` | Partial JSON arguments |
| `ToolCallEnd` | Tool call fully received |
| `MessageStart / MessageEnd` | Completion lifecycle |
| `UsageUpdate` | Token usage metadata |
| `Error` | Provider-level error |

Providers live under `src/providers/`: `anthropic.rs`, `openai.rs`, `openai_responses.rs`, `azure.rs`, `bedrock.rs`, `gemini.rs`, `vertex.rs`, `copilot.rs`, `cohere.rs`, `gitlab.rs`.

---

### Tool Execution

The `Tool` trait:

```rust
#[async_trait]
pub trait Tool: Send + Sync {
    fn name(&self) -> &str;
    fn description(&self) -> &str;
    fn parameters(&self) -> serde_json::Value; // JSON Schema

    async fn execute(
        &self,
        id: &str,
        input: serde_json::Value,
        on_update: Option<Box<dyn Fn(ToolUpdate) + Send + Sync>>,
    ) -> Result<ToolOutput>;

    fn is_read_only(&self) -> bool { false }
}
```

**Built-in tools** (all registered in `ToolRegistry` at startup):

| Tool | Purpose |
|---|---|
| `read_file` | Read file content with optional line range |
| `write_file` | Create or overwrite a file |
| `edit_file` | Exact-string or regex-based inline edits |
| `hashline_edit` | Line-hash-addressed edits (conflict-safe) |
| `bash` | Execute shell commands |
| `grep` | ripgrep-compatible content search |
| `find_files` | Glob-based file discovery |
| `list_directory` | Directory listing |

Outputs exceeding the context budget are automatically head/tail-truncated (default 2 000 lines / 50 KB) with a metadata note attached to the result.

---

### Session Persistence

Sessions are stored as append-only JSONL files (format v3) under `~/.pi/agent/sessions/`.

Each line is a `SessionEntry`:

```rust
pub enum SessionEntry {
    Message(SessionMessageEntry),   // user/assistant/tool messages
    Metadata(SessionMetadataEntry), // title, timestamps, provider info
    Fork(SessionForkEntry),         // branch-point markers
}
```

A parallel **SQLite index** (`session-index.sqlite`, managed by `session_store_v2.rs`) enables fast session search and resume without re-scanning every JSONL file.

**Durability levels** (configurable):
- `strict` — fsync after every write
- `balanced` — fsync periodically
- `throughput` — OS-buffered, fastest

**Auto-compaction** (`compaction.rs`) kicks in when the conversation approaches the model's context limit. It summarises older turns while keeping recent messages verbatim, controlled by `reserveTokens` and `keepRecentTokens` settings.

---

### Extension System

Extensions add custom tools, hooks, and resources. They can be implemented in:
- **JavaScript** — executed in an embedded QuickJS runtime (`extensions_js.rs`)
- **WASM** — executed in an embedded Wasmtime runtime (`extensions.rs`, `wasm-host` feature)

**Extension lifecycle:**
1. Discovery — extensions declared in config or via `--extension` flag
2. Policy check — `ExtensionPolicyConfig` gates capability grants
3. Hooks fired during agent loop: `input`, `output`, `tool-call`, `tool-result`
4. Dual-execution sampling can run both a fast lane and a compatibility lane to detect regressions (controlled via `PI_EXT_DUAL_EXEC_SAMPLE_PPM`)

---

## Core Modules Reference

| Module | LOC | Role |
|---|---|---|
| `agent.rs` | ~7 000 | Orchestration: streaming, tools, hooks, queues |
| `auth.rs` | ~6 000 | OAuth flows, API-key storage, credential chain |
| `providers/` | ~5 000 | LLM back-end implementations |
| `interactive/` | ~5 000 | Interactive REPL mode |
| `tools.rs` | ~3 000 | Built-in tools + ToolRegistry |
| `session.rs` | ~3 000 | JSONL session read/write/branch |
| `compaction.rs` | ~2 000 | Context compaction |
| `extensions.rs` | ~1 800 | Extension protocol & policy |
| `config.rs` | ~1 300 | Settings loading & validation |
| `conformance.rs` | ~1 500 | Extension conformance test harness |
| `tui.rs` | ~700 | Terminal rendering |

---

## Key Types & Abstractions

### Messages

```rust
pub enum Message {
    User(UserMessage),
    Assistant(Arc<AssistantMessage>),
    ToolResult(Arc<ToolResultMessage>),
    Custom(CustomMessage),
}

pub enum ContentBlock {
    Text(TextContent),
    Thinking(ThinkingContent),
    Image(ImageContent),
    ToolCall(ToolCall),
}
```

### Agent Events

```rust
pub enum AgentEvent {
    AgentStart,
    AgentEnd { messages: Vec<Message> },
    TurnStart,
    TurnEnd,
    MessageStart,
    MessageUpdate { delta: ContentBlock },
    MessageEnd { message: AssistantMessage },
    ToolExecutionStart { call: ToolCall },
    ToolExecutionUpdate { update: ToolUpdate },
    ToolExecutionEnd { output: ToolOutput },
    AutoCompactionStart,
    AutoCompactionEnd,
    ExtensionError { error: String },
}
```

### Thinking Levels

`ThinkingLevel` controls extended-thinking budget:

```
Off | Minimal | Low | Medium | High | XHigh
```

Set via `--thinking <LEVEL>` or `defaultThinkingLevel` in settings.

---

## Configuration Options

### Settings File (`~/.pi/agent/settings.json`)

```jsonc
{
  // UI & display
  "theme": "dark",                     // Terminal color theme name
  "hideThinkingBlock": false,          // Hide <thinking> blocks from output
  "showHardwareCursor": false,         // Use terminal hardware cursor

  // Model defaults (overridable with --provider / --model)
  "defaultProvider": "anthropic",
  "defaultModel": "claude-sonnet-4-6",
  "defaultThinkingLevel": "medium",    // off | minimal | low | medium | high | xhigh
  "enabledModels": [],                 // Allowlist; empty = all models available

  // Startup behaviour
  "checkForUpdates": true,
  "quietStartup": false,

  // Session storage
  "sessionStore": "jsonl",             // jsonl | sqlite
  "sessionDurability": "balanced",     // strict | balanced | throughput

  // Context compaction
  "compaction": {
    "enabled": true,
    "reserveTokens": 8192,            // Tokens reserved for the next response
    "keepRecentTokens": 16384         // Recent tokens preserved verbatim
  },

  // Message queue behaviour
  "steeringMode": "one-at-a-time",    // all | one-at-a-time
  "followUpMode": "one-at-a-time",    // all | one-at-a-time

  // Extension policy
  "extensionPolicy": {
    "profile": "balanced",            // safe | balanced | permissive
    "defaultPermissive": false,
    "allowDangerous": false
  },

  // Tool-repair policy
  "repairPolicy": {
    "mode": "suggest"                 // off | suggest | auto-safe | auto-strict
  },

  // Extension risk / sampling
  "extensionRisk": {
    "enabled": true,
    "alpha": 0.05,                    // EMA smoothing factor for overhead tracking
    "windowSize": 100                 // Sample window for risk estimation
  }
}
```

### CLI Arguments

```
USAGE:
    pi [OPTIONS] [ARGS...]

ARGS:
    [ARGS...]          Initial prompt text or file paths

OPTIONS:
    --provider <NAME>  Override default provider
    --model <ID>       Override default model
    --api-key <KEY>    Supply API key inline (not recommended for scripts)
    --session <PATH>   Explicit session file path
    --continue         Resume the most recent session
    --no-session       Single-shot mode; do not persist session
    --thinking <LVL>   Extended thinking level (off|minimal|low|medium|high|xhigh)
    --print            Non-interactive output (stream to stdout)
    --mode <MODE>      rpc | interactive | print
    --extension <NAME> Enable a named extension
    --extension-policy <P>  safe | balanced | permissive
    --repair-policy <M>     off | suggest | auto-safe | auto-strict
```

### Environment Variables

**Authentication:**

| Variable | Provider |
|---|---|
| `ANTHROPIC_API_KEY` | Anthropic |
| `OPENAI_API_KEY` | OpenAI |
| `GOOGLE_API_KEY` | Google Gemini |
| `AZURE_OPENAI_KEY` | Azure OpenAI |
| `AWS_ACCESS_KEY_ID` / `AWS_SECRET_ACCESS_KEY` | AWS Bedrock |

API keys set in the environment take highest priority, ahead of `auth.json`.

You can also prefix a value in `auth.json` with `$ENV:` to read from an environment variable at runtime:
```json
{ "apiKey": "$ENV:MY_CUSTOM_KEY" }
```

**Extension & runtime tuning:**

| Variable | Purpose |
|---|---|
| `PI_EXT_DUAL_EXEC_SAMPLE_PPM` | Dual-execution sampling rate (parts per million) |
| `PI_EXT_IO_URING_MAX_QUEUE_DEPTH` | io_uring queue depth for extension I/O |
| `PI_HOSTCALL_SUPERINSTRUCTION_MIN_SUPPORT` | Minimum support threshold for superinstructions |
| `PI_PERF_TELEMETRY` | Enable internal performance metrics collection |

---

## Adding a New Provider

1. Create `src/providers/myprovider.rs`.
2. Implement the `Provider` trait (see `src/provider.rs` for the trait definition).
3. Parse the provider's SSE/REST format into `StreamEvent` variants.
4. Register the provider in `src/providers/mod.rs` and in `app.rs:create_provider()`.
5. Add model entries to `src/models.rs` (or the user's `~/.pi/agent/models.json`).
6. Add integration tests under `tests/provider_myprovider.rs`.

The existing `anthropic.rs` is the most complete reference; `openai.rs` is a simpler starting point for REST+SSE providers.

---

## Adding a New Tool

1. Implement the `Tool` trait for your struct (see `src/tools.rs`).
2. Return a JSON Schema object from `parameters()` — the LLM uses this to construct calls.
3. Handle streaming updates via the `on_update` callback for long-running operations.
4. Register the tool in `ToolRegistry::default()` inside `tools.rs`.
5. Mark `is_read_only()` as `true` if the tool never writes to the file system or executes code (allows safe use under `extensionPolicy.profile = "safe"`).

```rust
pub struct MyTool;

#[async_trait]
impl Tool for MyTool {
    fn name(&self) -> &str { "my_tool" }
    fn description(&self) -> &str { "Does something useful." }
    fn parameters(&self) -> serde_json::Value {
        serde_json::json!({
            "type": "object",
            "properties": {
                "input": { "type": "string", "description": "The input value" }
            },
            "required": ["input"]
        })
    }

    async fn execute(
        &self,
        _id: &str,
        input: serde_json::Value,
        _on_update: Option<Box<dyn Fn(ToolUpdate) + Send + Sync>>,
    ) -> Result<ToolOutput> {
        let text = input["input"].as_str().unwrap_or("").to_string();
        Ok(ToolOutput::text(format!("Result: {text}")))
    }
}
```

---

## Testing

```
tests/
├── provider_*.rs       # Provider auth, streaming, error handling
├── tools_*.rs          # Tool execution & security hardening
├── session_*.rs        # JSONL persistence, branching, SQLite sync
├── extensions_*.rs     # Extension lifecycle, conformance
├── e2e_*.rs            # Full agent loops with mocked providers
└── validate_*.rs       # Schema & contract validation
```

**Running tests:**

```bash
# All tests
cargo test

# Specific module
cargo test session

# Integration tests only
cargo test --test '*'

# Benchmarks
cargo bench

# Fuzz (requires nightly + cargo-fuzz)
cargo +nightly fuzz run <target>
```

**Key test utilities:**
- **VCR mode** (`src/vcr.rs`) — record/replay HTTP interactions for deterministic provider tests.
- **Mock providers** — test doubles for all LLM back-ends.
- **Snapshot testing** — [`insta`](https://insta.rs/) for output diffs.
- **Property testing** — [`proptest`](https://proptest-rs.github.io/proptest/) for session and message types.

**CI gates:** zero compiler warnings (`-D warnings`), all tests green, binary size ≤ 22 MB, no performance regressions on benchmark suite.

---

## Performance Notes

- **Allocator**: jemalloc is used by default (`jemalloc` Cargo feature). Disable with `--no-default-features` if profiling with the system allocator.
- **Async runtime**: `asupersync` (a structured-concurrency runtime) is used instead of Tokio directly, though `tokio-via-asupersync` provides Tokio compatibility.
- **Binary size budget**: 22 MB (CI enforced). Avoid pulling in large dependencies without justification.
- **Session I/O**: JSONL append is O(1). Prefer `sessionDurability = "throughput"` in development; use `"strict"` in production environments where crash safety matters.
- **Context compaction**: Triggered automatically; tweak `reserveTokens` and `keepRecentTokens` if you observe excessive compaction on long tasks.
