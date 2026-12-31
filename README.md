# woofx3

A command-line tool for managing a WoofX3 engine from your terminal.

```sh
woofx3 auth login --engine-url https://engine.example.com --key-stdin
woofx3 auth status
woofx3 --help
```

## Development

You need [Zig](https://ziglang.org) 0.17.1, and [Bun](https://bun.sh) for the integration test.

| Command | What it does |
| --- | --- |
| `zig build` | Builds `zig-out/bin/woofx3` |
| `zig build run -- engine ping` | Builds and runs the tool |
| `zig build test` | Runs the unit tests |
| `zig build integration` | Runs the built tool against a fake engine that uses the real `capnweb` package |
| `zig fmt build.zig build.zig.zon src` | Formats the source |

Set `WOOFX3_CONFIG_DIR` to a scratch directory to keep your own settings out of an experiment.

### Layout

| Path | What lives there |
| --- | --- |
| `src/main.zig` | Wires the real terminal, clock and network together; names every file with tests |
| `src/cli/` | The command framework: declarations, parsing, help, output, and the `Invocation` handlers receive |
| `src/commands/` | One file per noun, listed in `table.zig` |
| `src/config/` | Saved contexts and credentials, API keys, engine URLs, and which engine a command uses |
| `src/rpc/` | The capnweb client: value encoding, one call per batch, failures, and the HTTP transport |
| `src/testing/` | A scripted transport and a harness that runs whole command lines |
| `test/fake-engine/` | The server the integration test talks to |

### Adding a command

1. Create `src/commands/<noun>.zig` with a `pub const noun: spec.Noun` that declares its verbs,
   arguments and flags. `src/commands/engine.zig` is a short example.
2. Add it to `src/commands/table.zig`. Help and parsing follow from the declaration.
3. Name the file in the test block of `src/main.zig`, so that its tests run.

A handler is `fn (ctx: *Invocation) spec.Error!void`. It calls the engine with
`ctx.call(method, args)`, prints with `ctx.printObject` or `ctx.printTable`, and stops with
`return ctx.fail(...)`. Results go to standard output, everything else to standard error.

To cover a command in the integration test, add the engine method it calls to
`test/fake-engine/session.ts` and a check to `test/integration.sh`.

## Licence

Business Source License 1.1. See [LICENSE.md](LICENSE.md).
