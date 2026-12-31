# woofx3

A command-line tool for managing a WoofX3 engine from your terminal.

```sh
woofx3 auth login --engine-url https://engine.example.com --device
woofx3 stream status
woofx3 keys create --name "Stream deck" --scope stream:read --scope stream:control
woofx3 --help
```

| Command | What it does |
| --- | --- |
| `auth`, `context` | Sign in to one engine or several, and choose between them |
| `keys`, `pairing` | Give a program limited access, or let in what shows a code |
| `engine`, `logs`, `config` | Look at the engine, read its logs, back it up and restore it |
| `modules`, `workflows` | Manage what is installed and what runs by itself |
| `stream`, `alerts`, `chat` | See what is happening on stream, control alerts, speak in chat |
| `tui` | Watch and control the engine on a full screen |
| `call` | Call any engine method directly |

Every command takes `--output json` for use in scripts, and `woofx3 <command> --help` lists its
options and the scopes an API key needs for it. Commands that take something away ask first; `--yes`
answers for them.

### Signing in

`auth login --device` shows a short code. Approve it where you are signed in already: in your WoofX3
dashboard under Admin > Integrations > API keys, choose "Approve a sign-in code" and enter it, or run
`woofx3 pairing approve <code>` on another machine. The code works for ten minutes.

You are then signed in, and can only read. To do more, say so when you sign in: `--scope stream:control`
allows one thing and can be repeated, and `--all-scopes` allows everything. `woofx3 keys scopes` lists
what there is to choose from.

If your engine is too old to show a code, sign in with an API key (`--key-stdin`) or with the engine's
registration token (`--registration-token-stdin`).

### Terminal UI

`woofx3 tui` shows your engine on a full screen that keeps itself up to date.
Press `1` to `6` or Tab to switch between tabs, `j` and `k` or the arrows to move, and `?` to see every key.
Press `c` to look at another of your engines and `q` to quit. Anything that changes the engine asks you first.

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
| `src/tui/` | The terminal UI, described below |
| `src/rpc/` | The capnweb client: value encoding, one call per batch, failures, and the HTTP transport |
| `src/testing/` | A scripted transport and a harness that runs whole command lines |
| `test/fake-engine/` | The server the integration test talks to |

### Adding a command

1. Create `src/commands/<noun>.zig` with a `pub const noun: spec.Noun` that declares its verbs,
   arguments and flags. `src/commands/engine.zig` is a short example.
2. Add it to `src/commands/table.zig`. Help and parsing follow from the declaration.
3. Name the file in the test block of `src/main.zig`, so that its tests run.

A handler is `fn (ctx: *Invocation) spec.Error!void`. It calls the engine with
`ctx.call(method, args)`, reads the fields it depends on with `ctx.read`, prints with
`ctx.printObject` or `ctx.printList`, and stops with `return ctx.fail(...)`. Results go to standard
output, everything else to standard error. A command that takes something away calls `confirm.confirm`
first and declares `confirm.yes_flag`. Text from the engine goes into a message through
`safe_text.safe`.

To cover a command in the integration test, add the engine method it calls to
`test/fake-engine/session.ts` and a check to `test/integration.sh`.

### Terminal UI

`woofx3 tui` draws with [libvaxis](https://github.com/rockorager/libvaxis). Its parts are kept apart so
that all but the last two are tested without a terminal:

| Path in `src/tui/` | What it does |
| --- | --- |
| `views/`, `view.zig`, `tabs.zig` | What each tab fetches, shows and can change, as data |
| `model.zig` | The state, and `update(state, event) -> effect`; polling, retries and their timing (`Options`) |
| `fetch.zig` | Turns an effect into engine calls, away from the input loop |
| `render.zig` | Draws the state; every text passes the control character filter here |
| `app.zig` | Carries events, effects and frames between the others |
| `terminal.zig` | Takes over the terminal and gives it back, also after a panic or a signal |

To add a view:

1. Create `src/tui/views/<name>.zig` with a `pub const view`: a title, and for each engine method a
   `Part` whose `read` turns the result into a table. `modules.zig` is the shortest example, and
   `workflows.zig` shows an action.
2. Add it to `src/tui/tabs.zig`. Fetching, polling, drawing and the number key follow.
3. Name the file in the test block of `src/main.zig`, and add its methods to `test/fake-engine/session.ts`.

`test/fake-engine/tui.ts` runs the built tool in a pseudo-terminal as part of `zig build integration`.
It needs Linux or macOS.

### Cutting a release

1. Change `.version` in `build.zig.zon`, in a commit of its own, and merge it to `master`.
2. Tag the merged commit with `v` and that version, and push the tag:

   ```sh
   git fetch origin
   git tag v1.2.3 origin/master
   git push origin v1.2.3
   ```

The `release` workflow refuses a tag that does not match the version, runs everything CI runs, and
publishes a GitHub release with an archive for each platform and their checksums. If a run fails for a
temporary reason, start the workflow by hand with the same tag. Started by hand without a tag, it builds
the archives as artifacts of the run and publishes nothing.

## Licence

Business Source License 1.1. See [LICENSE.md](LICENSE.md).
