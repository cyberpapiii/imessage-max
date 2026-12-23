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

Status: proven once on macOS 27.3 with a prototype, on 2026-12-23. One message to two reserved fictional numbers created one new group (`chat.style` 43, both handles) while another app stayed in front. The message row had `error` 4, as expected for numbers nobody has. The numbers have no iMessage, so the group was SMS. Not in the product yet.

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

The owner requires that nothing appears on screen. The recipe above fails that: focus stays with the front app, but the Messages window becomes visible. Measured on 2026-12-23 by sampling the on-screen window list about every 10 ms, with unsent drafts to fictional numbers.

- Opening the `messages://` link unhides Messages, through `NSWorkspace` with `hides` set and also as a GetURL Apple event sent straight to the process.
- Parking the window off-screen does not hold. Messages, or the window server, puts it back on the display.
- `NSRunningApplication.hide()`, then File > New Message through `AXPress`, kept the window off screen in five runs and showed one in two (the first of those counted any on-screen Messages window, whatever its size). The app's hidden flag stayed true in both, so the flag proves nothing. What differs between the runs is unknown.
- A hidden window still accepts the focus record, typed keys and `AXValue`.
- Entering two recipients that way is not reliable yet. Typed digits and a comma made one correct recipient, then split the second number into pieces. In later runs the comma was ignored.

## Open before building it

- A group of iMessage users, and one that mixes iMessage and SMS.
- Messages with no window, minimized, on another Space, or behind a locked screen.
- It needs an Accessibility grant for iMessage Max, which nothing else needs.
- It replaces whatever conversation the Messages window shows. It must not run while the user is in Messages or has a draft there.
- Read both fields back before Return. A wrong recipient cannot be undone.
