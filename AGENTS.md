# AGENTS.md

This file is guidance for coding agents (Claude Code, Codex) and contributors.

## Project overview

iMessage Max is an MCP (Model Context Protocol) server for iMessage, built for AI assistants to call.

The goal is to cut tool calls per user intent from 3-5 down to 1-2. Tools are shaped around what someone wants to know, not around the database tables. The tool list and what each tool is for are in `README.md`.

The project is written in Swift and lives in `/swift/`.

## Build, install, run

```bash
cd swift
make install    # builds the app, installs it, registers the helper, verifies health
```

`make install` replaces the live service that every MCP client uses through plug. Run it when a change needs to reach that service, for example to check behaviour on real data. Code-only work verified by tests does not need it. Before installing, copy the current `iMessage Max.app` to a scratch folder so you can put it back.

It builds `dist/iMessage Max.app` with `script/assemble_app.sh`, removes the installed `iMessage Max.app` and copies the new bundle to the same place (never copy over a running signed binary: macOS kills the process). That place is `/Applications` when the DMG or the cask put a copy there, so one bundle owns the helper label, and `~/Applications` otherwise. Then it opens the app with `--register-helper`. That flag registers the helper with `SMAppService`, restarts a running one on the new binary, and replaces a pre-2.0 install. `SMAppService` keeps an agent that is already registered on the plist launchd loaded first, so a register alone never picks up a changed plist. Each registration writes the bundled plist's SHA-256 to `registered-agent.sha256` beside the helper's token, and when the bundled plist no longer matches it (or the file is missing), the restart unregisters and registers again instead of a kickstart. A normal app launch does the same for a running helper. An unchanged plist is never registered again, because a new registration can show a "background item added" notice. The helper runs from `Contents/MacOS/imessage-max` inside the app, under the agent plist `macos/Resources/LaunchAgents/com.cyberpapiii.imessage-max.helper.plist`, which the app bundles in `Contents/Library/LaunchAgents/`. macOS charges an in-bundle helper's Full Disk Access, Contacts and Automation to the app, so each Privacy list shows one "iMessage Max". Do not hand-write a plist into `~/Library/LaunchAgents`.

`make install` fails before the copy when the running companion has not quit within 5 s. It opens the app with `open -n`: for a moment after the old companion dies, LaunchServices still lists it, and a plain `open` then sends that dead instance a reopen event (error -600) and launches nothing, so `--register-helper` never runs (on 2026-11-09 the old helper kept running and verify passed against it). When no companion from the installed bundle runs within 10 s, install opens it once more, and fails after the second try. It then waits up to 45 s for launchd to run the helper as a pid other than the one before the copy, and fails, naming the old pid, when none appears, so verify never passes against the old helper. Never put `$(MAKE)` on a recipe line with `rm`, `ditto` or `open`: `make -n` runs every line that holds `$(MAKE)`, so a dry run would replace the installed app.

Updates take effect without the app (088 #19). The `--http` helper reads its own executable every 5 s (`UpdateWatcher`, a Dispatch timer). When the file is replaced and looks the same on two reads, the helper waits for no tool call to be in flight (`ToolCallDispatch.callsInFlight`, at most 120 s), drains as on SIGTERM and exits 75 whatever Keep running says, so launchd starts the new binary. A `wait_for_messages` call would hold that wait for up to its timeout, so once the new file is complete every wait returns `status: "stopping"` and new ones return at once (`MessageArrivals.updatePending`). Every stop (SIGTERM, SIGUSR1, update) runs one drain, which `ServerStartup.runHTTP` owns and `HTTPTransport`'s `onDrain` starts. It ends waits the same way, and HTTP and socket calls in flight get the same 15 s (`HTTPTransport.maximumGracefulShutdownDuration`) to finish and have their replies written. The socket stops accepting and stops reading at once, so a bridge with no call running is closed right away. A tool that blocks on an outside event must end on both. This applies to any `--http` server, so a scratch server whose binary you rebuild stops with exit 75. The helper cannot load a changed plist, since only the app can register it, so at start it compares the bundled plist with `registered-agent.sha256` and logs a warning that names the app and `--register-helper`. The companion handles the plist: at launch and on its minute check it restarts a helper that is outdated, answering or not, registering again when the plist changed. On the minute check it gives a helper on an old binary 3 minutes to restart itself first.

A live check that must not disturb the installed helper builds a test variant: `APP_NAME`, `APP_BUNDLE_ID`, `HELPER_LABEL`, `HELPER_PORT`, `HELPER_SOCKET` and `HELPER_TOKEN_FILE` override the app name, bundle id, label, port, socket path and token file in `script/assemble_app.sh`. The socket's and token's folders must already exist with mode 0700. Launch a test variant with `--client-root <folder>` to connect clients against fixture configs in that folder, never your own. A test variant never touches a pre-2.0 install. Quit it, then remove it with `open -n "<app>" --args --unregister-helper`, then delete the app.

The binaries are signed with hardened runtime and the entitlements in `swift/iMessageMax.entitlements`, the app and the helper alike. The identity comes from `script/signing_identity.sh`: `SIGN_IDENTITY` (a certificate SHA-1) when set, otherwise the valid "Developer ID Application" identity in the keychain that expires last. A stable Developer ID signature keeps macOS from revoking Full Disk Access on every rebuild. A contributor without a Developer ID gets an ad-hoc signature and a printed warning, and must grant Full Disk Access again after each build. `make sign` builds and signs without touching the service.

Other Makefile targets:
- `make test` runs the full test suite (`FILTER=ClassOrMethod` for a subset)
- `make status` checks process, version, signature, health
- `make app` builds and signs `dist/iMessage Max.app` without installing it
- `make logs` tails the helper log, `~/Library/Logs/iMessage Max/imessage-max.log`. launchd cannot expand `~`, so the plist passes `--log-file` and the server opens the file itself
- `make restart` runs `launchctl kickstart -k` on the helper. A kickstart within the plist's 10 second `ThrottleInterval` of the last launch waits out the rest of it. The plist's `KeepAlive` has `SuccessfulExit` false, so launchd relaunches the helper after any exit but a zero one, a crash included, after the `ThrottleInterval`. On SIGTERM (`launchctl kill`, Activity Monitor) the helper drains, then exits 75 (`KeepRunning.relaunchExitCode`) so launchd starts it again, or exits 0 so it stays down when the companion's Keep running setting is off. That setting is the `stay-stopped` file beside the token (`ServiceDefaults.stayStoppedFileName`), so a helper with `--token-file` reads it from that file's folder. The helper reads it as it stops, so a change needs no restart. SIGUSR1 drains the same way and always exits 0, so the helper stays down whatever the setting says; the Homebrew cask's `uninstall` sends it. The companion stops the helper with `launchctl bootout`, which unloads the job whatever the setting says, until the next login or until it starts it again by registering. The plist sets `ExitTimeOut` to 20 s: launchd's default is 5 s, shorter than the drain's 15 s bound (`HTTPTransport.maximumGracefulShutdownDuration`), and a SIGKILL mid-drain relaunches the helper even with Keep running off. `ServiceFilesContractTests` keeps the two in step.
- `make clean` removes debug artifacts and clears the helper log
- `make version` checks that the version sites agree, and `make release-check` runs everything that must pass before tagging, the same targets as `build.yml` (see `docs/RELEASING.md`)
- `make shellcheck`, `make test-shutdown`, `make test-companion`, `make test-contract` and `make test-conformance` are the other checks in `release-check`. Add a check as a target there and call it from `build.yml`; `ServiceFilesContractTests` fails when the two differ

The companion's Keep this Mac awake setting (off by default) is the `keep-awake` file beside the token (`ServiceDefaults.keepAwakeFileName`). While it exists, the HTTP helper holds a `PreventUserIdleSystemSleep` power assertion (`Server/KeepAwake.swift`). A Dispatch timer checks the file every 5 s, and `diagnose` checks it again before it reports `power`, so a change needs no restart.

The server runs as the launchd agent `com.cyberpapiii.imessage-max.helper`. The default port is 47821, and the bundled agent plist can pin another with `--port`. It starts at login and restarts after a crash. While Keep running is on (the default) it also restarts after a plain quit. Stop in the companion keeps it down until the next login. System Settings → General → Login Items & Extensions lists it once, as iMessage Max, under "App Background Activity".

Startup must never turn into a relaunch loop. `HTTPTransport.connect` returns only once the bind has an outcome (Hummingbird's `onServerRunning`), and the socket and the `Started` line come after it. When another process holds the port, such as another user's helper, the helper logs one line naming the port, logs `Started ... http=port_in_use`, keeps serving stdio bridges over its socket, and retries the bind on a Dispatch timer (1 s doubling to 30 s) until the port frees; `diagnose` reports it in `http.state` (`port_in_use`, with a fix), and the companion shows a port conflict. Any other bind error, and a token or folder the helper cannot use, logs one `Startup failed: <reason>` line (`StartupFailure.marker`) and exits non-zero. The companion reads `last exit code` and `last terminating signal` from `launchctl print`, and that line from the log's tail, and shows a failing state with the reason instead of Stopped. A standard token file with a mode looser than 0600 is set to 0600 with a warning, not refused; a `--token-file` stays refused. `SocketSupervisor` checks the socket file every 30 s and listens again if it was deleted, or if another helper held it at launch and has gone; open bridge sessions survive.

Every HTTP request needs `Authorization: Bearer <token>`, on every route and both eras. On first start the server writes a random token to `~/Library/Application Support/iMessage Max/token` (mode 0600, folder 0700) and reuses it after that. It refuses to start if the file is owned by someone else, is not a regular file, or holds anything but a token, and it never overwrites that file. A standard token file that other users could read is set to 0600 with a logged warning; a `--token-file` with that mode is refused. `--token-file <path>` points a dev or test server at another file, in a folder that already exists and belongs to you; the server leaves that folder's mode alone. A missing or wrong token gets 401 and one `auth=rejected` stderr line, which never holds the token. Stdio needs no token.

Clients reach it through plug (HTTP, `protocol = "legacy"`, with the token as `auth_token`). After restarting the service, clients may need to reconnect (for example with `/mcp` in Codex).

`make build` uses SwiftPM's default build system with a separate release scratch directory. It discovers the output with `--show-bin-path`, embeds the helper Info.plist at link time and stages the executable atomically at `.build/$(uname -m)-apple-macosx/release/imessage-max`. The app assembler still reads `.build/release/imessage-max` through the stable link.

### Manual build and run (without Makefile)

```bash
cd swift
make build   # a bare `swift build` omits the embedded Info.plist, so Contacts can never be granted
BIN=.build/arm64-apple-macosx/release/imessage-max

# stdio bridge (what Codex and Claude Desktop launch): copies stdio to the
# running helper's socket and reads no Messages data itself
$BIN

# stdio served in this process, for development; needs its own Full Disk Access
$BIN --direct

# HTTP mode (for plug, Inspector, etc.), with a scratch token and socket so it
# does not share the installed service's port, token or socket
mkdir -m 700 -p /tmp/imax-dev
$BIN --http --port 18484 --token-file /tmp/imax-dev/token --socket-path /tmp/imax-dev/mcp.sock
$BIN --socket-path /tmp/imax-dev/mcp.sock   # a bridge to that helper
```

### Stdio bridge across helper restarts

The bridge (`Server/StdioBridge.swift`) outlives helper restarts, so an update, a crash or a Keep running relaunch never strands Codex or Claude Desktop. It waits up to 15 s for the socket, at start and after a drop, which covers launchd's 10 s ThrottleInterval. When the helper drops the connection, the bridge:

- answers each request the old helper had received with -32000 ("iMessage Max restarted while this request was running…"). It never resends them, because a `send` may already have gone out.
- holds new client messages in order, up to 64 messages or 4 MB, and sends them once it reconnects. A request past that bound gets -32000 at once. Queuing beats failing fast here: a restart takes about 10 s, and those requests have reached no helper, so sending them later runs nothing twice.
- reconnects with backoff (100 ms doubling to 500 ms), on its own threads, with no Swift task sleep. For a legacy session it replays the client's last successful `initialize` under a bridge-owned id (`imessage-max-bridge-replay-<n>`), drops the reply, sends the client's `notifications/initialized`, and then the queue. Modern-era (2026-07-28) messages are stateless and need no replay. A helper that accepts but never answers the replay is cut off when the grace runs out.
- gives up after 15 s, answers the queue with the reason, and exits 75. When this user has no desktop login (the State:/Users/ConsoleUser session list in SystemConfiguration), the reason says so: the helper runs only inside a desktop login, so SSH alone cannot start it. Never reaching a helper at start still exits 69.

When the client closes stdin, the bridge closes its side of the socket and the helper still answers every request it has received, on either era, before it closes too. Calls still running after 60 s (`DualEraStdio.endOfInputBound`) are cancelled first. `--direct` does the same.

The bridge parses JSON-RPC only to track replies and the handshake. `StdioBridgeReconnectTests` drives each step against a fake helper, and `BridgeRestartTests` SIGKILLs and restarts a real scratch helper under a real bridge process.

A bare executable cannot hold a Contacts grant of its own. It never prompts when it runs headless, and System Settings cannot add an executable to Contacts by hand. Started from a terminal, it asks, and macOS records the grant for the terminal app, so the grant covers only processes that terminal starts. Work that needs contact names under launchd or an MCP client runs through the helper inside the app (`make install`).

## Running the test suite

```bash
cd swift
CI=true swift test                                      # full suite
CI=true swift test --filter 'iMessageMaxTests.HTTPTransportTests/'   # one class
CI=true make test FILTER=HTTPTransportTests             # via the Makefile
```

Set `CI=true` when running tests from an agent shell. Without it, some tests take a path meant for an interactive machine.

`--filter` matches a substring of the test class or method name, so `--filter testNoTaskSleepInServiceSources` runs a single case.

From an agent shell, xctest can hang forever in a cfprefsd XPC wait (`_CFPreferencesCopyAppValueWithContainerAndConfiguration`) as soon as a test touches ImageIO or `CNContactStore`. The fault is intermittent and comes from the environment, not the code. One hung class blocks the whole run with no output, and the machine has no `timeout` binary. If a full run stalls, check with `sample <xctest pid> 1`. Then run each class alone under a 90 s watchdog (`swift test --skip-build --filter 'iMessageMaxTests.<Class>/'`) and report any class that hung as unverified, not as passing.

A test that copies a WAL-mode SQLite fixture must run `PRAGMA journal_mode=DELETE;` on it first, or copy its `-wal` and `-shm` files too. `Database` opens `mode=ro`, and a WAL file without its `-shm` fails to open with an error that looks like an unreadable database.

The wire contract shared with the companion app has its own tests: `cd contract && swift test`.

### Test via MCP protocol

The HTTP examples pass the token to curl on stdin (`-K -`), because other users can read a process's arguments with `ps`.

```bash
# stdio mode, in process
echo '{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{}}' | ./.build/release/imessage-max --direct

# HTTP mode, legacy era (session-based)
printf 'header = "Authorization: Bearer %s"\n' "$(cat ~/Library/Application\ Support/iMessage\ Max/token)" |
curl -K - -X POST http://localhost:47821 \
  -H "Content-Type: application/json" \
  -H "Accept: application/json, text/event-stream" \
  -d '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"test","version":"1.0"}}}'

# HTTP mode, modern era (MCP 2026-07-28, stateless)
printf 'header = "Authorization: Bearer %s"\n' "$(cat ~/Library/Application\ Support/iMessage\ Max/token)" |
curl -K - -X POST http://localhost:47821 \
  -H "Content-Type: application/json" \
  -H "Accept: application/json, text/event-stream" \
  -H "MCP-Protocol-Version: 2026-07-28" \
  -H "Mcp-Method: server/discover" \
  -d '{"jsonrpc":"2.0","id":1,"method":"server/discover","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{},"io.modelcontextprotocol/clientInfo":{"name":"test","version":"1.0"}}}}'
```

## Architecture

Swift (tools-version 6.3; builds with the 6.4 toolchain), the modelcontextprotocol/swift-sdk (pinned in `swift/Package.resolved`), Hummingbird 2.x for `--http`, the raw SQLite3 C API against `~/Library/Messages/chat.db`, CNContactStore, Core Image, and AppleScript/JXA for sending.

### Where things live

- `contract/` holds the wire types shared with the companion app: diagnose and setup types, capability keys, status words, defaults (host, port, launchd label), CLI flags and the protocol version. Edit a wire word here, not in either app.
- `macos/` is the companion menu bar app.
- `swift/Sources/iMessageMax/Server/Version.swift` is the source of truth for the version and the server instructions.
- `swift/Sources/iMessageMax/Database/` holds each chat.db rule once: `SQLFragments` for the SQL rules, `ChatScope` for which chats are hidden, `ChatLookup` for resolving a chat id. Reuse them instead of writing the rule again in a tool.
- `swift/Sources/iMessageMax/Tools/` has one file per MCP tool.
- `swift/Sources/iMessageMax/Chats/ChatPage.swift` builds the chat summaries that several tools return.
- `swift/Sources/iMessageMax/ToolSupport/` holds what a tool definition is made of: `ToolDefinition` (name, schemas, concurrency gate, handler), the argument and schema helpers, and `ToolFailure`.
- Folders import in one direction: Models and Utilities, Database and Contacts, Messages, Chats, ToolSupport, Enrichment, Setup, Send, Tools, Server. A tool may read the state of the server it runs in (`diagnose`, `wait_for_messages`). Nothing else imports upward.
- `docs/headless.md`, `docs/fleet.md` and `docs/uninstall.md` are the operator guides: running on a headless Mac, MDM deployment, and removal. Update them when a change touches the desktop-login requirement, permissions, the bundle id or signing, the helper label or port, install and update steps, or the files in `~/Library/Application Support/iMessage Max/`.

### Protocol support (dual-era)

The server serves two MCP protocol eras concurrently on both transports
(stdio and HTTP), selected per request:

- Modern era (MCP 2026-07-28, stateless). `ModernDispatcher`
  (`ModernProtocol.swift`) answers requests that carry the reserved
  `_meta` key `io.modelcontextprotocol/protocolVersion`, plus
  `server/discover`, the modern probe method. This era has no initialize
  and no sessions. The pinned Swift SDK 1.0.0 drives the legacy lane.
  Keep the modern dispatcher until a replacement passes both wire contracts
  and release shutdown checks.
- Legacy era (dated revisions through 2025-11-25, session-based).
  `initialize` and session traffic pass to the SDK `Server` unchanged,
  except `tools/call`: `ToolCallDispatch.legacyReply` answers it on both
  transports.
  Plug (HTTP, `protocol = "legacy"`), the mcpb stdio bundle and Codex
  all use this lane. Do not remove it without verified proof that every
  real client has migrated.

Only the request body selects the era (`JSONRPCMessage.era`, the one
rule both transports use). Real legacy clients (plug) send
`Mcp-Method` and `MCP-Protocol-Version` headers on legacy session
traffic, so header presence must never route a request to the modern
lane. The regression test for this is
`testLegacyRequestWithModernHeadersStaysOnLegacyLane`.

Every request except a legacy `tools/call` logs one era line to stderr
(`era=modern|legacy transport=... version=... method=...`). Every
`tools/call`, on any lane, logs one call line when it ends
(`call tool=... lane=legacy-http|legacy-stdio|modern-http|modern-stdio
outcome=ok|tool_error|internal_error|cancelled|unknown_tool|invalid_params ms=...`,
plus `session=` on legacy HTTP, plus `wait_ms`, `sql_ms`, `slowest_sql_ms`
and `queries` from one second up). Neither carries arguments or
credentials. Every stderr line starts with an ISO 8601 UTC timestamp,
and startup logs a `Started version=... pid=... transport=...` line.

These features are not implemented, by design (rationale in
`plans/018-mcp-2026-07-28-dual-era.md`): prompts, resources, completion,
logging capability, subscriptions/listen, MRTR (input-required results),
requestState, Tasks, MCP Apps, OAuth (loopback-only posture), and
`x-mcp-header` tool annotations.

Run `scripts/check-conformance.sh` from the repo root. It installs the pinned
0.2.0 runner in a temporary directory and tests both dated revisions on
a disposable loopback listener with a synthetic tool and fixture credential.
Review the individual exceptions in `docs/conformance-2025-11-25.yml`
and `docs/conformance-2026-07-28.yml`. Never target the installed service.

To roll back the modern lane, route every message to the legacy lane in
`HTTPTransport.handlePost` and `DualEraStdio.start`, and drop
`ModernProtocol.swift`. The lane is additive, but it is no longer a few
self-contained files. The shared JSON-RPC and startup code stays.

## Critical implementation details

### No Task.sleep in the service runtime

Sleeping Swift tasks abort intermittently inside the launchd-run service
(`swift_task_dealloc` / "freed pointer was not the last allocation").
Use Dispatch timers instead. Use `AsyncTimeout.sleep` in tool code, or
the cancellable `DispatchSourceTimer` pattern in
`DispatchDeadline.arm`. Do not use `asyncAfter` for a timer that
can be cancelled. A cancelled asyncAfter work item stays enqueued until
its deadline, and under load it retains each request's timeout timer. `Task.sleep` crashed production on
2026-06-11 in the send-confirmation timeout path. Do not reintroduce it.
The rule covers library code you configure into a sleep too. ServiceGroup's
`maximumGracefulShutdownDuration` made every release-build SIGTERM abort
(#27), so the drain is bounded with Dispatch timers.
`LaunchdSafetyTests` enforces this rule, and `SignalShutdownTests` checks
that a spawned server exits plainly on SIGTERM, with 0 or the Keep running
code as the setting says, and with 0 on SIGUSR1.

### Send contract (no confirmation gate)

The `send` tool is agent-native (plan 017):

- A supplied `idempotency_key` reserves one UUID before resolution on the shared helper. All clients share the namespace. Never replay a send on a duplicate or storage failure. See the [SDK and events report](docs/maintainers/2026-12-19-sdk-and-events.md).
- An exact destination sends immediately, then verifies against chat.db.
  The result is `confirmed`, `uncertain`, `mismatch`, `failed_delivery`,
  `partial_failure`, or `sent`.
- An ambiguous destination returns status `ambiguous` and sends nothing:
  a name that matches more than one number or email in Contacts, even two
  of one contact. Invalid input returns status `failed` and sends nothing.
- A phone number, an email, or a name with exactly one Contacts handle is
  exact even when chat.db has no handle row for it, except that a name must
  then be the contact's full name (`SendResolver.isFullName`): a prefix
  returns `ambiguous` (`partialNameNewHandle`), because "Sam" must not start
  a first conversation with a Samira. The send starts the
  conversation through the participant and its `message` names the handle
  (`ResolvedSendTarget.handleIsNew`).
- The `confirm` parameter is deprecated and has no effect. The server
  accepts it for compatibility and ignores it.
- `participants` with `start_new_group: true` starts a group no chat holds
  yet. `LiveGroupStarter` starts a second, hidden copy of Messages
  (`PrivateMessages`) and drives its window (`HiddenMessagesWindow`) on a
  desktop that is not showing, through private SkyLight calls that
  `WindowServer` looks up at run time. `GroupStart` holds the order of steps:
  Return comes once, and only after the people and the text read back exactly,
  twice, and a typed letter arrived. Any earlier stop is `not_started`. Never
  loosen a check there, never drive the user's own Messages, never activate the
  copy, never unhide it before it is assigned to the other desktop or a second
  time, and stop unless its window opens in the corner of that desktop. The
  copy is known by its `-iMessageMaxPrivateCopy <server pid>` argument; never
  signal a Messages without it. It quits once chat.db has the message. No
  AppleScript runs beside it (`ScriptGate.withoutScripts`), because a script
  names Messages by bundle id and could reach the copy. The copy shares the
  user's settings and saves its corner as their window position, so
  `SavedPosition` keeps theirs in a file until no copy runs, then puts it back.
  See `docs/solutions/architecture-patterns/starting-a-new-group-chat-in-the-background.md`.
- File transfers keep the bounded Messages.app observation states
  (`pending_confirmation` while a transfer hasn't completed).
- Before its first script a send checks Automation without asking
  (`MessagesAccess.prepareForSend`). Denied or not determined returns
  status `failed`, `not_started`, `retry_safe=true` with the Automation fix
  for that answer, the one `diagnose` gives (`SetupFix.automation`),
  and nothing reaches Messages. A send never waits on a consent prompt,
  because on a headless Mac nobody can click it. A Messages that does not
  answer the probe within 2 s fails the same way as `messagesAppUnavailable`.
- Send errors are classified by AppleScript error number (-1743
  Automation denied, -1744 never asked, -1728/-1700 missing target, -600/-609 Messages unavailable,
  -43 file), because the message text is localized. English text is only a
  fallback for lines without a known number.
- A final text that fails after the send began (`may_have_completed`:
  timeout, -609 mid-send) is still verified against chat.db. A row means
  `confirmed`; no row means `uncertain` with `may_have_completed` and the
  error. No send error text may invite a blind retry.
- `to:` sends go through the person's existing 1:1 chat (`chat.style` 45,
  any service, the one with the newest message) as `.chat(guid:)`. Only a
  handle with no DM goes through the iMessage participant. Verification
  reads that chat, then the handle's chats: a row in another DM of the same
  handle confirms, a row in a group is `mismatch`.
- File sends track the transfer by id. A send holds a per-name lock
  (`TransferMonitor.nameLocks`) from the id snapshot through dispatch until
  its new transfer id appears, then polls that id alone.
- A text sent after a pending file is still verified. The result stays
  `pending_confirmation` and `text_status` carries the text's result.

The send path deliberately has no interactive human-confirmation popups (MCP
elicitation) and no server-side send gating. Authorization happens in the
user's conversation with the agent and in harness-level tool approval, and a
send tool must return synchronously. Do not reintroduce either without
operator sign-off and proof of a working elicitation round trip for the
current session.

The full status vocabulary that agents read is the `send` tool description in
`Send/SendTool.swift`. `CONCEPTS.md` defines the terms.

### Image handling

Tools return images as MCP's native image content type, not as base64 in JSON text, to keep token counts down. Use the `.plainText`/`.plainImage` helpers defined in `ToolSupport/ToolSchema.swift` (annotations-free wrappers over the SDK's content cases):
```swift
return [
    .plainText(try FormatUtils.encodeJSON(metadata)),
    .plainImage(data: base64String, mimeType: "image/jpeg")
]
```

### Token-efficient response design

- Deduplicate participants (define once, reference by short key)
- Use ISO timestamps for messages, relative for summaries
- Short keys where they are unambiguous (`ts` not `timestamp`)
- Reactions as compact strings: `["❤️ andrew", "😂 nick"]`
- Omit obvious fields (no `is_group: false` on 2-person chats)

## Required macOS permissions

macOS charges the helper's grants to `iMessage Max.app`, so the app is where a user grants them. Every `diagnose` fix for the helper inside the app names a permission in the app by its System Settings name, such as "Open iMessage Max and turn on Full Disk Access.", and never a terminal command. The titles live in `contract/Sources/IMessageMaxContract/SetupStep.swift`, which both the server and the companion read. A bare executable (`--direct`, or a build run outside the app) gets fixes that name the System Settings switch, and no fix names `make`, `swift build` or Terminal.

- Background activity, so launchd runs the helper (the app's Login Items registration)
- Full Disk Access, for ~/Library/Messages/chat.db
- Contacts, for AddressBook resolution. The companion asks in its own process and then restarts the helper, which reads Contacts access only at launch. A helper inside an app that asks for itself is denied with no prompt. A bare executable cannot hold a Contacts grant of its own (see the build section above). A bare `swift build` also omits the embedded Info.plist, and diagnose then reports `missing_usage_description`
- Accessibility, optional, for starting a new group. It is not part of setup (`SetupStep.isOptional`). From macOS 27.3 it is granted per controlled app, so `AccessibilityPermission` asks about Messages by name
- Automation, for Messages.app, sending only. The helper's own request shows a prompt that names the app. The user never has to open Messages. macOS answers an Automation check only while Messages runs, and `tell application "Messages"` would start it with its window, so the helper starts Messages hidden first (`MessagesLauncher`: `NSWorkspace` with `activates` false and `hides` true; no window comes on screen and focus stays put). It does that before the setup request and before every send or transfer-status script (`MessagesAccess`). Diagnose never starts Messages on a poll: while Messages is closed it reports the last definite answer (authorized, denied or not determined), which the helper keeps in `automation-answer` beside the token file (the name is `ServiceDefaults.automationAnswerFileName`). With no answer kept, or a kept answer other than authorized, or after a failed start, it starts Messages hidden to ask again, at most once every 5 minutes (`MessagesAccess.recheckInterval`, on a monotonic clock), so a grant made in System Settings while Messages is closed shows up. A send's own check (never asking) records the live answer, a script that Messages runs records authorized, one refused with -1743 records denied, and one stopped with -1744 records not determined. Only the setup request may prompt. Every probe that does not ask goes through `AutomationPermission.boundedProbe`: one probe thread at a time, 2 s per caller, because `AEDeterminePermissionToAutomateTarget` against a hung Messages never returns; a timeout reports `messages_not_responding`. Every script that tells Messages something runs through `MessagesAccess.scripts` (`MessagesScripts`), which starts Messages hidden, classifies the failure and records what the run showed about Automation, and through `ScriptGate.shared` (4 at a time; a script's 30 s timeout starts when it gets a slot), and blocking Messages work runs on threads of its own (`MessagesAccess.offPool`), not GCD workers, so a burst of sends cannot starve the pipe readers and exit handlers into false timeouts. Tests reach Messages only through the fakes in `MessagesAccessTests` and `makeTestMessagesAccess()`. Diagnose's `imessage_account` comes from `IMessageAccountMonitor` (`Send/IMessageAccount.swift`): a read-only script reads each account's `service type`, `enabled` and `connection status` through `ScriptGate`, one read at a time, 2 s per caller, a definite answer kept 60 s. It runs only when Automation is authorized, and it starts Messages hidden only until it has read the account once, so a diagnose poll never keeps reopening a Messages that someone quit. A participant send picks an iMessage account that is turned on (connected first), then a connected SMS account for a phone number, and otherwise stops before dispatch with its own error number 28100 (`SendError.noSendingAccount`, `not_started`)

## Maintainer notes

For current tradeoffs and "why we did it this way" context, see
`docs/maintainers/2026-04-09-maintainer-notes.md`.

### Knowledge store

- `docs/solutions/` holds solved problems and design lessons with
  searchable YAML frontmatter. Search here before re-investigating an
  error or re-litigating a design decision, such as the send
  confirmation gate.
- `CONCEPTS.md` holds shared domain vocabulary: send statuses, verified
  send, the capability contract.
