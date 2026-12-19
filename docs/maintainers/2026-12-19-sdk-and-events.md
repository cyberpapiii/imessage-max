# Swift SDK 1.0 and incremental agent workflows

19 December 2026 · Initial development checks. This follows the [A–D review](2026-12-19-mcp-refresh.md). No installed app, launch agent, client configuration, permission or live session was changed.

## Local installation follow-up

The signed development build was installed in /Applications with the version still at 2.1.0. The old app was archived and a restored copy passed signature and executable comparisons. A separately named trial under macOS launchd exited with the expected code 75 on SIGTERM, restarted, and served the same 16 tools. The trial was unregistered and removed.

The installed helper passed signature and executable checks. The installer used a local bridge health and database check in place of its token-based curl checks. Plug independently reported the new process ready with database access. Plug initially retained the old 15-tool catalog. Reconnecting just its iMessage server refreshed the list to 16. Plug reported modern HTTP (2026-07-28) on this Mac. A fresh Plug stdio connection negotiated 2025-11-25, saw the optional send key and successfully established and advanced a change cursor. This verifies both paths on this Mac. Existing clients may retain a previous tool list. No real send was attempted. The following engineering notes document the pre-install decision and measurements.

## E · Protocol and packaging

The helper pins [Swift SDK 1.0.0](https://github.com/modelcontextprotocol/swift-sdk/releases/tag/1.0.0). The resolved graph drops EventSource 1.5.1 and adds Yams 6.4.1. Legacy clients retain session-based initialization and explicit `tools.listChanged: false`. On HTTP and stdio, a legacy initialize carrying the reserved modern version key now reaches the SDK without that key. The requested legacy version and unrelated metadata survive. Before the adapter change the SDK returned -32022. A stdio regression test now checks the reply a client actually receives.

Keep the custom stateless dispatcher. A synthetic comparison with the SDK-native stateless server covers discovery instructions and versions, the tool list, text content and structured content. This leaves transport-specific errors, cache behavior, cancellation and mixed-era routing outside the parity claim. Request bodies still select the lane. Image blocks use native bytes in the SDK and encode at the JSON boundary.

SwiftPM's default build system now builds the helper in a separate release directory. The build asks SwiftPM for its output path and stages the helper at the existing path. It refuses an unexpected release link. The companion assembler also asks SwiftPM for its executable path. The staged helper matched the compiled executable byte for byte, contained the embedded Info.plist and reported 2.1.0. The version was left unchanged.

## F · Behavior and boundaries

- **Poll one chat** with `get_changes`. A cursor identifies a snapshot of up to 256 message rows. The helper retains up to 64 snapshots for 15 minutes each. Reusing a cursor compares the same baseline without consuming it. The response signals a gap on an expired or unknown cursor, detected file replacement or loss of the previous high row. Refresh history after a gap. Polling can miss intermediate updates and edits outside the window. The feed keeps no message bodies or persistent index.
- **Protect an intentional send** with an optional random UUID. A local marker is claimed before resolution or dispatch. All helper clients share a namespace because the local transport has no verified per-agent identity. Even a changed payload or recipient is blocked on reuse. No payload, destination or result is stored. A duplicate or unavailable store returns a failed, non-retry-safe result for this attempt. The original outcome can still be uncertain. Use history to resolve it. There is no exactly-once delivery guarantee.
- **Bound storage** with a private directory and empty owner-only files. Claims use exclusive creation and sync the file and directory before proceeding. Cleanup runs on demand at startup of keyed usage and at five-minute intervals under use. Only empty UUID markers older than 24 hours qualify. At the 4,096-marker limit keyed sends fail closed. Unkeyed sends keep the original flow. Direct mode rejects keyed sends.
- **Share media work** only for concurrent requests for the same validated local image, video or document, file identity and render options. Two overlapping test requests executed one render. Cancelling one preserved the other, and a later request rendered again. Cancellation can wait for shared work to finish. Audio still uses the database-specific path. This is a work-count test. Real media latency savings remain unmeasured.

## Benchmark

Same synthetic indexed fixture and Swift debug harness as A–D. Three warmups and 30 measured samples per case. Values are milliseconds from the A–D candidate to this checkout. The eight-call row times the whole batch.

| Rows | Workload | Median before → after | p95 before → after |
| ---: | --- | ---: | ---: |
| 10,000 | History | 1.68 → 1.79 | 1.87 → 2.02 |
| 10,000 | Exact | 1.70 → 1.83 | 2.02 → 2.21 |
| 10,000 | Fuzzy | 21.73 → 21.45 | 22.16 → 22.03 |
| 10,000 | Minimal | 1.09 → 1.21 | 1.31 → 1.37 |
| 10,000 | Eight history calls | 3.65 → 3.87 | 4.03 → 4.14 |
| 100,000 | History | 4.48 → 5.12 | 4.87 → 5.70 |
| 100,000 | Exact | 12.54 → 13.74 | 13.11 → 14.17 |
| 100,000 | Fuzzy | 23.90 → 24.54 | 25.01 → 24.73 |
| 100,000 | Minimal | 1.02 → 1.07 | 1.16 → 1.28 |
| 100,000 | Eight history calls | 13.99 → 13.62 | 14.44 → 14.05 |

The catalog grew from 43,291 to 45,452 bytes (+5.0%). Existing benchmark replies, SQL counts and reader opens were unchanged. The new features cost discovery space. The single-read and exact-search regressions merit repeat measurement before release. Two runs taken at different times cannot attribute the timing changes to the SDK. The largest gains still come from A–D, where the original 100,000-row eight-call p95 was 299.66 ms.

A second 100,000-row run produced p95 values of 5.13 ms for history, 13.69 ms for exact search, 26.16 ms for fuzzy search, 1.36 ms for minimal and 14.36 ms for the eight-call batch. Both runs show slower single history and exact search. The small fuzzy-search improvement did not repeat.

## Release boundary

The SDK includes sleeping paths in its EOF reply drain, optional protocol features and direct stdio retry. The session and socket paths explicitly stop the SDK before normal disconnect EOF. Retain the launchd safety checks. Repeat optimized shutdown and reconnect under a separately identified macOS agent before rollout. An in-place install replaces the running helper and can drop HTTP sessions. A deployment needs a proven handoff or a separately approved interruption. Keep the current app available for rollback and retain the private reservation folder. Older versions can ignore idempotency keys.

Keep protocol Tasks, subscriptions, remote OAuth, a persistent message index and arbitrary code execution out of this release. Revisit resumable work when a connected client can resume it and measured media latency warrants it.

## Verification

- CI server suite with the local conformance runner enabled ran 968 tests, with zero failures and one opt-in benchmark skipped. Both benchmark sizes passed separately. The contract suite passed 14 tests and the two companion runs passed 79 and 41 tests.
- The pinned conformance runner used a synthetic tool and disposable loopback listener. The 2025-11-25 suite recorded 40 passes and 24 expected failures. The 2026-07-28 suite recorded 67 passes and 34 expected failures. Neither exception list changed. These counts include unsupported methods and fixtures outside the synthetic catalog. The helper does not claim full conformance.
- All 15 release-helper lifecycle cases passed against the staged executable, including bridge recovery after a forced scratch-helper exit, open SSE, socket removal, occupied ports, updates and termination signals. ShellCheck passed on the assembler and conformance runner. No live message sends, private chat data, signed installation or launchd cutover were used.

The eight optimized bridge restart and signal shutdown cases also passed a second run.
