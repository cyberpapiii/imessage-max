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

Status: the steps up to the final Return key are proven on macOS 27.3. No message was sent, so the send itself, and the new chat's row in chat.db, are not.

## What cannot work

- AppleScript. The send command in Messages.app accepts one `IMHandle` or an `IMChat` already in its registry, and its dictionary has no way to make a chat.
- An unsent draft does not become a scriptable chat, so a script cannot send to it.
- Shortcuts, and injecting code into Messages with SIP off. The owner ruled both out.

## What works

1. Open `messages://open?addresses=<a>,<b>&body=<text>` without activating Messages. It opens an unsent new message with every address resolved and the body filled in. The front app keeps focus.
2. Through Accessibility, find the text fields with the identifiers `To:` and `messageBodyField`. `AXValue` of the body reads and writes any text, line breaks and emoji included.
3. Post the key with `CGEvent.postToPid`, from an `NSEvent` made with the Messages window's number. A key event with no window number is dropped. The body must hold real focus: a letter arrived only after the field was clicked once, and `AXFocused` read true before that too, so it proves nothing.

Letters and Backspace arrived while another app was in front.

## Open before building it

- Whether Return sends, and how the new chat appears in chat.db.
- The field took keys after a click by a separate tool. Whether `AXPress` alone gives it focus in a newly launched Messages is untested.
- Messages with no window, minimized, on another Space, or behind a locked screen.
- It needs an Accessibility grant for iMessage Max, which nothing else needs.
- It replaces whatever conversation the Messages window shows. It must not run while the user is in Messages or has a draft there.
- Read both fields back before Return. A wrong recipient cannot be undone.
