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

Status: a route that shows nothing is proven on macOS 27.3 up to the Return key, with SIP on (2026-12-23). Eight runs in a row built the draft with both people and the text right, and typed and removed one letter. In each, sampling about every 5 ms found no visible Messages window, no desktop switch, and the user's front app and focused window unchanged. Return has not been pressed on this route. It did send on the older, visible route: one message to two fictional numbers made one new group (`chat.style` 43). Not in the product yet.

## The route: run Messages on a desktop that is not showing

Messages takes keys only once it believes it is active, and activating it orders its window in. So let it do that on a user desktop (Space type 0) other than the current one.

1. Stop if Messages is active. Hide it, and keep the `AXUIElement` of its window. `AXWindows` is empty while the window is on a desktop that is not showing, but a reference taken earlier keeps working.
2. `SLSProcessAssignToSpace(connection, pid, space)`, the private SkyLight call named for what the Dock's Assign To menu does. The window moves at once, while hidden. Check with `CGSCopySpacesForWindows` before going on.
3. `unhide()`. The window opens on the other desktop.
4. Send `imessage:open?addresses=<a>,<b>&body=<text>` as a GetURL Apple event to the pid. It fills in several people and the text.
5. Read back every recipient and the body. Stop on any difference.
6. Post the window-focus record with `SLPSPostEventRecordTo` (byte 0x8a = 1), then set `AXFocused` and press `messageBodyField`. The record alone was not enough. Keys posted with `CGEvent.postToPid` now arrive, and Edit > Send Message is enabled.
7. Type one letter, see it in the body, remove it. Then Return, or Send Message (neither tried here).
8. Post the record with byte 0x8a = 2, hide, confirm hidden through `AXHidden`, then assign the process back. Assigning back before it is hidden flashed the window once. `NSRunningApplication.isHidden` lags without a run loop.

Post each key-up a second time with empty flags, as Beeper does. That may also cure the stuck comma described below.

## Open before building it

- The send itself on this route.
- A Mac with one desktop has nowhere to put the window. Say so and send nothing.
- Messages not running, or running with no window; a full-screen app in front; more than one display; a locked screen.
- Whether assigning back leaves Messages tied to that desktop until it quits.
- macOS 27.3 grants Accessibility per controlled app and starts on Ask First, so setup must lead people to Always for Messages (beeper/platform-imessage PR 246).
- These are private calls. Look each up at run time, and refuse to start a group when one is missing.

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
