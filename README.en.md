<p align="center">
  <img src="Assets/AppIcon.png" width="96" height="96" alt="CalendarBridge Icon" style="border-radius: 22px;" />
</p>

# CalendarBridge

[中文](README.md) | **English**

Drop a task into Apple Calendar on your iPhone, let your Mac at home run it with Codex, and get the result written right back to the same calendar event.

---

## What does it do?

Want to kick off an AI task from your phone (research something, write a script, draft a summary) without hosting a server, exposing your home machine to the internet, or setting up a Telegram/Slack bot?

CalendarBridge uses **Apple Calendar + iCloud sync** as the transport layer:

1. Create a calendar event on your iPhone titled `执行：...` (run right away) or `定时：...` (run at the event's start time).
2. iCloud syncs the event to your Mac at home.
3. CalendarBridge (running quietly in the background on your Mac) picks it up and runs your local **Codex CLI**.
4. Once done, it writes the summary back into the event's notes and updates the title with the completion date (e.g. `2026--11--01 Original Title`) so you can read the result right in Apple Calendar on your phone.

It also includes a minimal native macOS Kanban dashboard (click the menu-bar pigeon icon) with three columns — **Waiting / Running / Completed** — where you can inspect start time, model, live logs, and optionally jump straight into the Codex desktop app.

---

## Installation & Usage

### Installation

#### Prerequisites

1. A Mac running **macOS 14+** (awake, online, and logged in).
2. **Codex CLI** installed and logged in (`command -v codex` works in your terminal).
3. A dedicated calendar under your **iCloud** account (default name: **`AI 任务`**, configurable in `config.json`). Do not use a local "On My Mac" calendar.

#### Option 1: Download the prebuilt installer (Recommended)

1. Download the latest `CalendarBridge-vX.X.X-arm64.dmg` from [Releases](../../releases).
2. Open the `.dmg` and drag `CalendarBridge.app` into `~/Applications` (or `/Applications`).
   > Note: The release build uses local ad-hoc signing. If macOS blocks the first launch, run `xattr -dr com.apple.quarantine ~/Applications/CalendarBridge.app` and open it again.
3. Initialize config, grant Calendar access, and run a dry-run preview:

```bash
APP="$HOME/Applications/CalendarBridge.app/Contents/MacOS/calendarbridge"

# 1. Generate default config at ~/Library/Application Support/CalendarBridge/config.json
"$APP" init-config

# 2. Request full Calendar access permission
"$APP" authorize

# 3. List synced calendars and verify your iCloud task calendar is visible
"$APP" calendars

# 4. Dry-run preview (does NOT run Codex or modify Calendar)
"$APP" once
```

4. Start watching in the foreground to test (press `Ctrl+C` to stop):

```bash
"$APP" watch --execute
```

#### Option 2: Build from source & run as a `launchd` background service

Requires Xcode (Swift 5.9+):

```bash
git clone https://github.com/WhiteBalance2800K/CalendarBridge.git
cd CalendarBridge

# Run tests + build
bash scripts/verify.sh

# Install to ~/Applications/CalendarBridge.app and initialize config (does not auto-start)
bash scripts/install.sh

# Authorize, verify calendars, and preview
"$HOME/Applications/CalendarBridge.app/Contents/MacOS/calendarbridge" authorize
"$HOME/Applications/CalendarBridge.app/Contents/MacOS/calendarbridge" calendars
"$HOME/Applications/CalendarBridge.app/Contents/MacOS/calendarbridge" once

# Start the background service
bash scripts/start.sh
```

To stop the background service (keeps all config, logs, and history):

```bash
bash scripts/stop.sh
```

### Usage

#### Submitting tasks from your phone's Calendar

Create a normal event in your dedicated iCloud calendar (**no attendees, no recurrence**):

**Example 1 — Run immediately**

```text
Title: 执行：Use Sol to write a log cleanup script

Notes:
Write a bash script that cleans .log files older than 30 days with a --dry-run flag.
```

**Example 2 — Scheduled run (turn OFF "All-day" and pick a start time)**

```text
Title: 定时：Weekly progress summary

Notes:
Summarize this week's project updates in under 300 words.
model: Astra
revision: 1
```

#### Day-to-day tips

- **Choosing a model**: Mention `Astra`, `Sol`, `Terra`, or `Luna` anywhere in the title or notes (case-insensitive), or leave it blank for keyword-based auto-routing.
- **Rescheduling & cancelling**: Before a scheduled task starts, drag the event to a new time to reschedule; delete the event or remove the `执行：` / `定时：` prefix to cancel.
- **Re-running an event**: Changing a finished event back to `执行：` won't re-run identical content. To re-run intentionally, bump `revision: 2` (or `提交版本：2`) in the notes, then set the title back to `执行：...`.
- **Feedback divider**: Everything below `--- CalendarBridge 自动反馈 ---` is managed by CalendarBridge — keep your instructions above that line.
- **Scan window**: Defaults to 30 days back through 365 days ahead.
- **Opening the Mac dashboard**: Double-click `CalendarBridge.app` or click the pigeon icon in the menu bar; closing the window never stops the background service.

---

## How It Works & Configuration

### How does it work?

It is a **100% native macOS app** built with **Swift, SwiftUI, AppKit, EventKit, and `launchd`**, with **zero third-party dependencies** (macOS 14+).

#### 1. End-to-end flow

```text
Create an event in iPhone Calendar (执行：... / 定时：...)
  → iCloud syncs to your Mac
  → EventKit fires EKEventStoreChanged (plus wake / unlock / network recovery / 15-min safety check)
  → 2-second debounce, then read the dedicated iCloud calendar
  → Record the task in the local ledger (ledger.json), then update event title to "执行中："
  → Pick the model by rule, launch `codex exec` inside a sandbox
  → Save the result locally first, then write status + summary back to the calendar event
```

#### 2. Key mechanics (in plain English)

- **Event-driven, not busy-polling**: Driven primarily by macOS `EKEventStoreChanged` notifications, plus wake, screen unlock, and network-restore hooks. A low-frequency read-only safety check runs every 15 minutes by default in case a notification was missed. When idle, it never calls any model.
- **One-shot wall-clock timer**: For `定时：` events, the start time is saved to the ledger and a single system wall-clock timer is armed for the next due task.
- **Model routing**: Without an explicit model code, simple keyword routing picks `Astra` (deep/architecture), `Sol` (coding/debugging/analysis), or `Luna` (everything else). It reads your local `~/.codex/models_cache.json` to select the newest visible version in that family, falling back to your config mapping if unavailable.
- **No duplicate runs & no blind overwrites**:
  - Every task is keyed by `external calendar UID + SHA-256(title + user notes)` in `ledger.json`, protected by an exclusive file lock (`flock`) with serial execution.
  - If the Mac crashes or power is lost mid-run, the next startup marks that in-flight task as **Waiting for confirmation** instead of re-running it automatically.
  - Before writing feedback back to Apple Calendar, it checks the latest local snapshot so it won't overwrite edits you made on your phone while the task was running.
- **Sandboxing & clean child shutdown**:
  - Runs Codex with `--ask-for-approval never` in `workspace-write` or `read-only` sandbox mode (no unsandboxed bypass flag). Extra writable folders must be explicitly listed in `writableDirectories`, and can never overlap the state directory.
  - A read-only liveness pipe links the parent and child process group — even if CalendarBridge is force-killed (`SIGKILL`), the worker process group is terminated cleanly.
- **Live short titles & Codex GUI deep links**:
  - During execution, the same Codex session emits a brief 8–12 character title line that updates the Kanban board in real time without spawning a second model call.
  - With `"codexGUI": true`, CalendarBridge records the real `thread_id` and adds an **Open in Codex** button (`codex://threads/<id>`) in the detail drawer.
- **Read-only native dashboard**:
  - The UI only reads `ledger.json` and run logs; the slide-out drawer runs on an AppKit Core Animation layer, and logs stream incrementally in a native TextKit 2 `NSTextView`.

### Configuration

Config lives at `~/Library/Application Support/CalendarBridge/config.json` (also reachable via the gear icon in the dashboard). See [`config/config.example.json`](config/config.example.json):

| Field | Description |
| --- | --- |
| `calendarName` | Dedicated iCloud calendar name (default `AI 任务`, case & whitespace insensitive) |
| `calendarIdentifier` | Optional unique calendar ID from `calendars` if multiple calendars share a similar name |
| `codexPath` | Absolute path to the `codex` binary |
| `workspace` | Default working directory for Codex runs |
| `stateDirectory` | Directory for ledger, lock, and run logs (must not overlap `workspace`) |
| `models` | Default model slugs for `astra / sol / terra / luna`, or `{}` to use Codex's default |
| `modelCatalogPath` | Path to local Codex cache (`~/.codex/models_cache.json`) for picking the newest version per family |
| `sandbox` | `workspace-write` or `read-only` |
| `writableDirectories` | Extra directories Codex is allowed to write to (absolute paths) |
| `reconciliationSeconds` | Safety check interval in seconds (default `900`) |
| `codexGUI` | Set `true` to record session IDs and enable **Open in Codex** in the dashboard |

Restart the service after editing `config.json` (`bash scripts/stop.sh && bash scripts/start.sh`).

### Caveats & Limitations

- **iCloud sync latency**: Push timing is controlled by Apple iCloud (typically seconds to tens of seconds).
- **Mac must be awake and online**: Tasks won't run while the Mac is asleep or powered off; missed/due tasks are picked up automatically after wake.
- **Single Mac per task calendar**: The instance lock is local, so don't point two Macs at the same task calendar.
- **Keep your state directory private**: `~/Library/Application Support/CalendarBridge/` stores task prompts, tool logs, and outputs — never publish it.
