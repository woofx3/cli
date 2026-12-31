// Drives `woofx3 tui` in a pseudo-terminal, reading its screen through a real
// terminal emulator. Usage: bun tui.ts <path to the woofx3 binary>
// The caller has signed in to a running fake engine and disabled its workflow.

import { Terminal } from "@xterm/headless";

const COLS = 100;
const ROWS = 28;
const WAIT_MS = 15_000;
const POLL_MS = 25;

/** Printed by the shell around the tool, so that its exit and the terminal's modes can be read off the screen. */
const SCRIPT = 'before=$(stty -g); "$0" tui; echo "exit=$?"; [ "$before" = "$(stty -g)" ] && echo modes=restored; sleep 0.2';
const LEAVE_ALTERNATE_SCREEN = "\x1b[?1049l";
const SHOW_CURSOR = "\x1b[?25h";

const binary = process.argv[2];
if (!binary) {
  throw new Error("usage: bun tui.ts <path to the woofx3 binary>");
}

/** The tool in a pseudo-terminal of its own. */
class Session {
  private readonly screen = new Terminal({ cols: COLS, rows: ROWS, allowProposedApi: true });
  private readonly decoder = new TextDecoder();
  private readonly shell;
  output = "";

  constructor(path: string) {
    this.shell = Bun.spawn(["bash", "-c", SCRIPT, path], {
      env: { ...process.env, TERM: "xterm-256color" },
      terminal: {
        cols: COLS,
        rows: ROWS,
        data: (_terminal, data) => {
          this.output += this.decoder.decode(data, { stream: true });
          this.screen.write(data);
        },
      },
    });
    // The emulator answers the queries a terminal is asked at the start.
    this.screen.onData((answer) => this.press(answer));
  }

  press(keys: string) {
    this.shell.terminal?.write(keys);
  }

  text(): string {
    const buffer = this.screen.buffer.active;
    const lines = Array.from({ length: ROWS }, (_, row) => buffer.getLine(buffer.viewportY + row)?.translateToString().trimEnd() ?? "");
    return lines.join("\n").trimEnd();
  }

  async waitFor(part: string): Promise<string> {
    await this.waitUntil(`${part} is shown`, () => this.text().includes(part));
    return this.text();
  }

  async waitUntilGone(part: string) {
    await this.waitUntil(`${part} is gone`, () => !this.text().includes(part));
  }

  private async waitUntil(what: string, isMet: () => boolean) {
    const deadline = Date.now() + WAIT_MS;
    while (!isMet()) {
      if (Date.now() > deadline) {
        this.shell.kill("SIGKILL");
        throw new Error(`waited in vain until ${what}\nscreen:\n${this.text()}`);
      }
      await Bun.sleep(POLL_MS);
    }
  }

  /** Terminates the tool itself, a child of the shell. */
  terminate() {
    Bun.spawnSync(["pkill", "-TERM", "-P", String(this.shell.pid)]);
  }

  /** Expects the terminal back as it was, and the shell to report `exit`. */
  async expectEnd(exit: number) {
    await this.waitFor(`exit=${exit}`);
    await this.waitFor("modes=restored");
    await this.shell.exited;
    const last = this.output.lastIndexOf(LEAVE_ALTERNATE_SCREEN);
    if (last < 0 || this.output.lastIndexOf("\x1b[?1049h") > last || this.screen.buffer.active.type !== "normal") {
      throw new Error("the alternate screen was not left");
    }
    if (this.output.lastIndexOf("\x1b[?25l") > this.output.lastIndexOf(SHOW_CURSOR)) {
      throw new Error("the cursor was left hidden");
    }
  }
}

function show(title: string, screen: string) {
  console.log(`--- ${title}\n${screen}\n`);
}

const session = new Session(binary);
await session.waitFor("Viewer events, 24 h");
show("overview", await session.waitFor("  ok  updated"));
session.press("2");
show("stream", await session.waitFor("chat?[2J?"));
session.press("\t");
show("alerts", await session.waitFor('completed  follow.received  {"userName":"friend"}'));
session.press("\t");
show("workflows", await session.waitFor("off    Hello"));
session.press("e");
show("question", await session.waitFor("Enable the workflow 'Hello'?"));
session.press("n");
await session.waitFor("Canceled, nothing was changed.");
session.press("ey");
await session.waitFor("The workflow 'Hello' is enabled.");
await session.waitFor("on     Hello");
session.press("5");
await session.waitFor("WoofX3");
session.press("6");
await session.waitFor("This engine has no API keys.");
session.press("?");
await session.waitFor("choose another engine");
// A key sent right behind Escape would read as Alt and that key.
session.press("\x1b");
await session.waitUntilGone("choose another engine");
session.press("q");
await session.expectEnd(0);
console.log("ok: woofx3 tui, quit");

const terminated = new Session(binary);
await terminated.waitFor("Viewer events, 24 h");
terminated.terminate();
await terminated.expectEnd(128 + 15);
console.log("ok: woofx3 tui, terminated");
process.exit(0);
