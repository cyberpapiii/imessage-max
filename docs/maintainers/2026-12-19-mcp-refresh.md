# iMessage Max MCP refresh · 19 December 2026

Follow-up work on E and F is recorded in the [SDK and events report](2026-12-19-sdk-and-events.md). The measurements and recommendations below describe the earlier A–D snapshot.

These measurements cover the first optimization pass after refactoring 182f4a9. The installed helper, Plug routes, credentials and agent configurations were outside this run. The isolated SDK experiment has no changes in the candidate.

## Local benchmark

| Rows | Workload | Median ms, before → after | p95 ms, before → after | Bytes per standard reply |
|---:|---|---:|---:|---:|
| 10,000 | History, 25 messages | 5.11 → 1.68 | 6.20 → 1.87 | 7,330 |
| 10,000 | Eight history calls, whole batch | 43.14 → 3.65 | 43.86 → 4.03 | 7,330 |
| 10,000 | Exact search, 5 hits | 2.20 → 1.70 | 2.56 → 2.02 | 1,844 |
| 10,000 | Fuzzy search, 5 hits | 77.44 → 21.73 | 79.70 → 22.16 | 1,844 |
| 100,000 | History, 25 messages | 36.93 → 4.48 | 38.34 → 4.87 | 7,382 |
| 100,000 | Eight history calls, whole batch | 291.74 → 13.99 | 299.66 → 14.44 | 7,382 |
| 100,000 | Exact search, 5 hits | 14.49 → 12.54 | 16.37 → 13.11 | 1,866 |
| 100,000 | Fuzzy search, 5 hits | 322.75 → 23.90 | 340.91 → 25.01 | 1,866 |

The control and candidate ran on the same Mac with CI enabled. The final candidate was measured after query tuning. The SDK experiment ran lifecycle tests concurrently with that last measurement. Both used Swift debug builds and the same synthetic indexed direct chat. One in 250 rows contained the target word. Each case had three warmups and 30 timed samples. Percentiles use nearest rank. Each sample goes through tool dispatch and serialization of both text and structured content. The harness checks the page size. Equal byte counts alone cannot establish semantic equivalence.

On the first 100,000-row candidate run, fuzzy p95 increased from 340.91 to 377.70 ms despite a lower median. The query plan showed a temporary sort on all three pages. Forcing date order brought fuzzy p95 to 25.21 ms but pushed exact p95 to 50.85 ms. The table uses the final run with the date-order rule restricted to broad scans. Word matching also stops once the page fills when no unanswered filter remains.

The eight-call figure covers completion of the entire group. Times exclude connection setup, HTTP, Plug, model inference and real Messages data. A single busy chat favors the recent-window optimization. Sparse chats can pay for an extra index probe. The fixture has no attachment or reaction backlog. Recheck on more varied fixtures before using these numbers for capacity planning.

At 100,000 rows, minimal history returned 5,822 bytes instead of 7,382. Standard history used six queries and minimal used three. Both used one query reader per call. The open counter excludes schema probes. The serialized tool list shrank from 43,571 to 43,291 bytes while retaining the tool icons and adding schemas. Byte counts are not tokenizer measurements.

To repeat, run this inside `swift` on each snapshot with its own resolution. For a pre-change control, copy the benchmark harness and omit the counter readings, their assertions and the metrics suffix. Only compare standard detail across versions.

```sh
for rows in 10000 100000
do
  CI=true IMAX_BENCH=1 IMAX_ROWS=$rows swift test --disable-automatic-resolution --filter AgentBenchmarks
done
```

## What changed

- **A · Reliability.** Active HTTP requests and SSE streams hold session leases during capacity checks and idle expiry. SQLite interruption and release share the same lock. A watcher reset wakes waiters, and inbox clients receive a fresh cursor when their offset is beyond the current maximum. A bare row number cannot identify every database replacement. A send with two destinations or malformed file entries fails before dispatch. Exact sends still run immediately and the bridge still fails interrupted sends without replaying them.
- **B · Compatibility.** Fifteen pins changed, including Hummingbird 2.29.0, Service Lifecycle 2.13.0, NIO 2.106.1 and Certificates 1.23.1. The candidate retains MCP Swift 0.12.1 and the custom modern dispatcher. Modern requests validate envelopes and capability objects. The legacy lane continues to accept Plug headers. CI now exercises both dated revisions.
- **C · Throughput.** One exclusive reader can be reused within a call. It is released before a long inbox wait. No cross-call message cache is retained. Independent history calls can run concurrently. First-page history tries the newest 512 rows with a date index, falling back when the page is incomplete. Fuzzy matching uses a bounded edit-distance band. Search spends its budget on visible results first and marks incomplete hidden counts explicitly. For broad global searches with a date index, keeping messages first in the join avoids sorting the entire timeline on each page. Exact terms retain the planner's choice of join order. A query-plan test guards against a temporary sort. The visible scan checks time between pages, so a slow SQL page can exceed its target. Text and image blocks skip a JSON round trip. Aggregate in-memory counters contain no message content.
- **D · Client contract.** Six priority tools have typed output properties. History and flat search accept optional minimal detail. Search, attachment and history/context execution allow 4, 2 and 12 concurrent calls respectively with 64 waiting per group. A full queue returns a busy tool error. Those limits are initial choices. Large PDFs can now be refused above 32 MiB, 2,000 pages or 32 MiB of extracted text. The aggregate encoded image limit is 12 MiB. Image accounting happens after processing and does not bound peak decoder memory.

## Validation on scratch processes

Of 962 server tests, 961 passed and the opt-in benchmark was skipped. Both dated conformance gates ran in that suite. The benchmark passed separately at both sizes. All 15 optimized candidate lifecycle tests passed, including shutdown, socket recovery, port conflicts, update handling and bridge reconnect. The companion passed 79 core and 41 app tests, and the shared contract passed 14. The release checks start disposable helpers and bridges with fixture paths. Separate SDK results below apply only to the experimental port.

The new workflow runs the pinned conformance runner on pull requests, pushes and release checks. Local verification used a temporary installation of the same runner. ShellCheck and Node syntax checks passed. Hosted CI and deployment remain unverified.

## Protocol evidence

The pinned 0.2.0 conformance runner exercised a disposable authenticated HTTP listener with the real dispatchers and a single synthetic text tool. The [2025-11-25 exceptions](../conformance-2025-11-25.yml) cover 24 failures alongside 40 passes. The [2026-07-28 exceptions](../conformance-2026-07-28.yml) cover 34 failures alongside 67 passes, four warnings and six skipped checks. The modern baseline lists the four warnings as well as the failures. Passing these gates means no unexpected failures. Optional unadvertised features, unavailable diagnostic tools and the shared endpoint's deliberate legacy initialization behavior explain the exceptions. Four stateless probes could not exercise missing capability, streaming elicitation or logging fixtures. Full protocol compliance remains unproven. The modern-only initialization check expected HTTP 404 with -32601, while the dual endpoint returned HTTP 400 with -32600 on that probe.

## E · Recommendation

Make [Swift SDK 1.0.0](https://github.com/modelcontextprotocol/swift-sdk/releases/tag/1.0.0) the next migration project. Keep the current SDK until the following checks pass.

1. The isolated source port started from the pre-refresh snapshot so the SDK could be evaluated separately. It replaced EventSource 1.5.1 with Yams 6.4.1 in the dependency graph. The port touched ten server source files and required changes to handler context, initialization, transport send options, completion errors, notifications, tool metadata and native image data. The first focused run passed 34 of 35. The SDK omitted the explicit false value for tools.listChanged. Preserving it in the adapter brought the expanded run to 69 of 69 across discovery, sessions, HTTP and stdio. This port retained the custom dispatcher. It does not prove parity of SDK-native stateless routing. The experimental adapters also need explicit error handling for completion and conversions before reuse.
2. Replay synthetic transcripts against both native and custom paths, including legacy clients sending modern headers, cancellation, duplicate ids, image round trips, SSE and bridge reconnects. Compare payloads and both dated exception lists. Require equivalent send outcomes using fakes only.
3. Audit reachable timers in SDK Server.waitForTaskDrain, state-only input requests and stdio retry. The SDK contains Task.sleep paths and this helper has a documented launchd crash history. The isolated 1.0 release binary passed all 15 scratch lifecycle tests covering shutdown, helper restart, bridge reconnect, port conflicts and socket behavior. They did not reproduce a crash or exercise the installed launchd environment. Require repeated optimized shutdown and reconnect tests on a separately identified scratch helper before adoption. Retain the legacy route until every real caller can migrate.
4. SwiftPM warned that the native build system is deprecated. Migrate artifact discovery, embedded Info.plist and packaging checks together in a separate change. Preserve bundle identity and grants. Leave the current install path alone until verified.

## F · Recommendations in order

1. **Incremental change feed.** Start with an opt-in read-only cursor for edits, unsends and reactions. A monotonically increasing message ROWID misses in-place updates. Prototype a bounded overlap window, deduplicate by message and revision, and signal gaps on restart or replacement. Show delivery changes only where the source can prove them. Keep message bodies out of persistent indexes.
2. **Send deduplication.** Offer a caller-supplied idempotency key scoped to a verified caller and destination. Reject a changed payload under the same key. Persist minimal protected receipts only after deciding retention and caller identity. A crash between dispatch and receipt must surface uncertainty. Never auto-retry a possibly completed send.
3. **Slow media.** Measure concurrent duplicate requests and processing time before introducing shared work. Only add cancellable jobs or Tasks when real clients can resume them. Keep normal reads and sends synchronous. Prefer bounded in-flight reuse over a durable media cache.
4. **Defer subscriptions and remote access.** Current wait and cursor calls cover the local workflow. Require a client that can recover missed events before adding subscriptions. Revisit authorization if the loopback trust boundary changes. Skip arbitrary code execution, a second gateway, broad message indexing and a wholesale transport replacement.

## Rollout boundary

No install, helper registration, live client calls or production cutover. A helper replacement can interrupt HTTP sessions even when the bridge recovers. Keep deployment separate until a connection-preserving handoff has been demonstrated. A rollback of source changes should retain the earlier untangle work.
