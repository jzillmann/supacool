# Agent hook protocol — how busy state and notifications reach the board

Every card state transition on the Matrix Board (Working / Waiting / Starting) and every
Resume affordance ultimately comes from this protocol. It is referenced all over the
codebase but was previously specified nowhere; this is the wire contract. Read before
touching busy-state, card classification, notifications, session-id capture, or hook
installation (local or remote).

## Big picture

```
claude / codex / pi process (inside a Supacool terminal, local or via ssh+tmux)
  └─ agent fires a lifecycle hook (UserPromptSubmit, Stop, Notification, …)
      └─ hook command: echo "<ids> …" | nc -U $SUPACOOL_SOCKET_PATH
          └─ AgentHookSocketServer (Unix domain socket, one per app process)
              ├─ onBusy         → WorktreeTerminalManager busy flags → card buckets
              └─ onNotification → system notification + captureAgentNativeSessionID
                                   (session_id → @Shared(.agentSessions) → Resume)
```

The agent side is deliberately dumb: a `printf`/`echo` piped through `/usr/bin/nc -U -w1`.
No CLI binary, no dependencies beyond `nc`, works identically over the ssh reverse-forward.

## The socket

`AgentHookSocketServer` (`supacode/Infrastructure/AgentHookSocketServer.swift`) listens on

```
/tmp/supacool-<uid>/pid-<app pid>
```

- Directory is `0o700`; one socket per running app process.
- On startup, stale `pid-*` files whose process no longer exists (`kill(pid, 0)` probe)
  are pruned, so crashed instances don't accumulate sockets.

## Environment variables

Injected into every terminal Supacool spawns (`WorktreeTerminalState`, ~line 1284) and
exported by the remote bootstrap script (`RemoteSpawnClient`):

| Variable | Meaning |
|---|---|
| `SUPACOOL_SOCKET_PATH` | Path to the app's hook socket (remote: the reverse-forwarded socket) |
| `SUPACOOL_WORKTREE_ID` | `Worktree.ID` (directory path), **percent-encoded** so it survives whitespace |
| `SUPACOOL_TAB_ID` | The terminal tab UUID == `SessionTerminal.id` |
| `SUPACOOL_SURFACE_ID` | The Ghostty surface UUID |
| `SUPACOOL_WORKTREE_PATH` / `SUPACOOL_ROOT_PATH` / `SUPACOOL_REPOSITORY_PATH` | Plain paths for user scripts (`supacode/Domain/Worktree.swift`); not part of the hook wire format |
| `SUPACOOL_REPO_ROOT` / `SUPACOOL_WORKTREE_ROOT` | Same idea, injected by `WorktreeTerminalState` for repo setup scripts (the pair the README documents); not part of the hook wire format |

Hook commands guard on the first four being non-empty and no-op otherwise (`|| true`), so
running an agent outside Supacool is harmless.

## Wire format

Two message shapes, newline-framed (parser in `AgentHookSocketServer`):

**Busy flag** — flips the per-tab busy bit:

```
<worktreeID> <tabID> <surfaceID> <0|1> [<pid>]\n
```

The optional 5th field is `$PPID` of the hook shell — i.e. the agent process itself.
Supacool tracks it so a ~30 s sweep (`AgentPIDSweep`) can clear busy state if the agent
crashes before its busy-off hook fires. Pre-upgrade hook installs omit the field; the
parser tolerates both.

The sweep has two passes, and **only the first may touch awaiting-input**:

| Pass | Trips when | Clears busy | Clears awaiting |
|---|---|---|---|
| dead-PID (`pid-gone`) | `kill(pid, 0)` says the process is gone | yes | **yes** — nobody is left to wait on |
| stuck-busy (`busy-stale`) | PID alive, no busy hook and a byte-stable screen for `stuckBusyStaleSweepThreshold` sweeps (~90 s) | yes | **no** |

The stuck-busy screen read is pinned to the **registration's own surface**, not the tab.
Busy registrations are per-surface; `readScreenContents(tabID:)` resolves through the
*focused* pane. In a split tab that meant judging pane A's liveness by pane B's screen — and
a sibling pane idle for hours is trivially byte-stable, so the watchdog kept clearing the
latch of the pane that was mid-turn. Trace 80BB762E: 24 fires, **none** before the tab was
split, the last one 35 s before a screenshot of the agent visibly working; fleet-wide,
multi-surface tabs were 3.6× likelier to see a `busy-stale` fire than single-surface ones.
Any future reasoning about one particular agent must read that agent's surface
(`WorktreeTerminalState.readSurfaceContents(surfaceID:)`), never the tab.

The asymmetry is load-bearing. A byte-stable screen under a live PID is precisely what an
agent *parked at a prompt* looks like, so it corroborates awaiting rather than refuting it.
Clearing the chip there dropped a session out of Waiting on Me 58 s after the hook correctly
promoted it and left it unnoticed for two hours (trace F5D06013, 19:19:00 → 19:19:58).

Correspondingly, every path that releases the busy latch **without** a `busy=false` edge —
an awaiting-input notification, a `Stop` — must also drop the tab's PID registrations
(`releaseAgentPIDRegistrations`). Otherwise the watchdog stays armed against a latch that is
already down and fires ~90 s later for nothing. That omission is what made the trace above
reachable at all. Guarded by `awaitingInputHookSurvivesTheStuckBusyWatchdog` and
`stopHookDisarmsStuckBusyWatchdog`.

**Notification** — two lines, header then JSON payload:

```
<worktreeID> <tabID> <surfaceID> <agent>\n
{"hook_event_name": "...", "title": ..., "message": ..., "last_assistant_message": ..., "session_id": ...}\n
```

Parsed into `AgentHookNotification { agent, event, title, body, sessionID }`. The
`session_id` is the agent-native conversation id (Claude Code's `session_id`) — capturing
it is what makes **Resume** possible after a relaunch.

## Hook installation (local)

`AgentHookSettingsFileInstaller` writes managed hook commands into each agent's own
config (Claude's `settings.json`, Codex's config). Command strings are built by
`AgentHookSettingsCommand` (`supacode/Features/Settings/BusinessLogic/`); the
`SUPACOOL_SOCKET_PATH` marker identifies commands we own (`AgentHookCommandOwnership`),
and known-broken historical variants are pruned on re-install rather than left to fire
alongside the fixed ones.

Event wiring (see `ClaudeHookSettings` / `CodexHookSettings` for the current truth):

- **busy on**: `UserPromptSubmit`, `PreToolUse`. PreToolUse matters — it's the only hook
  that fires when the agent resumes after a permission grant.
- **busy off**: `Stop`, `SessionEnd`, `PostToolUseFailure`.
- **PreToolUse special case**: blocking tools (`AskUserQuestion`, `ExitPlanMode`) emit a
  synthetic *Notification* ("Claude is waiting for your input") instead of busy-on, so the
  card flips to Waiting rather than Working.
- **Notification hooks** forward the agent's JSON payload verbatim (that's where
  `session_id` rides along).
- Codex mirrors the Claude wiring with an explicit Bash matcher on PreToolUse; pi is
  handled via a pi extension.
- **agy (Antigravity)** gets a plugin Supacool owns completely,
  `~/.gemini/config/plugins/supacool/` (`AntigravityHooksInstaller`), written on agy
  spawn/resume. `PreInvocation` → busy on (`$PPID` is agy); `Stop` → busy off + notification.
  agy's payload is camelCase (`hookEventName`, `conversationId`) and has no final message,
  so `AgentHookSocketServer` reads it from the payload's `transcriptPath` (last `MODEL`
  step; only paths under `/.gemini/`). Not installed on remote hosts yet.
- **Hooks route by the hook process's environment**, so the agent must run its turns in
  the terminal's own process tree. Codex 0.158+ otherwise hands turns to a shared
  app-server daemon that inherits the `SUPACOOL_*` env of whichever terminal started it;
  every Codex hook then reported that one tab, and review loops never saw their
  reviewer's Stop. Supacool launches and resumes Codex with `--no-daemon`
  (`AgentRegistry.codexBuiltin`) for this reason — keep it. A hand-typed `codex` has no
  such flag, so every Codex hook command starts with `CodexHookSettings.daemonGuard`: it
  exits when the hook's `$PPID` has no controlling tty (the daemon has none, a TUI has
  one). A daemon-run turn then reports nothing, instead of putting its final message —
  and the PR URLs in it — on another card. Outdated command strings are listed in
  `CodexHookSettings.historical*Commands` (local) and pruned by `SUPACOOL_SOCKET_PATH`
  match (remote), so a reinstall replaces them and does not stack a duplicate.
- **A misrouted id is recovered, not lost.** A Codex started without `--no-daemon` (an
  older build, or hand-typed) never gets its `session_id` captured. On Resume, a secondary
  agent terminal without an id is looked up in the agent's own store
  (`NativeSessionLocatorClient`: Codex rollouts under `~/.codex/sessions/YYYY/MM/DD/`, matched
  by cwd + launch prompt + start time) and the id is persisted. With no match, the agent's
  resume picker opens. Launch reattach therefore never turns such a terminal into a blank
  shell, because a blank shell would take its tab id.

## Remote sessions (ssh + tmux)

The same protocol crosses the wire via an SSH reverse forward
(`-R <remoteSock>:<localSock>`, with `StreamLocalBindUnlink=yes`), so a remote-side hook
does the *identical* `nc -U $SUPACOOL_SOCKET_PATH`. Key choices (details and rationale in
`RemoteSpawnClient.swift` and [`remote-hosts.md`](./remote-hosts.md)):

- The bootstrap script **exports the `SUPACOOL_*` tuple itself** instead of SSH `SetEnv`,
  because `AcceptEnv` allow-lists silently drop the vars on default sshd installs.
- `SUPACOOL_TAB_ID` / `SUPACOOL_SURFACE_ID` match the Mac-side UUIDs, so remote payloads
  route through the exact same `onBusy`/`onNotification` paths — the board can't tell
  local from remote.
- `RemoteHookInstaller` installs the hook config on the host (base64-encoded JSON merged
  via a python heredoc — env vars `SUPACOOL_HOOK_CONFIG_PATH`, `SUPACOOL_HOOK_B64`,
  `SUPACOOL_PI_EXTENSION_B64`).

## Consumption inside the app

`WorktreeTerminalManager.configureSocketServer` owns both callbacks:

- `onBusy` updates the per-surface busy latch; `BoardRootView.classify(_:)` reads the
  session-merged activity on every render to bucket cards (see
  [`architecture.md`](./architecture.md) § busy-state wiring and the card status
  classifier).
- `onNotification` posts the system notification and calls
  `captureAgentNativeSessionID(worktreeID:tabID:surfaceID:notification:)`.
- Every `Stop` notification also emits `TerminalClient.Event.agentTurnEnded` with the exact worktree, tab, surface,
  agent, and final-message body before terminal-state lookup. The bounded PR review loop consumes that event as its
  authoritative turn boundary. It matches exact terminal identity, requires the reviewer marker + JSON payload,
  and never advances from a busy-state transition or polling heuristic.

### Surface-keyed resolution & auto-adoption (multi-agent, since 2026-07)

Hooks resolve to a `SessionTerminal` in this order:

1. a **pane terminal** whose `id` equals the reporting `SUPACOOL_SURFACE_ID`,
2. else the **tab terminal** (`terminal.id == tabID`) — but only when the hook came from
   the tab's *creation surface* (`WorktreeTerminalState.creationSurfaceIDByTab`; unknown
   creation surface ⇒ legacy fallback to the tab terminal),
3. else the hook comes from an untracked split pane of a session-owned tab →
   **auto-adoption**: a new `.agent` pane terminal (`id = surfaceID`,
   `hostTabID = tabID`) is appended with the hook's agent and `session_id`. This is how
   an agent hand-typed into a ⌘E split becomes tracked and resumable. A `.shell` tab
   terminal that emits agent hooks is instead *promoted* in place.

Guards: a tab terminal registered to a different agent still drops foreign hook ids
(exiting claude and running codex in the same pane keeps the claude resume id); pane
terminals are user-driven, so there the latest agent wins. This also fixed a real bug:
before surface keying, a hand-typed same-type agent in a split silently **overwrote** the
primary's captured resume id (splits share `SUPACOOL_TAB_ID`).

Busy clearing is surface-scoped: an awaiting/Stop hook clears only the reporting
surface's latch, and a busy edge from one surface never clears an awaiting prompt raised
by a *different* surface — so a working sibling keeps the tab In Progress (working wins)
while another pane's permission prompt is pending.

### The hooks alone cannot answer "is it working?"

**This is the protocol's sharpest edge.** `UserPromptSubmit` and `PreToolUse` are the only
busy-on edges, so a turn the agent spends *thinking* — reasoning with no tool call — emits
**nothing at all**, sometimes for minutes. Worse, the blocking-tool special case above
fires a `Notification` *instead of* busy-on, and that notification **clears the busy
latch** by design. Put the two together and you get trace D5AF6FE4: `AskUserQuestion`
cleared the latch, the awaiting lease expired 8s later, and the card sat in **Waiting** for
2.5 minutes while the terminal plainly read `thinking more`.

So busy is fused from **three** sources, and `WorktreeTerminalManager.isAgentBusy` is true
if *any* holds:

| Source | Set by | Lives for |
|---|---|---|
| hook latch | `onBusy(active:)` | until busy-off / `Stop` / an awaiting notification |
| optimistic busy | a submitted prompt (`handleInputObserved`) | 15s TTL |
| **screen-working** | the agent's own interrupt hint on screen (`isAgentWorkingScreen`) | while the hint is visible, +3 ticks of grace |

The screen-working lease is the only one that survives a hook-silent think. It reads the
`esc to interrupt` footer that claude/codex paint for the whole turn — a *semantic* read of
the agent's own UI, deliberately **not** a "did the screen repaint" diff (a repaint also
fires for cursor blinks, scrollback and focus; a user scrolling an idle card would turn it
green). Two invariants worth keeping:

- The hint list is **interrupt**, never **cancel** — Claude's *approval prompt* footer reads
  `Esc to cancel`, so matching "cancel" would classify a permission prompt, the exact
  opposite state, as working. `AgentWorkingScreenTests` guards this.
- Hooked tabs are **not** excluded from this scan (they used to be, on the theory that the
  hook stream told us everything — it does not). They *are* skipped while the hook latch is
  already on, since a read tells us nothing new then. The awaiting-*prompt* screen fallback
  remains hookless-only.

Cost is bounded: a tab that shows neither a hook nor a hint for `screenWorkingQuietTickLimit`
ticks (~2 min) drops out of the scan until the next hook or submit re-arms it, so a board of
long-idle cards costs no screen reads. Tabs of **parked** sessions (Standby) are skipped
outright — the classifier answers `.parked` before it looks at activity, so a read there
changes nothing on the board. And every fingerprint read uses the `.active` scope
(`GhosttySurfaceBridge.ScreenReadScope`): ghostty's `GHOSTTY_POINT_SCREEN` is *scrollback
plus written rows*, not the viewport, so the former `.screen` read dragged a long-lived
agent's whole scrollback through `String` and `split` once a second per tab — the main
thread stalls that made a 40+ terminal board feel sluggish. The scan's bookkeeping (miss counters,
prompt candidates, quiet ticks) is `@ObservationIgnored`; views read only `screenWorkingTabs`,
which changes when a tab starts or stops working. Observation is per-property, so an observed
map the scan rewrites each tick redraws every card once a second.

### One state, not three booleans

`BoardSessionStatus.classify` takes a single `AgentActivity`
(`.working` / `.wantsInput` / `.deferredWork` / `.idle`), produced by
`WorktreeTerminalManager.agentActivity(worktreeID:tabID:)`. It used to fuse three
independent booleans at the call site, which is how the card could fall through to
"Waiting" whenever all of them happened to be false. There is now exactly one definition of
"the agent is working", in one place.

### Deferred-work lease (intentional idle ≠ waiting on the user)

Claude can end its turn *on purpose* while something external runs — holding for CI, a
background poller, a timed re-check. The Stop hook body carries the agent's last message;
`isDeferredWorkSignal` matches it against a phrase list ("check back", "waiting on ci",
"poll pending", "background poller", "holding for", …) and, on match, takes a
**deferred-work lease** for the tab. While the lease is live, `classify` keeps the card
**In Progress** even though the busy bit is off.

- Lease duration: parsed from the body when it names one ("in ~7 min" → 7 min + 90 s
  buffer), else a 15-minute fallback TTL.
- Lease cleared by: any busy-on edge, any non-deferred Stop, a hard awaiting-input
  signal, or TTL expiry (at which point the card falls through to Waiting on
  External / Waiting on Me — a dead hold always resurfaces).

**Soft vs hard awaiting signals.** Claude's built-in idle reminder (`Notification`, body
exactly "Claude is waiting for your input", fires ~60 s after the prompt goes idle) is
*soft*: while a lease is active it is suppressed — otherwise every hold longer than a
minute got dumped into Waiting on Me (trace BF99621E). Permission / approval
notifications are *hard*: they always promote to `.awaitingInput` and release the lease.
Known caveat: the synthetic PreToolUse notification for blocking tools reuses the idle
reminder's exact body, so an AskUserQuestion asked as the very first tool call after a
deferred-work Stop is masked until the lease expires (bounded by the 15-min TTL; any
other tool call first clears the lease via its busy-on edge).

## Gotchas

- **Preview instances**: `scripts/preview-isolated.sh` strips inherited `SUPACOOL_*` vars
  so a preview launched from inside a Supacool terminal can't talk to the parent app's
  socket.
- **Why there's no "Ready vs Wants Input" bucket**: the protocol carries a busy bit and
  notifications, but no distinct "ready for review" event — that's the protocol extension
  [`out-of-scope.md`](./out-of-scope.md) refers to.
- **Tests**: `AgentHookSocketServerTests`, `AgentHookCommandTests`,
  `ClaudeProgressHookTests`, `CodexHookPayloadTests`, `AgentPIDSweepTests`,
  `RemoteHookInstallerTests`, `AwaitingInputSignalTests`, `AgentWorkingScreenTests`,
  `DeferredWorkSignalTests`, and the deferred-work / awaiting / thinking-gap cases in
  `WorktreeTerminalManagerTests` are the executable spec; extend them when you change any
  of the above.
