# woofx3

`woofx3` is a command-line tool, with a full-screen view for your terminal, for running one woofx3
engine, whether it is hosted for you or you host it yourself. See whether you are live, watch events
arrive, skip an alert, speak in chat, manage what is installed and back everything up without leaving
the terminal. It talks to your engine directly, using an API key, and it works alongside the woofx3
dashboard rather than replacing it.

## Install

Download the archive for your system from the [Releases page](https://github.com/woofx3/cli/releases):

| System | Archive |
| --- | --- |
| Linux, Intel or AMD | `woofx3-<version>-x86_64-linux-musl.tar.gz` |
| Linux, ARM64 | `woofx3-<version>-aarch64-linux-musl.tar.gz` |
| Windows, 64-bit | `woofx3-<version>-x86_64-windows.zip` |

Unpack it and move `woofx3` (`woofx3.exe` on Windows) into a folder on your `PATH`. There is no macOS
build yet.

To check that a download arrived intact, get `SHA256SUMS` from the same release. On Linux, run this in
the folder holding both files:

```sh
sha256sum --check --ignore-missing SHA256SUMS
```

On Windows, run this in PowerShell and compare the result with the line for your archive in
`SHA256SUMS`:

```powershell
Get-FileHash .\woofx3-<version>-x86_64-windows.zip
```

To build it yourself, install [Zig](https://ziglang.org) 0.17.1 and run
`zig build -Doptimize=ReleaseSafe`; see the
[developer notes](https://github.com/woofx3/cli/blob/master/docs/development.md).

## Sign in

You need your engine's address. The examples use `https://engine.example.com`; an engine on your own
computer looks like `http://127.0.0.1:5050`. Pick one of three ways.

**Approve a code in your dashboard.** The tool shows a short code. In your dashboard, go to
Admin > Integrations > API keys, choose "Approve a sign-in code" and enter it.

```sh
woofx3 auth login --engine-url https://engine.example.com --device
```

This can only look, not change anything, unless you ask for more. Add `--scope stream:control` to
allow one thing (repeat it for more), or `--all-scopes` to allow everything.

**Paste an API key** that you made in the dashboard. The tool asks for it, so it stays out of your
shell history.

```sh
woofx3 auth login --engine-url https://engine.example.com --key-stdin
```

**Use the registration token** of an engine you host yourself and have just set up. This gives full
access.

```sh
woofx3 auth login --engine-url http://127.0.0.1:5050 --registration-token-stdin
```

The first two need an engine version that supports API keys. The registration token works with any
engine.

`woofx3 auth status` shows whether you are connected. Your sign-in is kept in a private file in your
user settings folder that only you can read.

To sign out:

```sh
woofx3 auth logout
```

Signing out makes this computer forget the key. The engine still accepts it until you revoke it, in
the dashboard or with `woofx3 keys revoke`.

## More than one engine

Give each engine a name. Signing in under a new name saves it:

```sh
woofx3 auth login --context studio --engine-url https://engine.example.com --device
woofx3 context list
woofx3 context use studio
woofx3 stream status --context studio
```

`context use` changes which engine commands go to from now on; `--context` picks one for a single
command. To save an address first and sign in later, use
`woofx3 context add studio --engine-url https://engine.example.com`.

In scripts and CI you can set these instead of signing in:

| Variable | What it holds |
| --- | --- |
| `WOOFX3_ENGINE_URL` | The engine's address |
| `WOOFX3_API_KEY` | An API key (`wx3_...`) |
| `WOOFX3_CONTEXT` | The name of a saved engine to use |

Leave a variable unset rather than empty. An option on the command line wins over a variable.

## Everyday commands

During a stream:

| To | Run |
| --- | --- |
| See whether you are live | `woofx3 stream status` |
| Watch events as they happen (Ctrl-C stops) | `woofx3 stream events --follow` |
| End the alert that is playing | `woofx3 alerts skip` |
| Say something in chat | `woofx3 chat send "Back in five minutes"` |

Looking after the engine:

| To | Run |
| --- | --- |
| Make a key for another program | `woofx3 keys create --name "Stream deck" --scope stream:read --scope stream:control` |
| Approve the sign-in code a browser or program shows | `woofx3 pairing approve BCDF-GHJK` |
| See installed modules | `woofx3 modules list` |
| Turn a workflow on (ids come from `woofx3 workflows list`) | `woofx3 workflows enable <id>` |
| Back up your configuration | `woofx3 config export --file backup.json` |
| Search the logs | `woofx3 logs query --level error` |

For scripts, add `--output json` to get results as JSON:

```sh
woofx3 stream status --output json
```

Anything without a command of its own can be reached with `woofx3 call`, which takes the name of an
engine method:

```sh
woofx3 call getEngineInfo
```

`woofx3 --help` lists every command, and `woofx3 <command> --help` shows what each can do. Add
`--help` after the full command to see its options and what an API key must be allowed to do. Commands
that take something away ask first; `--yes` answers for them.

## API keys and what they may do

Each key is allowed only what you choose for it. Unless you choose, a key can look at everything and
change nothing.

| Permission | What it allows |
| --- | --- |
| `engine:read` | See the engine's version, features, statistics and linked accounts |
| `engine:admin` | Change storage, platform links and analytics; back up and restore the configuration |
| `clients:admin` | Create and revoke API keys and approve sign-in codes. This is as good as full access |
| `logs:read` | Read and export logs |
| `modules:read` | See modules, their settings and the marketplace |
| `modules:write` | Install, set up and remove modules |
| `automation:read` | See workflows, their runs, commands and groups |
| `automation:write` | Change workflows, commands and groups |
| `scenes:read` | See scenes, alert designs and widgets |
| `scenes:write` | Change scenes and alert designs, and manage overlay links |
| `files:read` | See uploaded files and folders |
| `files:write` | Upload, change and delete files and folders |
| `data:read` | See saved records, dashboard settings and viewers |
| `data:write` | Change saved records, dashboard settings and viewers |
| `stream:read` | See the stream, past streams, events, alerts and chatters |
| `stream:control` | Run workflows, control alerts, send chat and change the stream |
| `chat:moderate` | Ban viewers, block terms and change chat settings |

Permission to change something does not include permission to see it: ask for both, such as
`--scope modules:read --scope modules:write`. `woofx3 keys scopes` prints this list.

A new key is shown once, so save it straight away. To take a key away, find its client id and revoke
it; it stops working at once.

```sh
woofx3 keys list
woofx3 keys revoke <client id>
```

## The registration token of your own server

If you host your engine yourself, it has a registration token: the password a new tool gives to connect
to it. You can look it up or replace it from the server the engine runs on. No sign-in is needed.

```sh
woofx3 engine token show --file /path/to/registration-token
woofx3 engine token rotate --file /path/to/registration-token
```

Newer engines keep the token in a file by themselves: `data/secrets/registration-token` in the engine's
data folder. On an older engine the file exists only if you set one up when you installed it; if
`woofx3` says it cannot find the file, yours has none yet. If your engine runs in
Docker, `woofx3` is not inside the container: run it on the server and point `--file` at the file in the
folder where the engine's data is kept. Run it as the user who owns that file, or with `sudo`.

Replacing the token does not disconnect anything that is already connected. Only tools you add from then
on need the new one.

## The full-screen view

```sh
woofx3 tui
```

Your engine on one screen that keeps itself up to date, with six tabs: Overview, Stream, Alerts,
Workflows, Modules and Keys. Sign in first.

| Key | What it does |
| --- | --- |
| `1` to `6`, Tab, Shift-Tab | Switch tabs |
| `j` `k` or the arrows | Move |
| `r` | Refresh now |
| `c` | Choose another engine |
| `?` | Show the keys |
| `q`, Ctrl-C | Quit |
| `s` (Alerts) | Skip the alert that is playing |
| `x` (Alerts) | Clear the waiting alerts |
| `e` (Workflows) | Turn the selected workflow on or off |
| `d` (Keys) | Revoke the selected key |

Every change asks first, and only `y` goes ahead.

## Help and problems

Found a bug or stuck? [Open an issue](https://github.com/woofx3/cli/issues) and say which command you
ran, what happened and what `woofx3 --version` prints. Never include an API key or registration token.

## Licence

Business Source License 1.1; see [LICENSE.md](LICENSE.md). Licences of the software built into
`woofx3` are in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

## Developing

Building, testing and releasing the tool are covered in the
[developer notes](https://github.com/woofx3/cli/blob/master/docs/development.md).
