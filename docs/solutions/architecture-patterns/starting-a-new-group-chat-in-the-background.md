---
title: Starting a new group chat in the background
date: 2026-12-23
category: architecture-patterns
module: send
problem_type: design_pattern
component: tooling
severity: medium
tags: [send, group-chat, accessibility, messages-app]
---

# Starting a new group chat in the background

Status: proven end to end on macOS 27.3 with SIP on (2026-12-23), first as a prototype. It is built into `send` (`start_new_group`). One message to two reserved fictional numbers made one new SMS group (`chat.style` 43, both handles) with one outgoing row, `error` 4 as expected for numbers nobody has. In 1,359 samples no Messages window of any layer was on screen, the desktop did not switch, and the user's front app and focused window did not change. Eight unsent runs before it gave the same result.

## The route: run Messages on a desktop that is not showing

Messages takes keys only once it believes it is active, and activating it orders its window in. So let it do that on a user desktop (Space type 0) other than the current one.

1. Stop if Messages is active. Hide it, and keep the `AXUIElement` of its window. `AXWindows` is empty while the window is on a desktop that is not showing, but a reference taken earlier keeps working.
2. `SLSProcessAssignToSpace(connection, pid, space)`, the private SkyLight call named for what the Dock's Assign To menu does. The window moves at once, while hidden. Check with `CGSCopySpacesForWindows` before going on.
3. `unhide()`. The window opens on the other desktop.
4. Send `imessage:open?addresses=<a>,<b>&body=<text>` as a GetURL Apple event to the pid. It fills in several people and the text.
5. Read back every recipient and the body. Stop on any difference.
6. Post the window-focus record with `SLPSPostEventRecordTo` (byte 0x8a = 1), then set `AXFocused` and press `messageBodyField`. The record alone was not enough. Keys posted with `CGEvent.postToPid` now arrive, and Edit > Send Message is enabled.
7. Type one letter, see it in the body, remove it. Then press Return once. Edit > Send Message is enabled too, but was not tried.
8. Post the record with byte 0x8a = 2, hide, confirm hidden through `AXHidden`, then assign the process back. Assigning back before it is hidden flashed the window once. `NSRunningApplication.isHidden` lags without a run loop.

Post each key-up a second time with empty flags, as Beeper does. That may also cure the stuck comma described below.

## What the first built version added

Tried live on 27.3 with unsent drafts, with no Messages window on screen in any of them:

- Messages with its window closed: the link opens a window on the other desktop. Hiding Messages again makes `AXWindows` list it.
- Messages just launched hidden: its window is on no desktop until it is first shown, and then opens on the assigned one.
- Texts of 3,000 and 19,900 characters, emoji, line breaks, and three people.
- An address Messages cannot reach: about 0.3 s after the link, its chip reads "<name>, <address>, Not registered". Anything after the address counts as unreachable, so the check does not depend on the language.
- When a group with exactly these people exists, Messages opens it instead of a new message and shows no chips. The read-back then stops the send.

Two traps in the message box: an empty one answers `kAXErrorNoValue`, not an empty string, and after the link loads, the old box goes on answering that it is empty. Find the box again for every read.

`SLSProcessAssignToSpace(pid, 0)` ends the assignment and leaves the windows where they are, so Messages is not tied to a desktop afterwards. This mattered while `send` still drove the user's own Messages. The copy it uses now just quits.

The installed helper, with the grant made in the app, sent one approved message to two fictional numbers through `send`: one new group, `confirmed` in 4.2 s, and no Messages window in 2,222 samples over 25 s.

On 27.3 the grant is not where older macOS keeps it. The system TCC database holds `kTCCServiceAccessibilityPerTarget` for the app, while its `kTCCServiceAccessibility` row stays 0. Ask `AXIsProcessTrustedWithOptions` about Messages by name; do not judge by that row.

## A second copy of Messages

The first version drove the user's own Messages and refused when it was on screen or held a draft. `send` now starts a second copy every time and leaves the user's alone. Messages allows this (`NSWorkspace.OpenConfiguration.createsNewApplicationInstance`). With `hides` and `activates = false`, the copy starts with no window on screen, and the same steps work in it.

- Launch it with its window in the corner of the screen: the argument `-NSWindow Frame CKMessagesSceneDelegate "<x y w h> <screen>"` overrides the saved position for that process. The user can come to the desktop in use, as happened in a test, and would then see a sliver of 1 by 52 points. Moving the window through `AXPosition` works too, but only about 0.1 s after it is unhidden, when Messages has put it where it last was.
- The copy saves its corner over the user's own window position (the same key in `com.apple.MobileSMS`). Without a repair, the user's Messages would open in the corner next time. Keep the key's value in a file before the launch, which also outlasts a crash, and write it back once no copy runs. The copy's own width, 853, tells its position from the user's.
- Use a fresh copy for each try. A window that is hidden and shown a second time is moved fully onto the screen.
- After unhiding, check that the window server lists the window on the assigned desktop. That is the only proof that the assignment held.
- Let the copy finish launching, then assign it, right before unhiding it. Assigned 46 ms after launch, the assignment was lost and the window came up on the user's desktop.
- Do not hand it the link at launch, for the same reason.
- A desktop of one's own (`SLSSpaceCreate`) does not work: `SLSProcessAssignToSpace` returns 0 for it and the window opens on the user's desktop.
- Its icon is in the Dock while it runs. The launch option `_kLSOpenOptionUIElementLaunchKey` keeps the icon out only until the link arrives. Changing `ApplicationType` from another process does nothing.
- `-ApplePersistenceIgnoreState YES` keeps the user's saved windows out of it.
- `NSRunningApplication.processIdentifier` can become -1, and a signal to -1 goes to every process the user has. Read the pid once.
- macOS lists an app for up to 70 ms after it has gone.

The built code made 5 unsent drafts in a row this way. One came right after a copy was left behind by a killed process, and one started over after a simulated visit by the user. No window of the copy was seen on any display. The installed helper then sent one approved message to two fictional numbers this way: one new group, one row in chat.db, `confirmed` in 5.7 s. No window of the copy was seen in 2,623 samples over 30 s, while the user switched apps, and the saved window position was unchanged.

## Not tried

- A full-screen app in front, more than one display, a locked screen, and macOS before 27.3.

## Learned from other projects

- beeper/platform-imessage (MIT) creates groups with SIP on. It parks the window in an unmanaged Space through SkyLight's bridge classes, and otherwise hides it behind its own window. On 27.3, creating that Space through the bridge returned nothing here. `CGSSpaceCreate` made one, but no call tried would move the Messages window into it.
- cua-driver (MIT) can put app windows on a virtual display. Not tried: it adds a display to the user's Mac.
- BlueBubbles needs SIP off to create groups.

# Earlier routes, all visible

## What cannot work

- AppleScript. The send command in Messages.app accepts one `IMHandle` or an `IMChat` already in its registry, and its dictionary has no way to make a chat.
- An unsent draft does not become a scriptable chat, so a script cannot send to it.
- Shortcuts, and injecting code into Messages with SIP off. The owner ruled both out.

## What works

1. Open `messages://open?addresses=<a>,<b>&body=<text>` without activating Messages. It opens an unsent new message with every address resolved and the body filled in. The front app keeps focus.
2. Through Accessibility, find the text fields with the identifiers `To:` and `messageBodyField`. `AXValue` of the body reads and writes any text, line breaks and emoji included.
3. Give the body real focus: post a window-focus record to Messages with SkyLight's private `SLPSPostEventRecordTo`, then post a mouse click on the field with `CGEvent.postToPid`. Neither moves the pointer or activates Messages. In a six-step trial, no key arrived after `AXPress`, `AXFocused`, `AXMain`, the click alone or the focus record alone. `AXFocused` reads true either way, so it proves nothing.
4. Post Return with `CGEvent.postToPid`, from an `NSEvent` made with the Messages window's number.
5. Check chat.db for a new outgoing row in a group that holds exactly these handles.

Before Return, type one letter, read the body, and take the letter out. This caught the missing focus on the first attempt, so nothing went out.

## The window must not show

The owner requires that nothing appears on screen. No route in this section meets that. Measured on 2026-12-23 by sampling the on-screen window list every 4 to 10 ms, with unsent drafts to fictional numbers.

The cause: Messages takes keys, Return included, only once it believes it is active. The focus record that makes it active also orders its window in. After that the window can be hidden again and keys keep arriving, so a run that starts with Messages already in that state looks clean. That made early results look better than they were.

| Messages before activation | Window shows | Keys arrive |
| --- | --- | --- |
| Hidden | On activation | Yes |
| Minimized | No | No |
| Window closed | When New Message opens one | No |

- Opening the `messages://` link unhides Messages, through `NSWorkspace` with `hides` set and also as a GetURL Apple event sent straight to the process.
- Parking the window off-screen does not hold. It is put back on the display.
- `isHidden` can read true while the window is on screen, and `hide()` then does nothing. `unhide()` followed by `hide()` clears it. Sample the window list instead.
- Edit > Send Message exists, but it was disabled in every state checked, with a recipient and text in place. It was not pressed. Pressing Edit > Select All, disabled in the same way, had no effect while Messages was hidden or minimized, so menu commands are no way around activation.
- File > New Message through `AXPress` does work while Messages is hidden and inactive. So does setting one recipient with `AXValue` and confirming it with `AXPress` on the body. No way was found to add a second recipient without keys.

Traps in the To field:

- Typing can open a list of suggested contacts. It hides the rest of the window from Accessibility, and a stray key could pick a real person. `AXPress` on `PopoverDismissRegion` closes it.
- The comma that confirms a recipient seems to stay held down. The next number is split into pieces, and later commas are ignored.

## Also open

- A group of iMessage users, and one that mixes iMessage and SMS.
- Messages with no window, minimized, on another Space, or behind a locked screen.
- It needs an Accessibility grant for iMessage Max, which nothing else needs.
- It replaces whatever conversation the Messages window shows. It must not run while the user is in Messages or has a draft there.
- Read both fields back before Return. A wrong recipient cannot be undone.
