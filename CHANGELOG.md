# Changelog

## 2.6.0

Ask who is waiting for a reply, and your assistant can read the end of every recent chat in one request.

- `list_chats` takes `recent_messages`, up to 10, and returns that many of the last messages of each chat, oldest first. `since` still picks the chats, but the messages can be older, so an earlier question is not cut off. Long texts are shortened, reactions and group events do not use up the count, and voice messages show their saved transcript. A page then holds at most 50 chats. Without the parameter nothing changes.
- `list_chats` no longer skips a chat between pages when many messages share the same time.
- The tool descriptions now say what `awaiting_reply` means: someone else sent the newest message. It never meant that they need an answer. In a check of 150 recent chats on one Mac, it marked 110, and at most 9 of those were waiting for one.

## 2.5.0

Find a link by its title, a voice message by what someone said, or a conversation where someone tagged you.

- A match in a link preview includes the original URL from the message when there is one clear link.
- Typo-tolerant search now checks far more history in the same time. On one Mac, three searches that previously stopped early covered the full history in under three seconds each.
- Search finds shared links by saved title or summary and voice messages by saved transcript. The same content is searchable with the phrase filters in `get_messages`, `get_context` and `find_chat`. Results explain hits outside the message body with `matched_in` and an excerpt.
- Link messages include a short `link_title` when available. No link fetching, speech recognition or persistent index is involved in search.
- `search(mentions_me=True)` finds incoming messages that explicitly tag the receiving address. These messages carry `mentions_me: true`.

## 2.4.1

Unread counts are right, and long searches stop on time.

- Unread counts no longer include group events, such as someone joining or a chat being renamed. On one Mac the all-time count went from 1,598 to 91. This covers `get_unread` and `unread_count` in `get_chat_details`.
- `get_unread` reports unread reactions apart, as `unread_reactions`. The badge in Messages can differ from both counts.
- `search` and `find_chat` keep much closer to their 3 second limit when they read across chats. They read history in slices, and a search that runs out of time says how far it got and continues from there with `cursor`. The first slice always finishes, so a slow disk can still pass the limit. Searches for common words are also faster.
- A tool call that takes a second or more logs how long it waited for its turn, how long the database took and how many queries it ran. The log still never holds arguments.

## 2.4.0

Assistants now credit reactions to the right person, count replies correctly, and can tell you when a message was delivered or read and which photo someone reacted to.

- Reactions you sent now show as yours even when Messages stored the recipient’s handle. Removing a reaction affects only the matching message part. Reply counts exclude reactions and group events.
- `include_receipts` adds available delivery and read information for outgoing direct iMessages to history, context and flat search.
- `get_changes` reports new read receipts and group events. Reactions identify the sender and target part when available and can point to older messages in the same chat.
- When someone reacts or replies to one photo of several, assistants can tell which one. Messages carry `attachment_reactions` and `reply_to_attachment`, and `get_changes` carries `target_attachment`. Each is left out when the file is not certain.
- Messages carry `effect`, such as `invisible_ink` or `slam`, and `subject`.

## 2.3.0

Assistants can send to a group by naming its people, and start a new group chat without anything appearing on your screen.

- `send` takes `participants`, the people in an existing group chat, and sends to the group that holds exactly them. When several groups have the same people, or a name fits several contacts, it sends nothing and lists the choices, each group with its name, people and last message.
- `send` can start a new group chat. Pass `participants` with `start_new_group: true` and a text. iMessage Max fills in the message in a second, hidden copy of Messages and then quits it, so nothing appears on screen, focus stays put and your own Messages does not change. The copy's icon is in the Dock for a few seconds. It presses Return only after Messages shows exactly those people and that text, then checks chat.db. It needs the new, optional Accessibility permission, and a Mac with at least two desktops. `diagnose` reports `start_group` and `perm_accessibility`. This relies on macOS internals and was tried on macOS 27.3 with one display. When a step does not check out, it sends nothing and says why.
- Reads no longer stall for seconds while the Mac is busy. The helper ran at the default priority for background daemons, so a chat list could wait 10 s or more for a turn on the processor. It now runs at interactive priority (`ProcessType`).
- Two `diagnose` calls at the same moment no longer crash the helper. macOS's sleep-settings call is not safe to run twice at once, so the helper now runs it one at a time. launchd restarted the helper after such a crash, but any call in progress failed.

## 2.2.0

Assistants can wait for a reply, look up any contact, see what changed in a chat, start a new conversation, and read PDFs, documents, videos and voice messages.

Two changes can affect existing calls. A bare `m` in a relative time is refused: write `min` or `mo`. An unknown filter, choice or cursor is an error instead of being ignored.

### Tools

- `get_changes` compares recent messages in one chat to a previous snapshot. It reports edits, unsends, reactions and delivery changes without returning message bodies. Check `gap` before relying on the result. The window covers the newest 256 rows.
- The shared helper accepts an optional `idempotency_key` on `send`. Reusing a UUID blocks another dispatch for at least 24 hours, including after uncertain outcomes. Check history before trying again.
- Overlapping requests for the same image, document or video can share one render. History and search reuse database readers and limit simultaneous work.
- New `wait_for_messages` tool. An agent can wait for a reply ("tell me when Sam replies") in one call instead of polling `get_messages_since` in a loop. It blocks until a new message that matches `chat_id`, `from_person` or `include_from_me` arrives (by default only messages from other people count), or until `timeout` passes (default 30 s, at most 50 s, under Codex's 60 s tool timeout). It returns the `get_messages_since` response plus `status` (`messages`, `timeout` or `stopping`), and its `next_rowid` is a cursor that misses nothing between calls. Reactions and late-synced history do not end a wait. A wait ends at once when the client cancels it and when the helper stops or restarts for an update, so it never holds up a restart. At most 32 calls wait at a time. It works on stdio and HTTP, on both protocol eras.
- `diagnose` now points at `wait_for_messages` for connections that receive no new-message notifications.
- New `find_contact` tool. It looks up a name, phone number or email in Contacts, including people you have never messaged, and returns each contact's numbers and emails. A handle with a 1:1 chat carries its `chat_id` and `last_contact`, so one call answers both "what is Sam's number" and "which chat do I text". It reads the in-memory copy of Contacts the server already keeps, so a large address book stays fast: a 20,000-contact lookup in the tests makes one chat.db query.
- `send` can start a conversation. A phone number or email Messages has never seen is now an exact destination, and so is the full name of a contact with exactly one number or email in Contacts. A partial name ("Sam" for Samira Khan) still returns `ambiguous` when Messages has never seen that contact, so a prefix never starts a first conversation with the wrong person. Before, the number or email failed with "No conversation found", and the name returned `ambiguous`. The response says "Messages had no conversation with <handle> before this send." A name that matches more than one handle, even two of one contact, is still `ambiguous` and sends nothing. Since 2.1.0 a number saved without a country code is read in the Mac's region, and one that cannot be read that way is left out, so the +1 misread that made 2.1.0 refuse these names can no longer happen.
- A message the sender unsent now shows as `unsent: true` with no `text` in `get_messages`, `get_messages_since`, `search`, `get_context` and `get_unread`. Before, it showed as a blank message, usually with `edited: true`. The server reads the unsent parts that Messages lists in `message.message_summary_info` (`rp`), and `message.date_retracted`. A message whose text stayed after one part was unsent keeps its text and `edited: true`. Edits are shown as before. `diagnose` lists the two columns under `database.features`.
- `get_attachment` reads PDFs and documents. It returns their text after the metadata block, at most `max_chars` characters at a time (default 10,000), with `chars`, `pages` for a PDF, and `next_offset` while text remains; pass it back as `offset` to read on. It reads PDFs, plain text of any kind, RTF, Word and OpenDocument text, with no new permission. A scanned PDF with no text layer comes back as images of its first 3 pages. Before, every non-image attachment returned `unsupported_type`.
- Relative times take `min` for minutes and `mo` for months, as in `since="30min"` or `since="3mo"`. A bare `m` used to mean months, while previews write minutes as `5m ago`, so `since="30m"` silently reached back 30 months. It is now refused with an error that names both spellings. Any `since` or `before` that does not parse is an error too, where before the filter was dropped and the tool answered unfiltered.
- `get_attachment` shows videos. It returns up to 4 still frames spread across the clip, each half the variant's size on its long side, so a video costs about as much as one image, with `duration_s` and `frame_times_s` in the metadata. A portrait phone video comes back upright. Before, a video returned `unsupported_type`.
- `get_attachment` returns what a voice message or other audio says. For a voice message it returns the transcript Messages already stored in the message (`transcript_source: "messages"`). Other audio is transcribed on the Mac with `SpeechTranscriber` on macOS 26 or later (`transcript_source: "on_device"`, with `locale`). Neither needs a new permission: the on-device path does not use the Speech Recognition grant. The metadata gives `duration_s`, and `transcript_unavailable` with the reason when there is no transcript. On-device transcription stops after 45 s and says so, so a stuck transcription never holds the call or an update. Before, audio returned `unsupported_type`.
- `get_messages` with `contains` or `unanswered`, and `find_chat` with `contains_recent`, read on past rows that do not match, for up to 3 seconds. Before, they checked one batch and could miss an older match. `find_chat` reports a true `more`, and `partial` with `searched_to` when time ran out. It returns `filtered_hidden_incomplete` when it could not finish counting hidden chats.
- An unknown `sort`, `format`, `has` or `type` is a `validation_error`, and a cursor the tool did not make is `invalid_cursor`. Before, the filter was dropped or the first page came back again. `get_messages` also takes `has: "videos"`.
- Paging newest first reaches messages with no date, which come last.
- A page that holds every match says `more: false` in `search` and `get_messages`. Before, a full page always said `more: true`.
- `list_attachments` with `sort: "largest_first"` says `more: true` when `limit` cut it off, and refuses a cursor, which it used to ignore.
- `from_person` with a name, number or email returns only what that person sent, as documented. Before, `search`, `get_messages` and `list_attachments` could include your own messages to them.
- `has: "link"` also finds a URL in a message whose text Messages keeps only in its rich-text body.
- `get_messages` with `session` spends its 10 images on that session only.
- `filtered_hidden` in `search` no longer counts a chat whose only match was unsent.
- `filtered_hidden` in `list_chats` counts only the chats the page's own filters would list.
- Search excerpts are cut around the word that matched, also for fuzzy and multi-word queries.
- `get_messages_since` marks late-synced history the same with and without a chat or sender filter, and through a sync of any length. Before, old messages past the first 64 of a run could pass as new, also in notifications.
- An unsent last message previews as `[Unsent]`. `get_changes` calls a message that kept some text edited, not unsent.
- Names with a hyphen, emails in any case, national numbers of 9 digits and numbers with an extension now resolve the same way in every tool. Text that holds two numbers is refused.
- `send` tells a Mac that was never asked about Automation how to be asked, instead of naming a switch that does not exist yet.

### Server

- Updated to Swift MCP SDK 1.0.0. Session-based and stateless clients can still share the same helper. CI checks the 2025-11-25 and 2026-07-28 protocols against separate baselines.
- Every request sent before a stdio client closes stdin is answered. Before, `echo '<request>' | imessage-max` got no reply to anything but a tool call.
- On stdio, a stateless request that reuses the id of a running one is refused, and a cancelled one gets no reply, as the protocol asks.
- A send starts Messages hidden again if it quit just before the message goes out, so its window never shows.
- A call that is running when a stdio client closes stdin finishes and is answered on both protocol eras, within 60 s. Calls over the socket get the same 15 s to finish as HTTP calls when the helper stops.
- A client that disconnects while its event stream opens no longer keeps its session.
- Every `tools/call` logs one line, malformed ones included (`outcome=invalid_params`).
- The companion keeps an action's error on screen until it is resolved or the next action starts. The minute check used to clear it.
- After Move to Applications, the old copy of the app quits.

## 2.1.0

iMessage Max now runs unattended on a headless Mac. It never shows Messages, keeps running after a quit, takes updates without anyone opening the app, reconnects Codex and Claude Desktop after a restart, and says plainly in `diagnose` what works and what does not, including a signed-out iMessage account. Send results tell the truth: a send that may have gone out is checked against chat.db before the tool answers. New guides cover headless Macs ([docs/headless.md](docs/headless.md)), MDM deployment ([docs/fleet.md](docs/fleet.md)) and removal ([docs/uninstall.md](docs/uninstall.md)). Updating from 2.0.0 registers the helper again once, so macOS may show its "background item added" notice; permissions are unaffected.

### Service

- New **Keep running** setting on the iMessage Max page of Settings, on by default. While it is on, the helper starts again after a plain quit from Activity Monitor or `kill`, not only after a crash. Turn it off and a quit leaves the helper stopped. The change applies at once, with no restart. Stop iMessage Max… keeps the helper stopped either way, until you start it again or log in again. The setting is the `stay-stopped` file in `~/Library/Application Support/iMessage Max/`.
- An update that changes the helper's launchd plist now takes effect. macOS keeps a registered helper on the plist it first loaded, so the app records the plist it registered (`registered-agent.sha256` in `~/Library/Application Support/iMessage Max/`) and, when the bundled plist differs, registers the helper again on launch or on `--register-helper`. A Mac updating from 2.0.0 has no record yet and registers again once, which loads the new Keep running behaviour. macOS may show its "background item added" notice that one time. Permissions are unaffected.
- An update takes effect without anyone opening the app, which matters on a headless Mac. The helper reads its own executable every 5 s. When an update replaces it (`brew upgrade`, a DMG copy, `make install`) and the new file is complete, the helper waits until no tool call is running, at most 2 minutes, then drains as on SIGTERM and exits 75, so launchd starts the new binary. It does this even with Keep running off, because Keep running is about quits, not updates. Before, the old binary ran until the companion was next opened or the user logged in again. The log shows `Executable replaced on disk`, then `Update installed; stopping so launchd starts the new binary`.
- When an update also changed the launchd plist, the new helper logs a warning at start naming the app and `open "<app>" --args --register-helper`. Only the app can load a new plist, so the helper does not register itself.
- The companion checks for an outdated helper every minute, not only when it opens, whether or not the helper answers. A changed plist is registered again at once. A helper on an old binary gets 3 minutes to restart itself before the companion restarts it. It tries at most once every 10 minutes.
- `make install` waits, up to 45 s, for launchd to run the helper as a new pid before it verifies, so the check no longer passes against the old helper or probes while no helper runs.
- `make install` fails, with the reason, when no new helper starts within 45 s, instead of verifying against the old one. It opens the app with `open -n`, because a plain `open` right after the old companion is killed can go to the copy that is still quitting and launch nothing, and it opens it once more if no companion appears within 10 s.
- Log lines written while the log rotates are no longer lost. Swapping the log file under stderr left it briefly invalid, and a write in that moment was dropped; writes and the swap now share a lock.
- A stdio session's last replies are no longer cut off when the bridge reads them slowly. When a session ended, the helper gave its remaining output 2 s in total and then closed the socket, so a large reply or a busy Mac could lose the end of a reply. The 2 s now restart whenever the bridge reads more, up to 30 s.
- iMessage Max works without you ever opening Messages. When the helper needs Messages, to check or ask for Automation and before a send, it starts Messages hidden: no Messages window comes on screen and focus stays where it was. A send no longer brings Messages up.
- `diagnose` no longer reports Automation as `unverified` with detail `messages_not_running` whenever Messages is closed. It reports the last answer macOS gave, which the helper keeps in `automation-answer` beside its token, and with none it starts Messages hidden once to get one. A send that Messages refuses for lack of Automation (-1743) updates the kept answer to denied.
- A send no longer waits 30 s on an Automation prompt nobody can see. Before its first script it asks macOS without prompting, and when Automation is denied or was never granted it returns `failed`, `not_started`, `retry_safe=true` with the fix at once, and keeps the answer. Previously a first send on a headless Mac timed out and reported `may_have_completed`, `retry_safe=false`, though nothing was sent.
- `diagnose` reports Automation `not_determined` as `permission-gated` with a fix ("Open iMessage Max and turn on Automation."), not `unverified`. A kept answer other than authorized, or a failed start of Messages, is checked again at most every 5 minutes, so a grant made in System Settings while Messages is closed shows up without restarting the helper.
- A Messages that is running but hung no longer hangs `diagnose` and every send. The Automation probe is bounded to 2 s with one probe in flight. `diagnose` then reports Automation `unverified` with detail `messages_not_responding` (a new `PermissionStatus` word), and a send fails at once as not started.
- osascript runs go through a gate of 4 at a time, and each run waits for its exit through a termination handler instead of a parked thread. A burst of sends no longer exhausts threads and reports finished scripts as timeouts.
- A file send's transfer-status polls start Messages hidden first, so a Messages that quit mid-transfer does not come back with its window.
- Send errors are classified by AppleScript error number, not English text, so they read the same on every language and region. "Operation not permitted" is no longer taken for an Automation refusal.
- `diagnose` reports `ready` whenever chat.db is readable. A Mac with Contacts left off is no longer `needs_setup`; `perm_contacts` and the send capabilities report Contacts and Automation.
- SIGUSR1 stops the helper for good: it drains as on SIGTERM, then exits 0 whatever Keep running says, so launchd leaves it down. The cask's `uninstall` now sends USR1 instead of TERM, because with Keep running on a SIGTERM exits 75 and launchd would relaunch the helper from the app `brew uninstall --cask` just deleted.
- A log write that fails, on a full disk, an I/O error or a closed stderr, no longer aborts the helper. The line is dropped, where before the helper crashed and launchd relaunched it into the same failure every 10 s.
- The stdio bridge that Codex, Claude Desktop and the `.mcpb` extension launch survives a helper restart (update, crash or Keep running relaunch). Before, every restart ended the session for good, and a client on a headless Mac stayed broken until someone reconnected it. The bridge now reconnects, replays the client's `initialize` and `notifications/initialized` for a legacy session, and sends on what the client wrote meanwhile (up to 64 messages). A request that was running when the helper went away gets a -32000 error that says to retry it, and to check the chat before retrying a send. The bridge waits up to 15 s for the helper, at start and after a drop, up from 3 s, which was shorter than launchd's 10 s relaunch throttle. When it gives up (exit 75) and this user is not logged in to the Mac's desktop, the error says that a desktop login is needed, where before it said to open iMessage Max, which cannot work over SSH.
- New **Keep this Mac awake** setting on the iMessage Max page of Settings, under Keep running, off by default. While it is on, the helper holds a `PreventUserIdleSystemSleep` power assertion, so a headless Mac does not sleep while idle and stop answering; the display can still sleep. The setting is the `keep-awake` file in `~/Library/Application Support/iMessage Max/`. The helper checks for it every 5 seconds, so a change needs no restart.
- A NUL character (U+0000) in `send` text, a file path or a recipient no longer crashes the helper. `send` returns `failed` with disposition `not_started` and says why, and nothing is sent.
- When another process holds port 47821, such as iMessage Max for another user on the same Mac, the helper no longer exits every 10 s and takes the stdio socket down with it. It logs one line naming the port, keeps serving Codex, Claude Desktop and other stdio clients over its socket, and binds the port once it frees, retrying from 1 s up to every 30 s. `diagnose` reports `http.state` `port_in_use` with a fix. The `Started` log line now comes after the bind, with `http=port_in_use` while the port is taken.
- The helper's launchd plist sets `ExitTimeOut` to 20 s. launchd's 5 s default could SIGKILL a helper still draining a send on SIGTERM, and relaunch it even with Keep running off. The plist changed, so an update registers the helper again once.
- A token file in `~/Library/Application Support/iMessage Max/` that other users can read (for example mode 644 after a restore) is set to 600 with a warning in the log, instead of stopping the helper at every launch. A `--token-file` with such a mode still stops the server.
- A helper that cannot start logs one `Startup failed: <reason>` line before it exits.
- The helper checks its socket file every 30 s and listens again when the file was deleted, or when another helper held it at launch and has since gone. Open stdio sessions keep working.
- HTTP session idle time is measured on the uptime clock, which a clock change cannot move and which stops while the Mac sleeps. Before, it used the wall clock, so an hour's sleep or a clock change expired every session and made each client start again, and a clock set back kept dead sessions. Time asleep does not count, because the clients on the same Mac slept too.
- At the cap of 512 HTTP sessions, a new client gets a session and the least recently active one is closed, with one log line naming it. Its client gets 404 and starts a new session, as MCP clients do. Before, every new client got 503 until some session had been idle 5 minutes, and nothing was logged. Sessions idle over 5 minutes are still closed first, with a log line.
- The log file (`~/Library/Logs/iMessage Max/imessage-max.log`) is checked every minute and moves to `imessage-max.log.1` once it passes 10 MB, as it did only at startup before, so a helper that runs for months no longer grows it without bound. A log someone deleted or moved is opened again at the next check.

### Docs

- New operator guides. [docs/headless.md](docs/headless.md) covers running on a headless Mac: why a desktop login is required, automatic login and FileVault, never logging out, power settings, one-time grants over Screen Sharing, updates, health checks over SSH and troubleshooting by symptom. [docs/fleet.md](docs/fleet.md) covers MDM deployment, with a sample profile that grants Full Disk Access, Contacts and Automation for Messages to `com.cyberpapiii.imessage-max.menubar` and allows its helper through Managed Login Items for team HJF7LN64XX; it is untested end to end. [docs/uninstall.md](docs/uninstall.md) covers removal for DMG and cask installs, including `--unregister-helper`, `tccutil reset` and the cask's zap. README and AGENTS.md link them.

### Companion app

- A helper that stops at every launch shows "iMessage Max can't start" with the reason from its log, such as an unusable folder, instead of Stopped. Stop still works.
- Another user's iMessage Max on the same port shows as a port conflict that says Plug can't connect while Codex and Claude Desktop still can, instead of "access key refused" and a restart that could not help.

- The menu bar bubble opens a plain macOS menu in place of the popover panel. Its header shows Max's face and one status word: Running, Needs attention, Stopped or Setting up. One more line names the next thing to do, such as Turn on Full Disk Access, and opens Settings on the page that fixes it. Below that are Connections (such as "Connections: Plug", or None), Settings… (⌘,) and Quit iMessage Max (⌘Q). Quitting still leaves the helper running.
- Setup, permissions, connections and help moved to a Settings window with a sidebar, back and forward buttons, and grouped forms built from stock controls, so macOS 26 draws its own Liquid Glass. The sidebar's first row, with the face and the status word, is the iMessage Max page itself, as the account row is in System Settings. Below it are Permissions, Connections, and About & Help. Buttons and switches use the system accent colour. Opening the app shows the window on Permissions.
- The switch that started and stopped the helper is now a Stop iMessage Max… button on the iMessage Max page, which asks first, and a Start iMessage Max button when it is stopped.
- Permissions lists Background activity, Full Disk Access, Contacts and Automation by their System Settings names, each with what it is for and its status: On or Off, Allowed or Not allowed, and Some contacts for limited Contacts access. The first missing permission shows its explanation and buttons in its row. Coming back to the window from System Settings checks again.
- The Automation row no longer asks you to open Messages ("Open Messages and Check"). It shows its status with Allow Messages Access or Open Automation Settings, and Check Again; the helper starts Messages hidden by itself.
- The Automation row keeps Allow Messages Access while macOS has never asked, now that the helper reports that state as `permission-gated`. Open Automation Settings appears only after a denial.
- Connecting an assistant is a section under Permissions once every permission is on and no assistant is connected. It leaves for good once one connects, an assistant calls a tool, or you choose Not Now.
- The Try it step and its sample prompt are gone. The first time an assistant uses iMessage Max, the menu header and the iMessage Max page say so, in place of a notice that covered the panel's content.
- The custom-painted cards, buttons, switch and glyphs are gone in favour of SF Symbols and system controls. Copy buttons say Copied on the button, and VoiceOver reads out the result of an action.
- The design harness shows the Settings window with `--design-window --design-open <general|permissions|connections|about>` and draws the status menu with `--design-menu`. Captures of every page and of the menu in each status are in `docs/design/settings/`.

### Server

- Phone numbers saved without a country code are read in the Mac's region. +1 is assumed only in the US, Canada and the rest of the North American Numbering Plan. Elsewhere a leading 00 (or the region's international prefix, such as 0011 in Australia) becomes +, a `(0)` trunk digit is dropped, and a national trunk 0 is replaced by the region's calling code, so "07911 123456" on a UK Mac is +447911123456. Extensions (`x12`, `ext. 12`) are ignored. Contact names now show for numbers saved this way outside the US, and a number that cannot be read without guessing is left unread instead of being taken as a US number.
- `send` by contact name no longer sends to a number or email that has no conversation in Messages. It returns `ambiguous` with that contact as the one candidate and sends nothing. Before, a contact's number saved without a country code was read as a US number, and a send by name could go at once to a stranger's +1 number.
- Contacts that have only a company name or a nickname are loaded. A contact's display name is the given and family name, else the nickname, else the company.
- A text send that times out or loses Messages (-609) after the send began is now checked against chat.db. When the message is there the result is `confirmed`; when it is not, `uncertain` with `disposition: "may_have_completed"`, `retry_safe: false` and the error, where before it was `failed` and agents resent a message that had gone out. No send error says "Try again" any more, and a failed result after the send began says the message may have been sent.
- `send` with `to` goes through the person's existing 1:1 chat, whatever its service, choosing the one with the newest message. Before, it always sent over iMessage to the participant, so a person reached by SMS or RCS got a new iMessage thread (or nothing), and the check of the old chat reported a false `mismatch`. Only a person with no 1:1 chat is sent to over iMessage. A group that everyone else left is no longer taken for the DM, and a message that lands in the person's other DM confirms instead of reporting `mismatch`.
- Two file sends with the same file name at once no longer read each other's transfer status. Each send now follows its own transfer by id.
- A text sent with a file is verified even when the file transfer is still pending. The result stays `pending_confirmation`, with a new `text_status` field (`confirmed` or `uncertain`) and `verified_message_guid` when the text was found.
- `diagnose` checks the iMessage account. Messages runs hidden, so on a headless Mac nobody saw it sign out, and `diagnose` still said sends were `supported` while they ended `uncertain` or `failed` with no cause. A new `imessage_account` capability reads each Messages account's `service type`, `enabled` and `connection status` (read-only AppleScript, bounded to 2 s, kept 60 s) and reports `supported` with detail `signed_in`, or `degraded` with detail `signed_out`, `disabled`, `no_account`, `connecting` or `sms_only` and a sign-in fix. When the account is signed out, turned off or missing, the send capabilities are `degraded` with the same fix. A Mac with no iMessage account but SMS through its iPhone reports `sms_only` and keeps sends `supported`. The check runs only with Automation granted, and starts Messages hidden only until it has read the account once, so a diagnose poll does not keep reopening a Messages that someone quit.
- `send` with `to` to a person with no chat yet goes through an iMessage account that is turned on (connected first), not the first iMessage account whatever its state. With none turned on, a phone number goes out over a connected SMS account; with no account that fits, the send returns `failed`, `not_started`, `retry_safe: true` and says to sign in to iMessage, where before it reported the recipient as not found. An `uncertain` or `failed_delivery` result names the account state when the account is not signed in.
- A `failed_delivery` text sent after files reports `retry_safe: false` and says to resend only the text, since retrying the whole call would send the files again. A `partial_failure` whose failed payload may have gone out says to check before retrying it.
- `diagnose` fixes for the helper inside the app name the permission by its System Settings name, such as "Open iMessage Max and turn on Full Disk Access." `assistant_calls` is unchanged.
- `diagnose` reports `live_inbox` for the connection that asks. Only a legacy HTTP session receives `notifications/imessage/new_messages`, so only there is it `supported` (detail `session_sse`). On stdio and the stateless 2026-07-28 lane it is `unsupported` with detail `poll_only` (or `watcher_not_running`) and a note to poll `get_messages_since`. Before, every lane was told `supported` while the watcher ran, though only legacy HTTP sessions ever got a notification.
- `diagnose` reports `attachments_offloaded` as `degraded`, not `supported`, and no longer tells agents to retry `get_attachment`. iMessage Max cannot download a file Messages keeps only in iCloud. `get_attachment` says so ("Do not retry") and adds `download_started` (false, or true when an iCloud download really started).
- `diagnose` has a new `power` object: `status` (`stays_awake`, `idle_sleep` or `unknown`), `sleep_minutes` for the current power source, `sleep_disabled`, `keep_awake`, `assertion_held`, and a `fix` when the Mac sleeps while idle.
- `get_messages_since` marks late-synced history with `late: true`: a message dated more than an hour before the newest of the rows already in chat.db before it, as Messages in iCloud produces on a newly set-up Mac. Messages that arrive after a sleep are not marked. A new optional `max_age` (seconds) skips older messages; they still advance `next_rowid` and are counted in `skipped_old`. `notifications/imessage/new_messages` carries `late: true` when every new row is late. Calls without `max_age` return the same fields as before, plus `late` where it applies.
- `diagnose` from the HTTP helper, on any lane, has an `http` field: `port`, `state` (`starting`, `listening` or `port_in_use`) and, while the port is taken, a `fix`. A `--direct` stdio server leaves it out.
- Contacts reload in the background. Every 30 s, and when Contacts change, the helper used to read every contact while holding all name lookups, so each request waited for the read (about 0.5 s with 1,700 contacts). Requests now use the last names read until the new read is done. Only the very first read, with no names yet, is waited for, and revoked Contacts access still clears the names at once.
- Messages of 32 KB or more show their text. The length of such a message's text in attributedBody is a 4-byte number, and it was read as 3 bytes, so the text came back empty or shifted by one byte.
- `search` keeps reading past its first 500 messages within 3 s, so a fuzzy search, or an any-word search of more than 8 words, finds a match further back in one call. Before, it checked only the newest 500 messages and answered `total: 0`. When the 3 s run out first, the answer has `partial: true` and `searched_to`, the time of the last message it checked, with `more: true` and a cursor that carries on from there.
- `search`, `get_messages` with `contains`, `get_context` and `find_chat` match text stored only in attributedBody in any letter case: "iphone" now finds "iPhone". Before, only the all-lower, Capitalized and ALL-CAPS forms matched. The new check is also faster (0.21 s against 0.34 s over 500,000 messages).
- Paging with a cursor no longer sorts every older message for each page. `search`, `get_messages` and the other tools that take a cursor walk the date index from the cursor: 2 ms a page against 0.9 s over 500,000 messages.

## 2.0.0

iMessage Max is now a Mac app. Someone who never opens Terminal can install it, grant its permissions, connect an assistant and try it, all from one panel. It installs from a notarized DMG or with `brew install --cask cyberpapiii/tap/imessage-max`, and the Homebrew formula is retired.

### Install

- Every build is signed with Developer ID and hardened runtime. The release is `iMessage-Max-<version>.dmg`, holding `iMessage Max.app`, with the app and the DMG notarized and stapled.
- The server runs as a helper inside the app (`Contents/MacOS/imessage-max`), registered with `SMAppService` under the label `com.cyberpapiii.imessage-max.helper`. It starts at login and restarts after a crash. macOS charges its Full Disk Access, Contacts and Automation to the app, so each Privacy list shows one "iMessage Max", and the grants survive updates.
- The cask `imessage-max` in `cyberpapiii/tap` installs the same DMG on Apple silicon with macOS 15 or later, and links `imessage-max` into Homebrew's `bin`. `brew upgrade --cask` leaves the helper running for the companion to restart on the new binary. `brew uninstall --cask` stops the helper and removes the app. `--zap` also removes the launchd job, token, socket, logs and preferences.
- Releases no longer ship `imessage-max-macos.tar.gz`, and the formula `cyberpapiii/tap/imessage-max` is disabled with a message that points at the cask.
- A Claude Desktop extension, `iMessage-Max-<version>.mcpb`, ships with each release. It runs the stdio bridge, so Claude Desktop needs no permissions of its own.
- `make install` builds the app, installs it over the released copy in `/Applications` or else in `~/Applications`, and registers the helper. `make install-agent` and `swift/launchd/local.imessage-max.plist` are gone.

### Companion app

- First run is six steps on the home page, in order: Allow in the background, Read messages, Show names, Send messages, Connect an assistant, and Try it. The first unfinished step opens in place with its buttons. Each step is judged again on every check, so reopening the app resumes where you left off, and a grant turned off in System Settings sends the panel back to its step.
- Connect an assistant, and the Connection page, find Claude, Claude Code, Codex, Plug and Cursor on this Mac and connect each with one button. The app edits only its own entry in a client's config and keeps a backup of the old file.
- Try it turns green once the helper serves its first tool call from an assistant. `diagnose` reports that count as `assistant_calls`.
- Contacts is asked by the app on the helper's behalf, then the helper restarts, because a helper inside an app cannot prompt for Contacts itself.

### Server

- Every `diagnose` fix names the step in the app that fixes it, not a Terminal command.
- `imessage-max` with no transport flag is a bridge that copies stdio to the running helper over `~/Library/Application Support/iMessage Max/mcp.sock` (mode 0600). Only the helper needs permissions. `--direct` serves stdio in process, as 1.x did.

### Breaking

- The HTTP endpoint moved from port 8080 to 47821, and every request needs `Authorization: Bearer <token>`. The token is in `~/Library/Application Support/iMessage Max/token`. The Connection page reconnects each client with it.
- Stdio clients that run `imessage-max` reach the helper through the bridge, so iMessage Max must be running.
- `--request-contacts-access` and `--request-messages-access` are gone. The app's Show names and Send messages steps ask for those grants.

### Upgrading from 1.x

1. Run `brew uninstall imessage-max`. The formula's `imessage-max` link would block the cask's.
2. Install the app from the DMG or the cask, then open it.
3. The panel opens on Finish the update. Choose **Replace the older helper**. It boots out the `local.imessage-max` agent, removes `~/Library/LaunchAgents/local.imessage-max.plist`, and registers the app's helper.
4. Follow the steps for the permissions, then connect each assistant again, because the port and token changed.

The 1.x logs, `~/Library/Logs/imessage-max.stdout.log` and `~/Library/Logs/imessage-max.stderr.log`, stay until you delete them or run `brew uninstall --zap --cask imessage-max`.

### Fixes

- SIGTERM exits 0 instead of aborting in the shutdown drain, so `make restart` and updates no longer leave a crash report.

## 1.8.0

### Performance

- `search` counts `filtered_hidden` from the filtered chats instead of a second scan of every message.

### Tooling

- `make verify` probes before it sleeps, so a healthy install verifies in about 0.1 s instead of 1.3 s. Every health probe in `make verify`, `verify-db` and `status` now times out, so a server that accepts connections but never answers fails the check instead of hanging `make`. `verify-db` ends the session it opens.
- `make build` uses the native build system. Swift 6.4's default build system writes the binary to `.build/out/Products/Release`, a path the existing Full Disk Access grant does not cover, so the service could not read chat.db after an upgrade.

### Observability

- Every `tools/call` logs one line when it ends: tool, lane, outcome (`ok`, `tool_error`, `internal_error`, `cancelled`, `unknown_tool`) and duration in ms. It never logs arguments. It replaces the legacy era line for tool calls.
- stderr lines now start with an ISO 8601 UTC timestamp, and startup logs the version, pid and transport.

### Fixes

- Cancelling one `tools/call` no longer aborts other clients' in-flight queries: the SQLite interrupt reaches only the cancelled call's connections. The stdio lane now shares the HTTP lanes' dispatch, so a cancelled stdio call interrupts its queries too.
- `make restart`, upgrades and any other SIGTERM no longer hang while a client holds an SSE stream open. The server closed nothing, waited for the stream forever, and launchd ended it with SIGKILL after 20 s. Shutdown now closes SSE streams first and takes about 0.2 s, with a 15 s cap on draining in-flight calls.
- Ending a session (DELETE, expiry) now ends its SSE response. The last chunk was never written, so the client's GET stayed open.
- Every internal timed wait (SSE keep-alive, request-body deadline, send verification, session sweeps) leaked its timer, continuation and gate. Waits now run on a cancellable Dispatch timer that is released when the wait ends.
- Live inbox notifications no longer stay off for the life of the process when chat.db is unreadable at startup (Full Disk Access not yet granted, disk not mounted). The watcher keeps retrying, logs one warning, and starts once chat.db can be read. A replaced chat.db (restore, reset) resets the watcher instead of silencing it until new ROWIDs pass the old maximum.
- `get_chat_details` for a well-formed chat id with no chat returns `chat_not_found` instead of `query_failed` "Internal error" and an ERROR log line. Not-found errors from `get_chat_details`, `get_messages`, `get_unread`, `get_context`, `get_attachment` and `send` now name the tool that returns a current id.
- `get_context` rejects a malformed `message_id` or `chat_id` as `invalid_id` before it opens chat.db. With the database unreadable it reported `permission_denied` instead.
- A client that holds an SSE stream open but sends no requests keeps its session. Only requests refreshed a session before, so a notification-only listener lost its session and its stream an hour after its last call, or after 5 minutes when the server was near its session cap.

## 1.7.1

### Fixes

- `search` and search `include_context` no longer hang on modern chat.db: the correlated `has_reactions` `instr`/`substr` subquery is gone; reactions are batched after the Swift trim. `search` also `instr`s `attributedBody` so a NULL-`text` inbox does not burn the 500-row fetch window. A cancelled `tools/call` interrupts in-flight SQLite.

## 1.7.0

Seven techniques borrowed from a study of [openclaw/imsg](https://github.com/openclaw/imsg) (plans 079 to 085).

### Added

- `get_messages_since`: ROWID-cursor pull of new messages across chats, in arrival order. Call it with no cursor to get the current cursor, then poll with `since_rowid`.
- HTTP mode watches `chat.db` (kqueue on the db, wal, and shm files with inode re-arm, plus a fallback poll) and pushes `notifications/imessage/new_messages` over the legacy SSE stream when MAX(ROWID) grows. `diagnose` reports `live_inbox` as `supported` while the watcher runs.
- `send` responses carry `disposition` (`completed`, `not_started`, or `may_have_completed`) and `retry_safe`, derived from the phase the AppleScript reached. `confirmed` is documented as a chat.db row match within the verification window, not a delivery receipt.
- `diagnose` reports `database.features` from a schema probe of `chat.db`; the reply, edit, and custom-emoji columns are guarded by those flags instead of assumed.
- Headless Contacts access policy: the server asks for Contacts access only when started from a terminal. `--request-contacts-access` grants it once; `--contacts-policy request|skip` and `IMESSAGE_MAX_CONTACTS_POLICY` override the terminal detection. `diagnose` reports `not_requested_headless` with the exact command to run.
- `make verify-db` calls `diagnose` over HTTP after install and fails with Full Disk Access remediation when the database is not readable; `make install` is gated on it. The startup log and the `database.fix` string name the binary to add to Full Disk Access.

### Fixes

- `get_messages has:"links"` and `search has:"link"` match URL preview balloon rows; link-preview payload attachments are no longer listed.
- Send attachments are staged through a symlink-safe file handle into a 0700 directory; `SecurePath` normalizes the path lexically and rejects symlinks on every component.
- Contacts cache refreshes on a Contacts change and on a 30 s TTL, and is dropped as soon as access is revoked; no restart needed.
- A `permission_denied` database probe retries on the next query, so granting Full Disk Access takes effect without a restart.
- `perm_contacts` stays `supported` when the CI guard skips contact loading.

## 1.6.0

### Added

- `get_messages` renders group system messages (renames, member adds and removes) as a typed `event` object instead of null-text rows; previews describe them too.
- Messages carry `reply_to`, `reply_count`, and `edited`, mirrored onto `search` and `get_context` results.
- Custom emoji and sticker reactions are surfaced, and reaction removals are applied.
- `list_chats`, `search`, `get_unread`, and `find_chat` hide Apple-flagged filtered chats by default, report the hidden count as `filtered_hidden`, and accept `include_filtered`.
- `get_context contains` searches past the newest 500 messages and reports `not_found_in_window` at the cap.

### Removed

- The `reply_to` parameter on `send`. It was never implemented; the Messages scripting interface has no reply primitive.

### Fixes

- Paginated tools derive `more` from the cursor, so `more:true` with a null cursor no longer appears on a no-message tail.
- `ChatIdentifier` rejects sign-prefixed row ids; `get_unread chat_not_found` is valid JSON; `queryFailed` and `invalidData` map to the fixed internal-error text.
- `Database.prepare` checks every `sqlite3_bind_*` return code.
- `terminateSession` removes the session before stopping its server; `ResumeGate.arm` no longer enqueues a timer for an already-resumed task.
- HTTP request body reads are bounded by a 408 deadline; the Hummingbird idle timeout is enabled on the HTTP1 channel.
- `diagnose` reports contacts as `skipped_ci` when the CI guard is active.

### Performance

- Recent senders and attachment types are prefetched once per page in `list_chats`, `find_chat`, `get_active_conversations`, and `get_unread`.
- Search bounds context windows per anchor, builds the link detector and preview regexes once, and produces one `ChatIdentity` per chat.

### Internals and DX

- `ChatIdentity` is the only chat display-name producer.
- `PendingRequestRegistry` and request parsing are extracted from `HTTPTransport`; `list_attachments` and `get_active_conversations` use `QueryBuilder`.
- Release workflow times out, checks the tag, asserts the version, and publishes the tarball sha256; actions are SHA-pinned with Dependabot; the Formula is part of the version check.
- Spike findings for a one-call catch-up sweep and send delivery semantics live under `docs/plans/`.

## 1.5.0

Breaking for the install base: the deployment floor is **macOS 15** (Homebrew `:sequoia`), Swift tools-version 6.3, and dependencies were bumped (hummingbird 2.26, swift-sdk 0.12.1, argument-parser 1.8.2).

### Fixes

- International numbers keep an explicit `+` country code instead of being rewritten to `+1`.
- Short numeric destinations that are not valid phone numbers fall through to contact-name lookup.
- `search` and `find_chat contains_recent` scan the rows they claim to search, including attributedBody-only text.
- `AsyncTimeout.sleep` resumes when cancellation precedes arming; the regression test now fails in 2s instead of hanging.
- Duplicate `chat_handle_join` handles no longer trap participant dictionaries; display names are deduped before disambiguation.
- Session cap holds under concurrency; `server.stop()` runs on terminate; staged attachments are removed on every exit.
- `unanswered_hours`, search/find_chat/get_messages limits, and AppleTime overflow are clamped instead of trapping.
- LIKE wildcards are escaped (including the constant link filter); diagnose no longer leaks the home directory.
- Contact search matches on word boundaries and rejects empty queries.
- Relative dates use a pinned locale and the current time zone.

### Performance

- find_chat, search `include_context`, get_unread, list_chats totals, and send-by-name last-contact lookups are batched.
- Tool JSON is encoded in one pass; image dimensions are checked before a full decode; osascript pipes drain after timeout.
- HTTP transport starts before Contacts enumeration.

### Internals and DX

- One `Log` helper for stderr; `make verify` distinguishes a down server from bad JSON; launchd plist is shipped.
- Shared `ChatIdentifier`, `ChatSummaryQueries`, `ToolErrorMapping`, `TimelineCursor`, and `UnansweredHeuristics`.
- `QueryBuilder.where` accepts an array of bindings.
- `--version` prints `iMessage Max <version>`; `scripts/check-version.sh` and `make release-check` keep the four version sites aligned.
- CI and release workflows target `macos-26`, current action majors, and an arm64-only release asset.
