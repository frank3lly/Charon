# Sub-Spec 006: Build System, CLI & CI Pipeline

**Spec ID:** `006_build_system`  
**Parent Phase:** [000_foundation](000_foundation.md)  
**Deliverable ID:** `000-07`, `000-08`  
**Target Zig Version:** `0.14.0`  
**Target Files:**
- `build.zig`
- `build.zig.zon`
- `src/main.zig`
- `src/root.zig`
- `.github/workflows/ci.yml`

---

## 1. Overview & Goal

This sub-spec defines the project module structure, the CLI argument parser, the main application event loop wiring, the `build.zig` configuration for Zig 0.14.0, and the automated GitHub Actions CI pipeline.

```
                  ┌────────────────────────────────────────┐
                  │               src/main.zig             │
                  │  - CLI Argument Parser                 │
                  │  - Main Event Loop Coordination        │
                  └───────┬───────────────┬────────┬───────┘
                          │               │        │
               ┌──────────▼─────┐  ┌──────▼──────┐ │
               │ src/net/       │  │ src/event/  │ │
               │  - listener    │  │  - event    │ │
               │  - connection  │  │  - ring_buf │ │
               │  - upstream    │  └──────┬──────┘ │
               └──────────┬─────┘         │        │
                          │        ┌──────▼──────┐ │
                          └───────▶│ src/tui/    │◀┘
                                   │  - terminal │
                                   │  - app      │
                                   │  - view     │
                                   └─────────────┘
```

---

## 2. Directory & Module Layout

The codebase MUST be organized into clean, decoupled modules:

```
Charon/
├── build.zig
├── build.zig.zon
├── .github/
│   └── workflows/
│       └── ci.yml
└── src/
    ├── main.zig              // CLI entry point & main event loop
    ├── root.zig              // Library package root re-exporting all submodules
    ├── net/
    │   ├── mod.zig
    │   ├── listener.zig
    │   ├── connection.zig
    │   └── upstream.zig
    ├── http/
    │   ├── mod.zig
    │   ├── types.zig
    │   ├── request_parser.zig
    │   └── response_parser.zig
    ├── proxy/
    │   ├── mod.zig
    │   └── pipeline.zig
    ├── event/
    │   ├── mod.zig
    │   ├── event.zig
    │   └── ring_buffer.zig
    └── tui/
        ├── mod.zig
        ├── terminal.zig
        ├── view.zig
        └── app.zig
```

---

## 3. Package Root (`src/root.zig`)

`src/root.zig` exports all modules and aggregates test suites:

```zig
const std = @import("std");

pub const net = @import("net/mod.zig");
pub const http = @import("http/mod.zig");
pub const proxy = @import("proxy/mod.zig");
pub const event = @import("event/mod.zig");
pub const tui = @import("tui/mod.zig");

test "all tests" {
    std.testing.refAllDecls(@This());
    _ = @import("net/listener.zig");
    _ = @import("http/request_parser.zig");
    _ = @import("http/response_parser.zig");
    _ = @import("net/upstream.zig");
    _ = @import("event/ring_buffer.zig");
    _ = @import("tui/view.zig");
    _ = @import("tui/app.zig");
}
```

---

## 4. CLI Argument Parser & Main Entry Point (`src/main.zig`)

### 4.1 CLI Configuration Struct

```zig
const std = @import("std");
const Charon = @import("Charon");

pub const CliConfig = struct {
    bind_address: []const u8 = "127.0.0.1",
    port: u16 = 8080,
    no_tui: bool = false,
    verbose: bool = false,

    pub fn printHelp() void {
        const help_text =
            \\USAGE:
            \\    charon [OPTIONS]
            \\
            \\OPTIONS:
            \\    -p, --port <PORT>        Proxy listen port [default: 8080]
            \\    -b, --bind <ADDR>        Bind address [default: 127.0.0.1]
            \\        --no-tui             Run in headless mode (stdout logging)
            \\    -v, --verbose            Enable verbose debug logs
            \\    -V, --version            Print version information and exit
            \\    -h, --help               Print this help menu and exit
            \\
            \\EXAMPLES:
            \\    charon
            \\    charon -p 9090
            \\    charon --bind 0.0.0.0 --port 8080 --no-tui
            \\
        ;
        std.debug.print("{s}", .{help_text});
    }
};
```

### 4.2 Main Function Lifecycle

```zig
pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    // 1. Parse CLI Arguments
    var cli_config = CliConfig{};
    var args = try std.process.argsWithAllocator(allocator);
    defer args.deinit();

    _ = args.skip(); // skip binary name

    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            CliConfig.printHelp();
            return;
        } else if (std.mem.eql(u8, arg, "-V") or std.mem.eql(u8, arg, "--version")) {
            std.debug.print("Charon v0.1.0\n", .{});
            return;
        } else if (std.mem.eql(u8, arg, "-p") or std.mem.eql(u8, arg, "--port")) {
            const port_str = args.next() orelse {
                std.log.err("Missing argument for {s}", .{arg});
                std.process.exit(1);
            };
            cli_config.port = std.fmt.parseInt(u16, port_str, 10) catch {
                std.log.err("Invalid port number: '{s}'", .{port_str});
                std.process.exit(1);
            };
        } else if (std.mem.eql(u8, arg, "-b") or std.mem.eql(u8, arg, "--bind")) {
            cli_config.bind_address = args.next() orelse {
                std.log.err("Missing argument for {s}", .{arg});
                std.process.exit(1);
            };
        } else if (std.mem.eql(u8, arg, "--no-tui")) {
            cli_config.no_tui = true;
        } else if (std.mem.eql(u8, arg, "-v") or std.mem.eql(u8, arg, "--verbose")) {
            cli_config.verbose = true;
        } else {
            std.log.err("Unknown option: '{s}'\n", .{arg});
            CliConfig.printHelp();
            std.process.exit(1);
        }
    }

    // 2. Initialize Event Bus Ring Buffer
    const RB = Charon.event.RingBuffer(1024);
    const event_ring = try RB.init(allocator);
    defer event_ring.deinit();

    // 3. Initialize TCP Listener
    var listener = try Charon.net.TcpListener.init(allocator, .{
        .bind_address = cli_config.bind_address,
        .port = cli_config.port,
    });
    defer listener.deinit();
    try listener.start();

    // 4. Initialize TUI (if not --no-tui)
    var app: ?Charon.tui.App = null;
    if (!cli_config.no_tui) {
        var tui_app = try Charon.tui.App.init(allocator, cli_config.port);
        try tui_app.terminal.enableRawMode();
        app = tui_app;
    }
    defer {
        if (app) |*a| a.deinit();
    }

    // 5. Main Coordination Loop
    var event_drain_buf: [32]Charon.event.Event = undefined;

    while (true) {
        // A. Step network listener (10ms timeout)
        _ = try listener.tick(10);

        // B. Drain new events from ring buffer into TUI app
        const read_count = event_ring.read(&event_drain_buf);
        if (read_count > 0 and app != null) {
            for (event_drain_buf[0..read_count]) |ev| {
                try app.?.events.append(ev);
            }
        }

        // C. Process TUI user input & redraw frame
        if (app) |*a| {
            const key = a.terminal.readKey();
            if (key.key != .none) {
                a.handleKey(key);
            }
            if (a.should_quit) break;
            try a.draw();
        }
    }
}
```

---

## 5. Build Configuration (`build.zig`)

```zig
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Charon Library Module
    const mod = b.addModule("Charon", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    // Charon Executable
    const exe = b.addExecutable(.{
        .name = "charon",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "Charon", .module = mod },
            },
        }),
    });

    b.installArtifact(exe);

    // Run Step
    const run_step = b.step("run", "Run the Charon proxy");
    const run_cmd = b.addRunArtifact(exe);
    run_step.dependOn(&run_cmd.step);
    run_cmd.step.dependOn(b.getInstallStep());

    if (b.args) |args| {
        run_cmd.addArgs(args);
    }

    // Test Step
    const mod_tests = b.addTest(.{
        .root_module = mod,
    });
    const run_mod_tests = b.addRunArtifact(mod_tests);

    const exe_tests = b.addTest(.{
        .root_module = exe.root_module,
    });
    const run_exe_tests = b.addRunArtifact(exe_tests);

    const test_step = b.step("test", "Run all unit tests");
    test_step.dependOn(&run_mod_tests.step);
    test_step.dependOn(&run_exe_tests.step);
}
```

---

## 6. Continuous Integration Workflow (`.github/workflows/ci.yml`)

```yaml
name: CI

on:
  push:
    branches: [ main ]
  pull_request:
    branches: [ main ]

jobs:
  build-and-test:
    runs-on: ubuntu-latest
    steps:
      - name: Checkout repository
        uses: actions/checkout@v4

      - name: Setup Zig 0.14.0
        uses: mlugg/setup-zig@v1
        with:
          version: 0.14.0

      - name: Verify Zig version
        run: zig version

      - name: Run unit tests
        run: zig build test

      - name: Build Debug executable
        run: zig build

      - name: Build ReleaseSafe executable
        run: zig build -Doptimize=ReleaseSafe

      - name: Check binary size
        run: |
          DEBUG_SIZE=$(stat -c%s zig-out/bin/charon)
          echo "Debug binary size: $DEBUG_SIZE bytes"
          if [ $DEBUG_SIZE -gt 2097152 ]; then
            echo "Warning: Debug binary exceeds 2 MB"
          fi
```

---

## 7. Verification & Acceptance Criteria

- [ ] `build.zig` configures library module `Charon` and executable `charon`.
- [ ] `zig build` compiles cleanly with zero warnings or errors.
- [ ] `zig build test` runs all unit tests and exits with code 0.
- [ ] CLI flags `-p`, `-b`, `--no-tui`, `-v`, `-V`, `-h` are handled accurately.
- [ ] Graceful termination upon pressing `q` or `Ctrl-C` with zero memory leaks.
- [ ] GitHub Actions workflow is present at `.github/workflows/ci.yml`.
