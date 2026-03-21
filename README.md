<p align="center">
  <img src="pi_agent_rust_illustration.webp" alt="Pi Agent Rust" width="600"/>
</p>

<h1 align="center">pi_agent_rust</h1>

<p align="center">
  <strong>High-performance AI coding agent CLI written in Rust</strong>
</p>

A fork of [rcythr/pi_agent_rust](https://github.com/rcythr/pi_agent_rust),
which is itself a fork of [Dicklesworthstone/pi_agent_rust](https://github.com/Dicklesworthstone/pi_agent_rust),
a Rust port of [Pi Agent](https://github.com/badlogic/pi) by Mario Zechner,
made with his blessing.

This fork is maintained by [@daveman1010221](https://github.com/daveman1010221)
and [@rcythr](https://github.com/rcythr), and is likely to diverge from upstream
in directions that won't be accepted as PRs there.

## Nix Packaging

This repo includes a Nix flake for building `pi_agent_rust` directly from source.

### As a flake input
```nix
{
  inputs = {
    pi-agent-rust.url             = "github:daveman1010221/pi_agent_rust";
    pi-agent-rust.inputs.nixpkgs.follows      = "nixpkgs";
    pi-agent-rust.inputs.rust-overlay.follows = "rust-overlay";
  };
}
```

Then reference the package:
```nix
pi-agent-rust.packages.${system}.default
```

Or via the overlay:
```nix
overlays = [ pi-agent-rust.overlays.default ];
# pkgs.pi-agent-rust is then available
```

### Direct build
```bash
nix build github:daveman1010221/pi_agent_rust
./result/bin/pi --version
```

### Nix build notes

- Requires Rust nightly (2024 edition features)
- Build time is significant (~7–40 minutes depending on hardware) due to
  embedded wasmtime, cranelift, swc, and QuickJS runtimes
- Tests are disabled (`doCheck = false`) as several require filesystem/network
  access blocked in the Nix sandbox
- `models.generated.ts` is fetched from `badlogic/pi-mono` at build time to
  satisfy an `include_str!` in `src/models.rs`

### Binaries

The main binary is `pi`. Additional binaries (`ext_*`, etc.) are also installed
but are internal tooling for the extension conformance test suite.

## Quick Start
```bash
# Start an interactive session
pi

# Ask a question about your codebase
pi "Summarize the architecture in src/"

# Attach a file
pi @src/main.rs "Explain startup flow"

# Single-shot mode (no session)
pi -p "What does this error mean?" < error.log

# Continue your last session
pi --continue
```

## Key Features

- **Fast**: single static binary, <100ms startup, no Node/Bun runtime
- **Low memory**: ~67MB RSS in realistic sessions vs 820MB+ for the Node original
- **7 built-in tools**: `read`, `write`, `edit`, `bash`, `grep`, `find`, `ls`
- **Session persistence**: JSONL tree format with branching support
- **Extended thinking**: `--thinking off|minimal|low|medium|high|xhigh`
- **Multi-provider**: Anthropic, OpenAI, Gemini, Cohere, Azure, Bedrock, Vertex,
  Copilot, GitLab, and many OpenAI-compatible endpoints
- **Extension system**: JS/TS extensions run in embedded QuickJS, no Node required
- **No unsafe code**: `#![forbid(unsafe_code)]` project-wide

## Configuration
```bash
export ANTHROPIC_API_KEY="sk-ant-..."
pi "Hello"
```

Settings live in `~/.pi/agent/settings.json`. See upstream docs for full
configuration reference.

## Dependencies

- `fd` — required for the `find` tool
- `rg` (ripgrep) — required for the `grep` tool

## License

`pi_agent_rust` is MIT licensed. See [LICENSE](LICENSE).
