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

## Developing

Building, testing and releasing the tool: [developer notes](https://github.com/woofx3/cli/blob/master/docs/development.md).

## Licence

Business Source License 1.1. See [LICENSE.md](LICENSE.md).
