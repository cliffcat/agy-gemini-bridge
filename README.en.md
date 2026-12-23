# agy-gemini-bridge

English | [简体中文](README.md)

A zero-dependency stdio MCP bridge between local MCP clients (Antigravity `agy`, Pi, Codex, Claude Code, …) and the macOS Gemini desktop app.

**Not a reverse proxy and not an API client: this is macOS Accessibility (Apple Accessibility) automation — it simulates mouse/keyboard operations on the Gemini desktop app UI.**

Core loop: **main Agent writes the task → dispatches it to Gemini Desktop (`task` mode) to edit code and `git commit` itself (no push) → receives a structured receipt (with base/latest commit hashes) → main Agent reviews `git log` / `git diff <base>..HEAD` in the worktree → sends feedback back into the same conversation for another round (`maxRounds` default 5, max 50)**.

Also supports plain chat (`chat`), image generation saved to disk (`image`), and Gemini Notebook questions (`notebook`).

![Collab task and receipt file in the Gemini desktop app](assets/demo.png)

## Highlights

- **Never steals focus**: drives the Gemini desktop app through native Swift `AXUIElement` (`src/gemini-ax.swift`) with `stolen=false` throughout; creating chats, switching modes and models all use **AX first + background hotkey fallback (`⌘⇧O` / `⌘.` / `⌘⇧]` / `Esc`)** to survive app updates.
- **Task mode and mount boundaries**:
  - `task` mode switches to task mode (`chat-input-mode-assign`); local MCP connectors configured in the Gemini desktop app mount automatically in task mode (no need to mount the folder holding the MCP); the receipts root (default `<repo>/receipts`, overridable via `GEMINI_BRIDGE_RECEIPTS_DIR`) is auto-added to the task-mode mount set (writes `<taskId>/r<n>.done.md` per task; only needs one-time pre-authorization of the root).
  - Multi-folder sync per task: supports `workspace` + `workspaces` (or repeated `--workspace` / `--folder` on CLI); opens the folder `AXMenu` first to verify all paths are authorized (if any is missing it sends `Esc` without touching existing mounts and returns `folder_not_authorized` + `missingFolders`), removes only extra checked items, mounts missing ones one by one, and verifies both single chips and collapsed multi-chips (e.g. `<folder> +2`). The fixed prompt keeps only minimal mechanical constraints: edit in a git worktree (including a self-chosen `/tmp/...` path) and `git commit` there (no `git push`), never edit the original working tree directly, follow the task/plan (deviations must be justified), and record base/latest commit hashes in the receipt for `git log`/`git diff` review. Development rules already in Gemini's memory and the project `AGENTS.md` are not repeated in the prompt.
- **Same-conversation revision and takeover**: dispatch captures the sidebar `sidebar.conversation.c_*` ID; revision switches back to that conversation (`AXPress`, falling back to `AXRow.AXSelected`, double-checking title and chat input); later stages of a long task can reuse it via `gemini_dispatch(conversationId=...)` without opening a new chat (task mode requires the full `workspaces` list; a new `taskId` counts rounds/budget independently). You can also pass `conversationId` + `workspace` to take over a manually opened conversation.
- **Popup-free image saving**: invokes the native custom action `复制图片` (Copy image) to avoid the save dialog of `下载图片` (Download image), backs up and restores the clipboard, and saves a full-resolution PNG to `~/Downloads/agy-gemini-images/`.
- **Automatic model tiering**: `dispatch` accepts `model: "auto" | "fast" | "deep" | "complex" | "keep"` (maps to 3 menu tiers in menu order, no hard-coded names); `auto` defaults task-mode work to tier 1 `fast` (氦/helium) for speed, and plan/review/research/analysis tasks to tier 2 `deep` (Neon). Because the 3rd tier's locked icon lacks `AXEnabled=false` in the AX tree, **tiers up to Pro are hard-capped at tier 2 (`deep`) — the 3rd tier is never clicked**; it opens only with `GEMINI_BRIDGE_PLAN=ultra` or `GEMINI_BRIDGE_ALLOW_COMPLEX_MODEL=1`.
- **No deadlocks, automatic lease renewal, isolated concurrency**: dispatch/revision/UI reads are guarded by a short mutex (stale pids reclaimed after a crash); `wait` polling releases the lock and re-verifies by `conversationId` / `notebook` before reading results. Each call slice is capped by `GEMINI_BRIDGE_MAX_WAIT_SEC` (default `150s`; set `30` for shorter hosts like Pi). Overall task budget `budgetSec` should be passed explicitly by the caller based on task size (see `SKILL.md`; neutral defaults are `chat`/`image` 180s, `notebook` 240s, `task` 600s) and automatically renews while Gemini stays active, returning `lease` / `nextWaitSec` / `suggestedAction`. When a `task`-mode conversation is idle with no receipt after a `3s` grace period, it falls back to the last reply.
- **Zero external dependencies**: plain Node.js stdio JSON-RPC plus a native Swift helper (built by `bin/build.sh`).

## MCP tools

| Tool | Arguments | Description |
|---|---|---|
| `gemini_status` | none | Reports Gemini process, AX permission, busy/idle state, mode, mounted project folder chip, sidebar `notebooks`, lock state and recent tasks. |
| `gemini_dispatch` | `task`, `mode?("task"\|"chat"\|"image"\|"notebook")`, `model?("auto"\|"fast"\|"deep"\|"complex"\|"keep")`, `workspace?`, `workspaces?`, `notebook?`, `conversationId?`, `taskId?`, `budgetSec?`, `waitSec?`, `maxRounds?(default 5, max 50)`, `receiptMaxChars?` | Dispatch in 4 modes + automatic model tiering (default `auto`, capped at tier 2 up to Pro): `task` (multi-folder sync + worktree-friendly prompt + file receipt + auto budget); `chat` (plain chat + reply text); `image` (popup-free PNG copy to `~/Downloads/agy-gemini-images/`); `notebook` (open notebook, ask over its sources + reply text). |
| `gemini_wait` | `taskId`, `round?`, `waitSec?`, `receiptMaxChars?` | Sliced polling (capped by `GEMINI_BRIDGE_MAX_WAIT_SEC`); returns `pending` with `lease` renewal state while running; `task` polls receipt file (`3s` idle fallback to `lastReply`); `chat`/`notebook` fetch reply text; `image` saves PNG and returns `images`. |
| `gemini_revise` | `feedback`, `taskId?`, `conversationId?`, `workspace?`, `workspaces?`, `budgetSec?`, `maxRounds?(default 5, max 50)`, `waitSec?`, `receiptMaxChars?` | Switch back to the same conversation, send review feedback, write the next receipt; supports `taskId` continuation or `conversationId` + `workspace`/`workspaces` takeover. Refuses once `maxRounds` is reached. |

## Call flow and logic

### Architecture

![agy-gemini-bridge architecture: Local Agent → server.mjs → gemini-ax → Gemini desktop app](assets/architecture.svg)

### Long-task loop

![Long-task loop flowchart: dispatch → worktree/commit/receipt → review → revise or merge](assets/flow.svg)

**How it works**

- **Request-response, no push**: Gemini never wakes the main Agent by itself; `dispatch`/`revise` only compose the prompt and send it. Results come from `gemini_wait` polling the receipt file (`chat`/`notebook` read the reply text, `image` reads the image cards and saves a PNG from the server side).
- **All state on disk**: `state/tasks/<taskId>.json` stores `round`, `maxRounds`, `conversationId`, `workspaces`, `lease` (each round's `receiptPath` lives in `history[]`); after an interruption or context compaction, resume by `taskId` without re-dispatching.
- **Short mutex + isolation**: `state/.bridge.lock` is held only for the instant that touches the UI (dead pids reclaimed); `wait` releases it and re-checks by `conversationId` / `notebook` before reading, so concurrent Agents never read each other's results.
- **Busy detection**: busy only when the stop button exists *and* the last AI reply row has no completion marker (action bar / receipt card / stopped notice); a stuck stop button with a finished reply is treated as idle and logged as `busy_override`.
- **Budget and lease renewal**: when `budgetSec` expires but Gemini is still active, the lease renews automatically (up to 6 times); each `wait` slice is capped by `GEMINI_BRIDGE_MAX_WAIT_SEC`; in `task` mode, 3s idle without a receipt returns `no_receipt` + `lastReply` fallback.
- **Revision rounds**: `gemini_revise` re-enters the same `conversationId` with feedback, one new receipt per round; refuses once `maxRounds` (default 5, max 50) is reached.

## Install and client setup

```bash
git clone https://github.com/cliffcat/agy-gemini-bridge.git
cd agy-gemini-bridge
```

### Prerequisites

- macOS (grant Accessibility to the host app that launches the MCP server under System Settings → Privacy & Security → Accessibility)
- **Xcode Command Line Tools** (for `swiftc`: `xcode-select --install`)
- **Node.js 18+** (uses built-in `node:test` and native ESM)
- **Gemini.app for macOS**, installed and signed in

### 1. Build the helper and run the tests

```bash
./bin/build.sh
node --test test/server.test.mjs
```

> Launcher `bin/agy-gemini-mcp` rebuilds atomically under a lock when `.build/gemini-ax` is missing or sources are newer (and `GEMINI_BRIDGE_AX_BIN` is unset); build logs go to `stderr` and never pollute stdio.

### 2. Register with your Agent (optional Skill)

Canonical command path (replace with your actual clone path):

```bash
CMD=/path/to/agy-gemini-bridge/bin/agy-gemini-mcp
```

| Agent | Config file / command |
|---|---|
| **Antigravity (`agy`)** | Edit `~/.gemini/config/mcp_config.json` (see JSON below) |
| **Pi** | `pi mcp add gemini-bridge -- "$CMD"` |
| **Codex** | `codex mcp add gemini-bridge -- "$CMD"` |
| **Claude Code** | `claude mcp add gemini-bridge "$CMD"` |

Generic stdio MCP JSON snippet (`agy` or any other client):

```json
{
  "mcpServers": {
    "agy-gemini-bridge": {
      "command": "/path/to/agy-gemini-bridge/bin/agy-gemini-mcp",
      "args": []
    }
  }
}
```

Optional companion Skill (teaches the Agent the standard loop: dispatch → review `git diff` → revise):

```bash
mkdir -p ~/.agents/skills && ln -s /path/to/agy-gemini-bridge/skills/gemini-bridge ~/.agents/skills/gemini-bridge
```

### 3. Direction matters: do not add this to the Gemini desktop connector dialog

| Tool | Direction | Where it goes |
|---|---|---|
| `agy-gemini-bridge` (this repo) | **Agent → Gemini** (dispatch / image / Notebook) | MCP config of `agy` / `pi` / `codex` / `claude` |
| A local MCP Hub (e.g. [gemini-local-master-hub](https://github.com/441777523/gemini-local-master-hub)) | **Gemini → this machine**: gives Gemini Desktop hands — local tools to read/write files, run terminal commands and `dispatch_agent` CLI agents, so Gemini itself can do dev tasks locally | Gemini Desktop "local MCP" connector dialog |

- Want Gemini itself to do dev work (edit files, run commands, dispatch sub-agents)? Install that hub: configure it in the Gemini desktop connector dialog and Gemini can `dispatch_agent` + `wait_task`.
- No recursion: tell sub-Agents to work locally and never call `gemini-bridge` back (if it happens anyway, `state/.bridge.lock` rejects it with `bridge_busy`).

### 4. Direct CLI use

```bash
./bin/agy-gemini-mcp --status
./bin/agy-gemini-mcp --dispatch --workspace /abs/path/to/repo --task "implement X" --wait 120
./bin/agy-gemini-mcp --dispatch --mode chat --task "explain X in one sentence" --wait 60
./bin/agy-gemini-mcp --dispatch --mode image --task "a minimal blue circle icon" --wait 120
./bin/agy-gemini-mcp --dispatch --mode notebook --notebook "Your notebook name" --task "summarize the key themes" --wait 90
./bin/agy-gemini-mcp --wait --task-id <taskId> --wait 120
./bin/agy-gemini-mcp --revise --task-id <taskId> --feedback "review feedback..." --wait 120
# Take over a manually opened Gemini conversation (conversationId from --status topConversations)
./bin/agy-gemini-mcp --revise --conversation-id c_0123456789abcdef --workspace /abs/path/to/repo --feedback "keep going..." --wait 120
```

## Environment variables and logs

| Variable | Default | Purpose |
|---|---|---|
| `GEMINI_BRIDGE_MAX_WAIT_SEC` | `150` | Cap per `waitSec` polling slice (`5..600`); set to `30` for shorter MCP host timeouts (e.g. Pi ~50s) |
| `GEMINI_BRIDGE_CONNECTOR` | empty (prompt uses generic wording) | Optional: name of the local MCP connector mounted on the Gemini side (included in the receipt prompt) |
| `GEMINI_BRIDGE_PLAN` | empty (treated as Pro or below) | Set to `ultra` to allow the 3rd model tier (disabled by default; falls back to tier 2) |
| `GEMINI_BRIDGE_ALLOW_COMPLEX_MODEL` | `0` | `1`/`true` also allows the 3rd model tier |
| `GEMINI_BRIDGE_IMAGES_DIR` | `~/Downloads/agy-gemini-images` | Output directory for `image` mode PNGs |
| `GEMINI_BRIDGE_RECEIPTS_DIR` | `<repo>/receipts` | Receipt root for `task` mode (per-task subdir `<taskId>/r<n>.done.md`) |
| `GEMINI_BRIDGE_STATE_DIR` | `<repo>/state` | Task state JSON, prompts, mutex `.bridge.lock` and `bridge.log` |
| `GEMINI_BRIDGE_AX_BIN` | `<repo>/.build/gemini-ax` | Path to the Swift AX helper |

Troubleshooting starts with `<stateDir>/bridge.log` (every line is prefixed `[gemini-bridge][t=<taskId>][r=<round>]`; timestamps are UTC+8).

## Boundaries and caveats

- **Concurrency and isolation**: Gemini has one window and can serve several Agents at once. `dispatch` / `revise` hold the lock only while operating the window (if the active window is generating, later requests get `gemini_busy` so generation isn't interrupted); `wait` releases the lock, so you can fire early and wait later, and it re-acquires a short lock to verify/switch back to its own `conversationId` or `notebook` before reading a reply or saving an image, preventing wrong results or false `no_receipt`.
- **TCC permission is per host**: the system checks Accessibility for whichever host app spawns `gemini-ax` (terminal/IDE).
- **Timeout tuning and leases**: each `waitSec` slice is capped by `GEMINI_BRIDGE_MAX_WAIT_SEC` (default `150s`; set `30` for shorter hosts like Pi); pass `budgetSec` explicitly based on task size (neutral defaults: `chat`/`image` 180s, `notebook` 240s, `task` 600s), and active tasks renew automatically (up to `6` renewals), switching to `suggestedAction: "inspect_window_or_abort"` when exhausted.
- **Polling, not push**: MCP is request/response; Gemini never wakes the main Agent on its own.
- **Manual authorization boundary**: a new project directory must be authorized once by hand in Gemini task mode ("folder → add new folder…"); the script never auto-clicks runtime confirmation or permission dialogs.
- **Busy/idle detection (stuck-UI fallback)**: a window counts as busy only when the stop button is present *and* the last AI reply row is still unfinished; if Gemini leaves the stop button / sidebar spinner behind after the reply already finished (thumbs/copy action bar, receipt card or “已停止” marker present), it is treated as idle (`status` reports `busy:false` with `busyButtonStuck:true` and logs `busy_override`).
- **Project folder matching**: `task` mode supports multi-folder mounting (`workspace` + `workspaces` or repeated `--folder`), verifies all paths are authorized in `AXMenu` before mutating mounts, removes only extra checked items, adds missing ones one by one, and verifies both single and collapsed `<folder> +N` chips (falling back to clear-and-reselect if uncheck toggle isn't supported).
- **Sidebar visibility**: `gemini_status` returns the first 30 conversations and first 40 notebooks; `gemini_revise` searches the first 80 conversations (not supported in `notebook` mode), and `notebook` searches the first 40 notebooks. Deleted or deeply buried entries return `*_not_found`.
- **Waiting boundaries**: `task` mode polls a dedicated receipt file, so it works even if the window is switched away; UI modes (`chat`/`image`/`notebook`) safely wait out another task generating in the target conversation before switching back to verify.

## Error codes

| Error code | Meaning | Fix |
|---|---|---|
| `ax_not_trusted` | Accessibility permission not granted | Grant it to the host app under System Settings → Privacy & Security → Accessibility |
| `ax_bin_missing` | `.build/gemini-ax` not found | Run `./bin/build.sh` or check `GEMINI_BRIDGE_AX_BIN` |
| `gemini_not_running` / `no_window` | Gemini not running or has no window | Launch Gemini.app and open its main window |
| `gemini_busy` / `bridge_busy` | Gemini is generating or the lock is held by a live process | Wait and retry |
| `folder_not_authorized` | Project folder not in Gemini's pre-authorized list | Authorize once via task mode "folder → add new folder…" |
| `remove_chip_failed` / `folder_chip_missing` | Failed to remove the old chip or confirm the target chip | Inspect the Gemini input area and retry |
| `new_chat_failed` / `task_mode_failed` / `chat_mode_failed` | New chat or mode switch failed (AX and hotkeys both failed verification) | Check the Gemini foreground window or update version adapters |
| `conversation_not_found` / `conversation_select_failed` | Sidebar conversation missing or verification failed after switching | Check whether it was deleted, buried, titleless, or on a non-chat page |
| `invalid_args` / `invalid_workspace` / `invalid_task_id` / `invalid_conversation_id` | Missing arguments or invalid format/path | Follow the schema: absolute paths, `[a-zA-Z0-9_-]` IDs |
| `task_exists` / `task_not_found` / `missing_conversation_id` | taskId conflict, missing task, or missing conversation ID | Pick a new taskId, check task history, or use takeover arguments |
| `unsupported_mode` | `notebook` mode passed to `gemini_revise` | Use `gemini_dispatch(mode='notebook', notebook=...)` instead |
| `notebook_not_found` / `notebook_open_failed` | Notebook not found in sidebar or open verification failed | Check `gemini_status.gemini.notebooks` for the ID/title |
| `input_not_found` / `input_write_failed` / `send_failed` | Chat input not found, write verification failed, or no send button | Check the current page and Gemini version adapters |
| `max_rounds_reached` | Maximum revision rounds reached (default 5, max 50) | Intervene manually or start a new task |
| `no_receipt` / `image_save_failed` / `receipt_read_error` | No receipt fallback, PNG copy/save failed, or invalid receipt file | Inspect the `lastReply` / `errors` diagnostic fields |
| `cancelled` / `ax_timeout` / `ax_output_overflow` | Request cancelled, helper timeout, or output over 16MB | Check whether Gemini is stuck or blocked by a dialog |

## Repository layout

- `src/gemini-ax.swift`: native Swift `AXUIElement` helper (single JSON output, diagnostics on stderr)
- `src/server.mjs`: zero-dependency Node.js stdio MCP server and CLI entry
- `bin/build.sh`: compiles `.build/gemini-ax`
- `bin/agy-gemini-mcp`: absolute-path launcher (fills a minimal PATH and rebuilds incrementally)
- `test/server.test.mjs`: `node:test` unit tests and MCP JSON-RPC protocol tests
- `docs/spike-结论.md`: earlier feasibility spike and background-hotkey measurements (Chinese)
- `skills/gemini-bridge/SKILL.md`: companion Skill (worktree → dispatch → `git log`/`git diff` review → revise loop)
- `spike/`: earlier feasibility scripts (kept for reference)

## Measurements (Gemini.app 1.159.4.1815, macOS)

- Unit & protocol tests: `node --test test/server.test.mjs` → **21/21 pass**
- MCP registration check: stdio connection exposes 4 tools (`gemini_status` / `gemini_dispatch` / `gemini_wait` / `gemini_revise`)
- Background hotkeys: `CGEvent.postToPid` verified `Esc`, `⌘⇧O`, `⌘.` (task ↔ chat both ways), zero focus steal
- `task` mode: `AXMenu` picks the pre-authorized target folder, captures `conversationId`; r1 (24s) and after switching away, r2 (19s) returned via `AXRow.AXSelected` check — both receipts received, `stolen=false`
- `revise` takeover: recognized a non-chat page (connector settings), forced back to the target conversation, receipt in 20s, `stolen=false`
- `chat` mode: reply text in 6s, `stolen=false`
- `image` mode: popup-free `复制图片` save of a 2048×2048 PNG, `stolen=false`
- `notebook` mode: opened a multi-source notebook, summary in 18s, `stolen=false`

## Roadmap

- **Windows support**: keep `src/server.mjs` and the 4 MCP tools unchanged; add a Windows UIA helper backend (dispatched by `process.platform`), matching the macOS `status` / `dispatch` / `wait` / `revise` contract and adapting to `task` or falling back to `chat` depending on the Windows Gemini desktop capabilities.

## License

[MIT](LICENSE)
