# Release checklist

Use this checklist before shipping a new build or publishing a release. The release procedure itself (version bump, dry run, tag, cask) is in [docs/RELEASING.md](../RELEASING.md).

It is short on purpose. It catches what is easiest to miss in a local macOS MCP project: permissions, stale services, broken send flows, attachment handling, and live protocol behavior.

## 1. Local build and test

From `swift/`:

```bash
make release-check
make install
make status
```

Expected:
- `make release-check` builds, passes the suite, and reports that the version sites agree
- `make install` restarts the service successfully
- `make status` shows the expected version, signature, and healthy server

## 2. Live MCP sanity check

Confirm a fresh HTTP session works against the running service:

1. Call `initialize`
2. Capture the returned `Mcp-Session-Id`
3. Call `tools/list` with that session id

Expected:
- initialize succeeds
- the session id is present
- `tools/list` returns every tool that `README.md` describes

Recommended quick check:

```bash
printf 'header = "Authorization: Bearer %s"\n' "$(cat ~/Library/Application\ Support/iMessage\ Max/token)" |
curl -K - -X POST http://127.0.0.1:47821 \
  -H "Content-Type: application/json" \
  -H "Accept: application/json, text/event-stream" \
  -d '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"release-check","version":"1.0"}}}'
```

Then reuse the returned session id for:

```bash
printf 'header = "Authorization: Bearer %s"\n' "$(cat ~/Library/Application\ Support/iMessage\ Max/token)" |
curl -K - -X POST http://127.0.0.1:47821 \
  -H "Content-Type: application/json" \
  -H "Accept: application/json, text/event-stream" \
  -H "Mcp-Session-Id: <session-id>" \
  -H "MCP-Protocol-Version: 2025-11-25" \
  -d '{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}'
```

## 3. Permission check

Before shipping or testing on a fresh machine, confirm:

- Full Disk Access is granted to the signed binary
- Contacts access is granted
- Automation access for `Messages.app` is granted if `send` is expected to work

If the binary path changed, re-check Full Disk Access against the real binary path, not just a symlink.

## 4. Read-path spot checks

Run a few quick real-world checks against your own data:

- `diagnose`
- `list_chats(limit=5)`
- `get_unread()`
- `search(query="test", limit=5)`
- `get_messages(chat_id="...", limit=5)`

Expected:
- tools return sensible JSON
- names resolve normally
- message retrieval still groups sessions and returns cursors
- no empty or obviously malformed responses from known-good chats

## 5. Attachment spot checks

Pick one known local image attachment and one known offloaded attachment if available.

Check:
- `list_attachments(type="image", since="30d")`
- `get_attachment(attachment_id="...", variant="thumb")`
- `get_attachment(attachment_id="...", variant="vision")`
- `get_attachment(attachment_id="...", variant="full")`

Expected:
- local attachments succeed across variants
- the offloaded attachment path returns a clear error instead of a broken response
- metadata and image sizing still look reasonable

## 6. Send-flow spot checks

Use the detailed checklist in:

- `swift/Tests/iMessageMaxTests/SendManualValidation.md`

`docs/validation/2026-03-13-send-manual-validation.md` is the dated log of one past run, kept for reference.

Minimum release-level send checks:
- text send to a known 1:1 contact
- text send to a known group chat by exact `chat_id`
- attachment send to a known chat
- attachment + text ordering
- missing-file failure

Go deeper on send only if these checks turn something up.

## 7. Docs check

Before shipping, confirm the public docs still match the running server:

- `README.md` describes every tool that `tools/list` returns
- no references to the retired Python implementation as if it were active
- usage examples still match current argument names and behavior

Quick search:

```bash
rg -n "[0-9]+ tools|MCP Router|(four|five) version sites|contacts_authorized|Formula" README.md swift/README.md AGENTS.md mcpb docs/RELEASING.md
```

## 8. Final release questions

Before calling it done, answer:

- Does the installed service match the build I just made?
- Do the read tools return correct results on real data?
- Does send still work on a real thread, not just in tests?
- Do the docs describe the product that is actually running today?

If any answer is "not sure," do one more spot check before shipping.
