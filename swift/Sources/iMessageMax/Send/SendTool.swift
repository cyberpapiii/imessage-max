import Foundation
import IMessageMaxContract
import MCP

struct SendTool: Sendable {
    private let reservations: SendReservations?
    private let runner: any ScriptRunning
    private let groupStarter: (any GroupStarting)?
    private let verifier: SendVerifier
    private let sendResolver: SendResolver
    private let accountStatus: IMessageAccountProbe

    init(
        db: Database = Database(),
        resolver: ContactResolver,
        runner: any ScriptRunning,
        groupStarter: (any GroupStarting)? = nil,
        verifier: SendVerifier? = nil,
        reservations: SendReservations? = nil,
        accountStatus: @escaping IMessageAccountProbe = { nil }
    ) {
        self.reservations = reservations
        self.runner = runner
        self.groupStarter = groupStarter
        self.verifier = verifier ?? SendVerifier(db: db)
        self.sendResolver = SendResolver(db: db, resolver: resolver)
        self.accountStatus = accountStatus
    }

    static func definition(db: Database, resolver: ContactResolver, access: MessagesAccess, reservations: SendReservations? = nil) -> ToolDefinition {
        let tool = SendTool(
            db: db, resolver: resolver, runner: LiveScriptRunner(access: access),
            groupStarter: LiveGroupStarter(access: access),
            reservations: reservations, accountStatus: { await MessagesAccess.offPool { access.account.status() } })

        return ToolDefinition(
            name: "send",
            description: """
                Send a message or file to a person, an existing chat, or a new group.

                Prefer 'chat_id' when the exact thread matters.
                Use 'to' when it is fine to start from a person.
                chat_id is the exact target for tool calls. When you talk to the user, name the destination by the returned chat.name or the recipient names.

                The status field of a text send takes one of these values:
                  confirmed: an outbound row with error=0 appeared in chat.db within the verification window (about 1 s). This is not a delivery receipt.
                  uncertain: no row appeared within the polling window, either after Messages accepted the send or after Messages failed or timed out once the send had begun (then disposition is may_have_completed and error says what Messages reported). The message may have been sent. Follow up with get_messages before any resend.
                  mismatch: the row appeared in a different chat than the intended one. Alert the user, and do not treat it as success.
                  failed_delivery: the row appeared with a recorded delivery error. The message was NOT delivered.
                  partial_failure: some payloads were dispatched before a later one failed. The message field names them. Never retry the whole call blindly.
                  sent: verification was unavailable because the database could not be read. The only evidence is that the transport accepted the send.
                Every response also includes disposition (completed, not_started, or may_have_completed) and retry_safe.
                retry_safe=true means a retry cannot duplicate the message, because nothing reached Messages or chat.db shows that the row failed.
                retry_safe=false means you must not resend blindly. Check with get_messages first.
                A send runs immediately when the destination is exact. An ambiguous destination returns status 'ambiguous' and sends nothing: a name that matches more than one number or email, even of one contact. A name that matches exactly one number or email in Contacts is exact, and so is a phone number or email, even when Messages has no conversation with it yet; then the send starts one and message names the handle. To start a first conversation by name, the name must be the contact's full name; a partial name returns 'ambiguous' with the candidate. Invalid input returns status 'failed' and sends nothing. A file transfer may return 'pending_confirmation' while Messages.app finishes the transfer. When text was sent with that file, text_status reports the text's own result (confirmed or uncertain).
                To start a new group, pass 'participants' with start_new_group: true and a text. The tool types the message into Messages on a desktop that is not showing, checks the people and the text there, and presses Return once. It takes about 5 seconds, and needs Accessibility (diagnose's start_group has the state and the fix). If a group with exactly these people exists, the message goes there instead. A new group is hard to take back, so be sure the user wants one with exactly these people.
                With 'to', the tool sends through the person's existing 1:1 chat (iMessage, SMS or RCS, the one with the newest message) and reports that chat. Only a person with no 1:1 chat yet is sent to over iMessage, or over SMS when Messages has no iMessage account turned on but SMS is. With no account that can send, the send fails with disposition not_started; diagnose's imessage_account has the fix.
                """,
            inputSchema: InputSchema.object(
                properties: [
                    "to": .string(description: "Contact name, phone number, or email. find_contact lists a contact's numbers and emails."),
                    "chat_id": .string(description: "Existing chat ID. Use it for groups or to resolve an ambiguous recipient."),
                    "participants": .array(
                        description: "The people in a group chat, leaving out the user: names, phone numbers or emails, at least two. Sends to the group that holds exactly these people. If several groups fit, or a name fits several contacts, nothing is sent and the reply lists the choices. If no group has exactly these people, nothing is sent unless start_new_group is true.",
                        items: .string(description: "Contact name, phone number, or email")
                    ),
                    "start_new_group": .boolean(description: "With participants: start a new group when none has exactly these people. Needs text. Send files afterwards to the returned chat_id. A name must fit one number or email."),
                    "text": .string(description: "Message content to send"),
                    "file_paths": .array(
                        description: "Local file paths to send as attachments. With text, the tool sends the files first and the text last.",
                        items: .string(description: "Absolute local file path, or a path that starts with ~/")
                    ),
                    "idempotency_key": .string(description: "Optional fresh random UUID per send intent on the shared helper. Reuse blocks dispatch for at least 24h, even after errors. Check history before any new attempt. Unavailable in --direct."),
                    "confirm": .boolean(description: "Deprecated. The tool accepts it for compatibility and ignores it. Sends need no confirmation. The tool refuses an ambiguous destination with status 'ambiguous' and verifies results after sending."),
                ],
                constraints: [
                    ["oneOf": [["required": ["to"]], ["required": ["chat_id"]], ["required": ["participants"]]]],
                    ["anyOf": [["required": ["text"]], ["required": ["file_paths"]]]]
                ]
            ),
            outputSchema: OutputSchema.object(
                ["status": "string", "disposition": "string", "retry_safe": "boolean"],
                choices: ["status": SendStatus.allCases.map(\.rawValue),
                          "disposition": DeliveryDisposition.allCases.map(\.rawValue)]),
            annotations: Tool.Annotations(
                title: "Send Message",
                readOnlyHint: false,
                destructiveHint: false,
                idempotentHint: false,
                openWorldHint: true
            )
        ) { args in
            try await tool.execute(args: args)
        }
    }

    func execute(args: [String: Value]?) async throws -> [Tool.Content] {
        func invalid(_ reason: String) -> ToolFailure {
            ToolFailure(code: "failed", body: SendResponse.error(reason))
        }
        guard ["to", "chat_id", "participants"].filter({ args?[$0] != nil }).count == 1 else {
            throw invalid("Provide exactly one destination: 'to', 'chat_id' or 'participants'.")
        }
        for key in ["to", "chat_id", "text"] {
            if let value = args?[key], value.stringValue == nil { throw invalid("'\(key)' must be a string.") }
        }
        let destination: SendDestination
        if let value = args?["participants"] {
            let people = value.arrayValue?.compactMap(\.stringValue)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty } ?? []
            guard people.count == value.arrayValue?.count, (2...50).contains(people.count) else {
                throw invalid("'participants' must be an array of 2 to 50 names, numbers or emails. For one person, use 'to'.")
            }
            if let value = args?["start_new_group"], value.boolValue == nil {
                throw invalid("'start_new_group' must be true or false.")
            }
            destination = .group(people, startNew: args?["start_new_group"]?.boolValue == true)
        } else if let chatId = args?["chat_id"]?.stringValue {
            destination = .chatId(chatId)
        } else {
            destination = .recipient(args?["to"]?.stringValue ?? "")
        }
        var paths: [String]?
        if let value = args?["file_paths"] {
            guard let entries = value.arrayValue else { throw invalid("'file_paths' must be an array of paths.") }
            paths = try entries.map { entry in
                guard let path = entry.stringValue, !path.isEmpty else {
                    throw invalid("Every 'file_paths' entry must be a nonempty path.")
                }
                return path
            }
        }
        if let raw = args?["idempotency_key"] {
            guard let value = raw.stringValue, let key = UUID(uuidString: value) else {
                throw invalid("idempotency_key must be a UUID.")
            }
            guard let reservations else { throw invalid("Keyed sends require the shared helper.") }
            try Task.checkCancellation()
            switch await reservations.claim(key) {
            case .reserved: break
            case .duplicate:
                throw ToolFailure(code: "duplicate_send", body: SendResponse.blockedKey(
                    "This send key was already reserved. No new send was made."))
            case .unavailable:
                throw ToolFailure(code: "reservation_unavailable", body: SendResponse.blockedKey(
                    "Could not establish a unique reservation. No new send was made."))
            }
            try Task.checkCancellation()
        }
        let response = await explainingAccount(send(
            to: destination,
            text: args?["text"]?.stringValue,
            filePaths: paths
        ))
        if response.status.isError {
            throw ToolFailure(code: response.status.rawValue, body: response)
        }
        return [.plainText(try FormatUtils.encodeJSON(response))]
    }

    /// A send that Messages took but chat.db does not confirm, or shows as
    /// failed, most often means iMessage is signed out, which nobody sees
    /// while Messages runs hidden.
    func explainingAccount(_ response: SendResponse) async -> SendResponse {
        guard [.uncertain, .failedDelivery].contains(response.status),
              let status = await accountStatus(),
              status.blocksSending || status == .connecting
        else { return response }
        return response.adding(
            note: "Messages reports its iMessage account as \(status.rawValue), which may be why. "
                + (status.capability.fix ?? "Run diagnose again in a minute."))
    }

    private func send(
        to destination: SendDestination,
        text: String?,
        filePaths: [String]?
    ) async -> SendResponse {
        let payloads: [SendPayload]
        switch SendPayload.build(text: text, filePaths: filePaths) {
        case .success(let built):
            payloads = built
        case .failure(let message):
            return .error(message)
        }


        let resolved: ResolvedSendTarget
        switch await sendResolver.resolve(destination) {
        case .success(let target):
            resolved = target
        case .newGroup(let group):
            return await start(group, with: payloads)
        case .failure(let errorMsg):
            return .error(errorMsg)
        case .ambiguous(let candidates, let reason):
            return .ambiguous(candidates: candidates, reason: reason)
        }
        if let invalid = resolved.target.validationError {
            return .error(ClientErrorMessages.sanitized(invalid))
        }
        let response = await deliver(payloads, to: resolved)
        guard resolved.handleIsNew, let handle = resolved.recipientHandle else { return response }
        return response.adding(note: "Messages had no conversation with \(handle) before this send.")
    }

    private func start(_ group: NewGroup, with payloads: [SendPayload]) async -> SendResponse {
        guard payloads.count == 1, case .text(let text) = payloads[0] else {
            return .error("A new group starts with a text and no files. Send the text first, then the files to the chat_id in the reply.")
        }
        guard let groupStarter else { return .error(GroupStartProblem.macOSUnsupported.message) }
        guard let baseline = try? verifier.baseline() else {
            return .error("Cannot read chat.db to check a new group, so nothing was sent. Run diagnose.")
        }
        var transportError: String? = nil
        if case .failure(let failure) = await groupStarter.start(
            handles: group.handles, text: text,
            watchForRecord: { [verifier] in
                let last = try? verifier.baseline()
                return {
                    guard let last else { return false }
                    return verifier.hasRecord(handles: group.handles, afterRowId: last, expectedText: text)
                }
            }) {
            transportError = ClientErrorMessages.sanitized(failure.error)
            guard failure.disposition == .mayHaveCompleted else { return .error(transportError ?? "") }
        }
        guard let (result, chatId) = try? await verifier.verifyNewGroup(
            handles: group.handles, afterRowId: baseline, expectedText: text)
        else {
            return .uncertain(deliveredTo: group.names, chat: nil, transportError: transportError)
        }
        var chat: ChatReference? = nil
        if let chatId { chat = await sendResolver.reference(to: chatId) }
        let started = "This started a new group with \(group.names.joined(separator: ", "))."
        switch result {
        case .confirmed(let guid):
            return SendResponse.confirmed(
                guid: guid, deliveredTo: group.names, chat: chat, transportError: transportError).adding(note: started)
        case .failedDelivery(let guid, let errorCode):
            return SendResponse.failedDelivery(
                guid: guid, errorCode: errorCode, deliveredTo: group.names, chat: chat,
                note: started + " Send to its chat_id, not to a new group.")
        case .mismatch(let actualChatId):
            return .mismatch(intendedChat: nil, actualChatId: actualChatId, deliveredTo: group.names)
        case .notFound:
            return .uncertain(deliveredTo: group.names, chat: nil, transportError: transportError)
        }
    }

    private func deliver(_ payloads: [SendPayload], to resolved: ResolvedSendTarget) async -> SendResponse {
        let verifiedIndex: Int? = {
            guard case .text? = payloads.last else { return nil }
            return payloads.count - 1
        }()
        var verificationBaseline: Int64? = nil
        /// The error of a final text that failed after the send began. Such a
        /// text may be in chat.db, so it is verified like any other.
        var textTransportError: String? = nil

        var pendingMessages: [String] = []
        for (index, payload) in payloads.enumerated() {
            if Task.isCancelled {
                let cancelled = "The send was cancelled before \(payload.clientDescription) was dispatched."
                if index == 0 {
                    return .error(cancelled)
                }
                return .partialFailure(
                    sentDescriptions: payloads.prefix(index).map(\.clientDescription),
                    failedDescription: payload.clientDescription,
                    error: cancelled,
                    deliveredTo: resolved.deliveredTo,
                    chat: resolved.chat,
                    disposition: .notStarted
                )
            }
            if index == verifiedIndex {
                verificationBaseline = try? verifier.baseline()
            }
            guard case .failure(let failure) = await runner.send(payload, to: resolved.target) else {
                continue
            }
            let errorText = ClientErrorMessages.sanitized(failure.error)
            if failure.error.isSoftTransferOutcome {
                pendingMessages.append(errorText)
                continue
            }
            if index == verifiedIndex, failure.disposition == .mayHaveCompleted, verificationBaseline != nil {
                textTransportError = errorText
                continue
            }
            if index == 0 {
                return .error(errorText, disposition: failure.disposition)
            }
            return .partialFailure(
                sentDescriptions: payloads.prefix(index).map(\.clientDescription),
                failedDescription: payload.clientDescription,
                error: errorText,
                deliveredTo: resolved.deliveredTo,
                chat: resolved.chat,
                disposition: failure.disposition
            )
        }

        let pendingNote = pendingMessages.isEmpty ? nil : pendingMessages.joined(separator: " ")

        guard let verifiedIndex, case .text(let expectedText) = payloads[verifiedIndex],
              let verificationBaseline else {
            if let pendingNote {
                return .pending(pendingNote, deliveredTo: resolved.deliveredTo, chat: resolved.chat)
            }
            return .sent(deliveredTo: resolved.deliveredTo, chat: resolved.chat)
        }

        let verification: VerificationResult
        do {
            verification = try await verifier.verify(
                intendedChatId: resolved.target.chatId,
                handle: resolved.recipientHandle,
                afterRowId: verificationBaseline,
                expectedText: expectedText
            )
        } catch {
            if let textTransportError {
                if verifiedIndex == 0 {
                    return .error(textTransportError, disposition: .mayHaveCompleted)
                }
                return .partialFailure(
                    sentDescriptions: payloads.prefix(verifiedIndex).map(\.clientDescription),
                    failedDescription: payloads[verifiedIndex].clientDescription,
                    error: textTransportError,
                    deliveredTo: resolved.deliveredTo,
                    chat: resolved.chat,
                    disposition: .mayHaveCompleted
                )
            }
            if let pendingNote {
                return .pending(pendingNote, deliveredTo: resolved.deliveredTo, chat: resolved.chat)
            }
            return .sent(deliveredTo: resolved.deliveredTo, chat: resolved.chat)
        }

        switch verification {
        case .confirmed(let guid):
            if let pendingNote {
                return .pending(
                    pendingNote, deliveredTo: resolved.deliveredTo, chat: resolved.chat,
                    text: .confirmed(guid: guid)
                )
            }
            return .confirmed(
                guid: guid, deliveredTo: resolved.deliveredTo, chat: resolved.chat,
                transportError: textTransportError
            )
        case .notFound:
            if let pendingNote {
                return .pending(
                    pendingNote, deliveredTo: resolved.deliveredTo, chat: resolved.chat,
                    text: .notFound, textTransportError: textTransportError
                )
            }
            return .uncertain(
                deliveredTo: resolved.deliveredTo, chat: resolved.chat,
                transportError: textTransportError
            )
        case .mismatch(let actualChatId):
            return .mismatch(
                intendedChat: resolved.chat,
                actualChatId: actualChatId,
                deliveredTo: resolved.deliveredTo,
                note: pendingNote
            )
        case .failedDelivery(let guid, let errorCode):
            return .failedDelivery(
                guid: guid, errorCode: errorCode,
                deliveredTo: resolved.deliveredTo, chat: resolved.chat,
                otherPayloadsDispatched: payloads.count > 1,
                note: pendingNote
            )
        }
    }
}
