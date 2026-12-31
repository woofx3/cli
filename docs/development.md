# Development

You need [Zig](https://ziglang.org) 0.17.1, and [Bun](https://bun.sh) for the integration test.

| Command | What it does |
| --- | --- |
| `zig build` | Builds `zig-out/bin/woofx3` |
| `zig build run -- engine ping` | Builds and runs the tool |
| `zig build test` | Runs the unit tests |
| `zig build integration` | Runs the built tool against a fake engine that uses the real `capnweb` package |
| `zig fmt build.zig build.zig.zon src` | Formats the source |

Set `WOOFX3_CONFIG_DIR` to a scratch directory to keep your own settings out of an experiment.

## Layout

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

## Adding a command

1. Create `src/commands/<noun>.zig` with a `pub const noun: spec.Noun` that declares its verbs,
   arguments and flags. `src/commands/engine.zig` is a short example.
2. Add it to `src/commands/table.zig`. Help and parsing follow from the declaration.
3. Name the file in the test block of `src/main.zig`, so that its tests run.

A verb may be two words, as in `engine token show`: name it `"token show"`.

A handler is `fn (ctx: *Invocation) spec.Error!void`. It calls the engine with
`ctx.call(method, args)`, reads the fields it depends on with `ctx.read`, prints with
`ctx.printObject` or `ctx.printList`, and stops with `return ctx.fail(...)`. Results go to standard
output, everything else to standard error. A command that takes something away calls `confirm.confirm`
first and declares `confirm.yes_flag`. Text from the engine goes into a message through
`safe_text.safe`.

To cover a command in the integration test, add the engine method it calls to
`test/fake-engine/session.ts` and a check to `test/integration.sh`.

## Terminal UI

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

## Releases

Versions come from the commit subjects on `master`, so type them accurately. After each merge the
`version` workflow reads the commits since the last tag: a `fix` or `perf` raises the patch number and a
`feat` the minor number. A breaking change (`feat!:`, or a `BREAKING CHANGE:` footer) also raises only the
minor number while the tool is below 1.0. Other types (`docs`, `ci`, `test`, `refactor`, `chore`)
release nothing.

When a version is due, the workflow writes it into `build.zig.zon` in a commit of its own, tags that
commit, and starts the `release` workflow with the tag. Nobody edits the version or pushes a tag by hand.
The tools it runs are pinned in `.github/semantic-release/`.

The `release` workflow refuses a tag that does not match the version, runs everything CI runs, and
publishes a GitHub release with an archive for each platform and their checksums. If a run fails for a
temporary reason, start the workflow by hand with the same tag. Started by hand without a tag, it builds
the archives as artifacts of the run and publishes nothing.
