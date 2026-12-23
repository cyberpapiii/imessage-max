import Foundation
import IMessageMaxContract
import MCP

typealias DatabaseProbe = @Sendable () -> (ok: Bool, status: DatabaseStatus)

typealias UsageDescriptionProbe = @Sendable () -> Bool

typealias SchemaProbe = @Sendable () -> SchemaCapabilities?

typealias LiveInboxProbe = @Sendable () -> Bool

typealias HTTPEndpointProbe = @Sendable () -> DiagnoseResult.HTTPEndpoint?

typealias SleepProbe = @Sendable () -> SleepSettings

typealias GroupStartProbe = @Sendable () async -> GroupStartReadiness

typealias KeepAwakeProbe = @Sendable () -> KeepAwake.State

enum DiagnoseTool {
    static func definition(
        db: Database, resolver: ContactResolver, access: MessagesAccess, liveInbox: @escaping LiveInboxProbe,
        http: @escaping HTTPEndpointProbe = { nil },
        keepAwake: KeepAwake? = nil
    ) -> ToolDefinition {
        let inputSchema: Value = .object([
            "type": "object",
            "properties": .object([:]),
            "additionalProperties": false,
        ])

        return ToolDefinition(
            name: DiagnoseResult.toolName,
            description: """
                Call diagnose before you attempt any send, attachment, or live inbox operation. \
                Live inbox means push notifications when new messages arrive. live_inbox describes \
                the connection that calls diagnose: it is `supported` only on a legacy HTTP session, \
                which receives notifications over SSE. On stdio and stateless connections it is \
                `unsupported`: call wait_for_messages, or poll get_messages_since, instead. \
                Check capabilities.<key>.state for each feature you plan to use. \
                "supported" means the feature is available and probed on this install. \
                "unsupported" means the feature does not exist. Do not attempt it or offer \
                it to the user. "permission-gated" means the user must grant a macOS permission \
                before the feature can work. Show the fix field to the user. \
                "unverified" means diagnose could not determine the state. The feature may \
                work, so try it, but do not promise the user it will. "unavailable" means the \
                current backend has no implementation. Do not attempt it and do not tell the \
                user it is coming. "degraded" means the feature works only in part. Show the \
                fix field to the user when it has one. The database.accessible field tells you whether \
                all read tools (get_messages, list_chats, search, and the rest) will work. \
                A top-level status of "needs_setup" means the Messages database cannot be read, \
                so no tool works. Resolve it before you continue. Contacts and Automation do not \
                change the top-level status: check perm_contacts and the send capabilities. \
                imessage_account says whether Messages has an iMessage account that can send; when it is \
                "degraded", show its fix before you send. Use chat.name in user-facing \
                summaries and use chat ids only in follow-up tool calls. Refer to chats by \
                name when talking to users.
                """,
            inputSchema: inputSchema,
            outputSchema: OutputSchema.object([
                "version": "string", "process_id": "integer", "status": "string",
                "database": "object", "contacts": "object", "capabilities": "object",
            ]),
            annotations: Tool.Annotations(
                title: "Diagnose",
                readOnlyHint: true,
                destructiveHint: false,
                idempotentHint: true,
                openWorldHint: false
            )
        ) { _ in
            let result = try await execute(
                resolver: resolver,
                automationProbe: { await MessagesAccess.offPool { access.automationStatus() } },
                accountProbe: { await MessagesAccess.offPool { access.account.status() } },
                groupStartProbe: { await MessagesAccess.offPool { GroupStartReadiness.current() } },
                schemaProbe: { try? db.schema() },
                liveInboxProbe: liveInbox,
                httpProbe: http,
                lane: ToolCallDispatch.lane,
                sleepProbe: { SleepSettings.current() },
                keepAwakeProbe: { keepAwake?.refresh() ?? KeepAwake.State() }
            )
            return [.plainText(try FormatUtils.encodeJSON(result))]
        }
    }

    static let messagesNotRespondingNote =
        "Messages.app is running but did not answer within 2 s. Sends stop before reaching "
        + "Messages until it answers again."

    static func execute(
        resolver: ContactResolver,
        dbProbe: DatabaseProbe = { Database.checkAccess() },
        automationProbe: AutomationProbe,
        accountProbe: IMessageAccountProbe = { nil },
        groupStartProbe: GroupStartProbe = { GroupStartReadiness() },
        schemaProbe: SchemaProbe = { nil },
        liveInboxProbe: LiveInboxProbe = { false },
        httpProbe: HTTPEndpointProbe = { nil },
        lane: ToolCallDispatch.Lane? = nil,
        sleepProbe: SleepProbe = { SleepSettings() },
        keepAwakeProbe: KeepAwakeProbe = { KeepAwake.State() },
        usageDescriptionProbe: UsageDescriptionProbe = { ContactResolver.usageDescriptionEmbedded },
        holder: GrantHolder = .current,
        assistantCalls: @Sendable () -> Int = { ToolCallDispatch.assistantCalls.withLock { $0 } }
    ) async throws -> DiagnoseResult {
        let (dbOk, dbStatus) = dbProbe()
        let features = dbOk ? schemaProbe()?.features : nil

        var databaseFix: String? = nil
        if !dbOk {
            if dbStatus == .permissionDenied {
                databaseFix = SetupFix.fullDiskAccess(holder: holder)
            } else if dbStatus == .databaseNotFound {
                databaseFix = "iMessage database not found. Sign in to iMessage in Messages, then " +
                    "send or receive at least one message."
            }
        }

        let contacts = await resolver.status()
        let contactsAuthorized = contacts.authorized
        let authorizationStatus = contacts.authorization

        var contactsStatus = authorizationStatus
        var contactsLoaded: Int? = nil
        var contactsFix: String? = nil

        if contactsAuthorized {
            if contacts.loadFailed {
                contactsStatus = .loadFailed(authorizationStatus)
                contactsFix = "Contacts permission is granted, but loading contacts failed. Check the server log for details."
            } else {
                contactsLoaded = contacts.handleCount
            }
        } else {
            if authorizationStatus == .notDetermined, !usageDescriptionProbe() {
                contactsStatus = .missingUsageDescription
                contactsFix = SetupFix.missingUsageDescription(holder: holder)
            } else if authorizationStatus == .notDetermined, contacts.accessRequestSkippedHeadless {
                contactsStatus = .notRequestedHeadless
                contactsFix = SetupFix.contactsNotRequested(holder: holder)
            } else {
                contactsFix = SetupFix.contactsDenied(holder: holder)
            }
        }

        let (automationOk, automationStatus) = await automationProbe()

        let overallStatus: DiagnoseStatus = dbOk ? .ready : .needsSetup

        let automation: Capability
        if automationOk {
            automation = Capability(state: .supported)
        } else if let fix = SetupFix.automation(automationStatus, holder: holder) {
            automation = Capability(state: .permissionGated, fix: fix)
        } else if automationStatus == .messagesNotResponding {
            automation = Capability(state: .unverified, note: messagesNotRespondingNote)
        } else {
            automation = Capability(state: .unverified)
        }
        // The account is read through Automation, so without it the check
        // would stop on the same refusal, or wait on a prompt nobody sees.
        let accountStatus: IMessageAccountStatus = automationOk ? (await accountProbe() ?? .notChecked) : .notChecked
        let account = accountStatus.capability
        let sendBlockedByAccount = automationOk && accountStatus.blocksSending
        let send = sendBlockedByAccount
            ? Capability(state: .degraded, note: account.note, fix: account.fix, detail: CapabilityKey.imessageAccount.rawValue)
            : automation
        let sendFileGroup = automationOk && !sendBlockedByAccount
            ? Capability(
                state: .supported,
                note: "The server cannot verify group file routing before the send. Check the delivered_to and chat fields in the response.")
            : send

        let groupStart = await groupStartProbe()
        let permAccessibility = groupStart.accessibility
            ? Capability(state: .supported, detail: PermissionStatus.authorized.rawValue)
            : Capability(
                state: .permissionGated, note: accessibilityNote, fix: SetupFix.accessibility(holder: holder),
                detail: PermissionStatus.notDetermined.rawValue)
        let startGroup: Capability
        if !groupStart.macOSSupported {
            startGroup = Capability(state: .unavailable, note: GroupStartProblem.macOSUnsupported.message)
        } else if !groupStart.accessibility {
            startGroup = permAccessibility
        } else if !groupStart.spareDesktop {
            startGroup = Capability(state: .degraded, fix: GroupStartProblem.noSpareDesktop.message)
        } else {
            startGroup = send
        }

        let verifiedSend: Capability
        if !dbOk {
            verifiedSend = Capability(state: .permissionGated, fix: databaseFix)
        } else if automationOk {
            verifiedSend = Capability(state: .supported, detail: "db_reread")
        } else {
            verifiedSend = Capability(state: .degraded)
        }

        let attachmentsRead = dbOk
            ? Capability(state: .supported)
            : Capability(state: .permissionGated, fix: databaseFix)
        let attachmentsOffloaded = dbOk
            ? Capability(state: .degraded, note: offloadedNote, fix: offloadedFix)
            : Capability(state: .permissionGated)

        let permFullDisk: Capability
        switch dbStatus {
        case .accessible: permFullDisk = Capability(state: .supported)
        case .permissionDenied: permFullDisk = Capability(state: .permissionGated, fix: databaseFix)
        default: permFullDisk = Capability(state: .degraded, fix: databaseFix)
        }

        let permContacts: Capability
        if PermissionStatus.namesAvailable.contains(contactsStatus) {
            permContacts = Capability(state: .supported)
        } else if [.denied, .restricted, .notRequestedHeadless, .missingUsageDescription].contains(contactsStatus) {
            permContacts = Capability(state: .permissionGated, fix: contactsFix)
        } else {
            permContacts = Capability(state: .unverified)
        }

        let capabilities: [CapabilityKey: Capability] = [
            .sendTextDM: send,
            .sendTextGroup: send,
            .sendFileDM: send,
            .sendFileGroup: sendFileGroup,
            .startGroup: startGroup,
            .permAccessibility: permAccessibility,
            .verifiedSend: verifiedSend,
            .attachmentsRead: attachmentsRead,
            .attachmentsOffloaded: attachmentsOffloaded,
            .replyThreading: Capability(state: .unsupported),
            .tapbacks: Capability(state: .unsupported),
            .editUnsend: Capability(state: .unsupported),
            .liveInbox: liveInbox(lane: lane, watcherLive: liveInboxProbe()),
            .permFullDisk: permFullDisk,
            .permContacts: permContacts,
            .permAutomation: Capability(
                state: automation.state, note: automation.note, fix: automation.fix,
                detail: automationStatus.rawValue),
            .richBackend: Capability(state: .unavailable),
            .imessageAccount: account,
        ]

        return DiagnoseResult(
            version: Version.current,
            processID: ProcessInfo.processInfo.processIdentifier,
            status: overallStatus,
            database: .init(
                accessible: dbOk,
                status: dbStatus,
                path: (Database.defaultPath as NSString).abbreviatingWithTildeInPath,
                fix: databaseFix,
                features: features
            ),
            contacts: .init(
                authorized: contactsAuthorized,
                status: contactsStatus,
                loaded: contactsLoaded,
                fix: contactsFix
            ),
            capabilities: Dictionary(uniqueKeysWithValues: capabilities.map { ($0.key.rawValue, $0.value) }),
            assistantCalls: assistantCalls(),
            http: httpProbe(),
            power: power(sleep: sleepProbe(), keepAwake: keepAwakeProbe(), holder: holder)
        )
    }

    static let accessibilityNote =
        "Only starting a new group needs Accessibility. Everything else works without it."

    static let offloadedNote =
        "get_attachment cannot download a file that Messages keeps only in iCloud. It returns "
        + "attachment_offloaded, and retrying does not help unless its reply says a download started."
    static let offloadedFix =
        "If assistants need older attachments, keep them on this Mac: open the conversation in "
        + "Messages to download them, and turn off Optimize Mac Storage in System Settings -> "
        + "Apple Account -> iCloud."

    static let pollNote =
        "This connection never receives \(NewMessagesNotification.name). Call wait_for_messages to "
        + "block until a new message arrives, or poll get_messages_since with the next_rowid it returns."

    static func liveInbox(lane: ToolCallDispatch.Lane?, watcherLive: Bool) -> Capability {
        let detail: LiveInboxDetail = watcherLive ? .pollOnly : .watcherNotRunning
        guard case .legacyHTTP = lane else {
            return Capability(state: .unsupported, note: pollNote, detail: detail.rawValue)
        }
        guard watcherLive else {
            return Capability(
                state: .degraded,
                note: "The helper is not watching chat.db, so no notifications arrive. "
                    + "Poll get_messages_since until it can read the database again.",
                detail: detail.rawValue)
        }
        return Capability(
            state: .supported,
            note: "\(NewMessagesNotification.name) arrives on this session's SSE stream with max_rowid; "
                + "fetch the new rows with get_messages_since. late: true means every new row is "
                + "late-synced history.",
            detail: LiveInboxDetail.sessionSSE.rawValue)
    }

    static func power(sleep: SleepSettings, keepAwake: KeepAwake.State, holder: GrantHolder) -> DiagnoseResult.Power {
        let status: PowerStatus
        var fix: String? = nil
        if keepAwake.held || sleep.sleepDisabled == true || sleep.sleepMinutes == 0 {
            status = .staysAwake
        } else if let minutes = sleep.sleepMinutes {
            status = .idleSleep
            fix = idleSleepFix(minutes: minutes, keepAwake: keepAwake, holder: holder)
        } else {
            status = .unknown
        }
        return DiagnoseResult.Power(
            status: status, sleepMinutes: sleep.sleepMinutes, sleepDisabled: sleep.sleepDisabled,
            keepAwake: keepAwake.requested, assertionHeld: keepAwake.held, fix: fix)
    }

    static let turnOffAutomaticSleep =
        "turn off automatic sleep in System Settings -> Energy (Battery -> Options on a laptop)."

    static func idleSleepFix(minutes: Int, keepAwake: KeepAwake.State, holder: GrantHolder) -> String {
        let problem = "This Mac sleeps after \(minutes) minutes without activity, and iMessage Max "
            + "answers nothing and sees no new messages while it sleeps. "
        if keepAwake.requested {
            return problem + "Keep this Mac awake is on, but macOS refused its power assertion, so "
                + turnOffAutomaticSleep
        }
        switch holder {
        case .app:
            return problem + "Open iMessage Max and turn on Keep this Mac awake, or " + turnOffAutomaticSleep
        case .executable:
            return problem + "To keep it awake, " + turnOffAutomaticSleep
        }
    }
}
