import Foundation
import IMessageMaxContract
import MCP

enum ServerStartup {
    static func announce(
        transport: String,
        resolver: ContactResolver,
        contactsPolicy: ContactsAccessPolicy.Override
    ) {
        Log.info("\(StartupFailure.startedMarker)\(Version.current) pid=\(getpid()) transport=\(transport)")

        let (dbOk, dbStatus) = Database.checkAccess()
        if !dbOk {
            Log.info("Database: \(dbStatus)")
            if dbStatus == .permissionDenied {
                Log.info(DiagnoseTool.fullDiskAccessFix())
            }
        }

        let policy = ContactsAccessPolicy.resolve(
            flag: contactsPolicy,
            environment: ProcessInfo.processInfo.environment,
            isTTY: ContactsAccessPolicy.stdinIsTTY
        )
        Task {
            await resolver.requestAccessIfAllowed(policy: policy)
            let contacts = await resolver.status()
            Log.info("Contacts: authorization=\(contacts.authorization) handles=\(contacts.handleCount)")
        }
    }

    static func runStdio(contactsPolicy: ContactsAccessPolicy.Override) async throws {
        let resolver = ContactResolver()
        // --direct is for development: its Automation answer stays in memory,
        // so it never touches the installed helper's.
        let access = MessagesAccess(memory: AutomationMemory(folder: nil))
        let arrivals = MessageArrivals()
        let watcher = MessageWatcher(databasePath: Database.defaultPath, onReset: arrivals.reset) { arrivals.rowsArrived(maxRowid: $0.maxRowid) }
        let catalog = ToolCatalog(database: Database(), resolver: resolver, access: access, arrivals: arrivals)
        announce(transport: "stdio", resolver: resolver, contactsPolicy: contactsPolicy)
        watcher.start()
        defer { watcher.stop() }
        try await serveStdio(base: StdioTransport(), catalog: catalog)
    }

    static func serveStdio(base: any Transport, catalog: ToolCatalog) async throws {
        let server = await Version.makeServer(catalog: catalog)
        let stdio = DualEraStdio(base: base, catalog: catalog)
        do {
            try await stdio.start(server: server)
        } catch {
            // Releases the base transport, which on the socket lane holds
            // the connection's fd.
            await stdio.stop()
            throw error
        }
        do {
            try await server.waitUntilFinished()
        } catch {
            await stdio.stop()
            throw error
        }
        await stdio.drain()
    }

    static func runHTTP(
        host: String, port: Int, accessToken: AccessToken, contactsPolicy: ContactsAccessPolicy.Override,
        socketOverride: String?, supportFolder: URL, stop: GracefulStop, update: UpdateWatcher? = nil
    ) async throws {
        let resolver = ContactResolver()
        let access = MessagesAccess(memory: AutomationMemory(folder: supportFolder))
        let (newRows, newRowsSink) = AsyncStream<MessageWatcher.NewRows>.makeStream()
        let arrivals = MessageArrivals()
        let watcher = MessageWatcher(databasePath: Database.defaultPath, onReset: arrivals.reset) { rows in
            arrivals.rowsArrived(maxRowid: rows.maxRowid)
            newRowsSink.yield(rows)
        }
        let listenerState = HTTPListenerState()
        let keepAwake = KeepAwake(folder: supportFolder)
        keepAwake.start()
        defer { keepAwake.stop() }
        let catalog = ToolCatalog(
            database: Database(), resolver: resolver, access: access, liveInbox: { watcher.isLive },
            http: { listenerState.diagnosis(port: port) }, keepAwake: keepAwake, arrivals: arrivals,
            reservations: SendReservations(folder: supportFolder)
        )
        // One drain for every lane. HTTP starts it, on SIGTERM, SIGUSR1 or an
        // update, and both lanes then have the same bound.
        let (draining, drainSink) = AsyncStream<Void>.makeStream()
        let startDrain: @Sendable () -> Void = {
            arrivals.drain()
            drainSink.finish()
        }
        let transport = HTTPTransport(
            host: host,
            port: port,
            accessToken: accessToken,
            catalog: catalog,
            setupPermissions: SetupPermissionService(resolver: resolver, access: access),
            listenerState: listenerState,
            onDrain: startDrain
        )

        // Returns once the port listens, or once it is known to be taken. A
        // taken port keeps the helper up: it serves the socket and retries
        // the bind, instead of exiting into a launchd relaunch loop (088 #10).
        let bind: BindOutcome
        do {
            bind = try await transport.connect()
        } catch {
            Log.error("\(StartupFailure.marker)cannot listen on \(host):\(port): \(error)")
            throw error
        }
        stop.onStop { Task { await transport.beginStop() } }
        let listener = await startSocketSupervisor(override: socketOverride, catalog: catalog)
        let socketDrain = Task {
            for await _ in draining {}
            await listener?.drain(within: HTTPTransport.maximumGracefulShutdownDuration)
        }
        let httpState = bind == .listening ? "" : " http=port_in_use"
        announce(transport: "http addr=\(host):\(port)\(httpState)", resolver: resolver, contactsPolicy: contactsPolicy)
        if let update {
            // launchd names the job in XPC_SERVICE_NAME, so a test variant
            // compares its own plist.
            if let warning = AgentDefinitionCheck.staleRegistrationWarning(
                executablePath: update.path, label: ProcessInfo.processInfo.environment["XPC_SERVICE_NAME"],
                supportFolder: supportFolder)
            {
                Log.warning(warning)
            }
            // An update that replaces this binary stops the helper when it is
            // idle, and the exit code makes launchd start the new one, with
            // or without the companion running (088 #19).
            update.start(onPending: { arrivals.updatePending($0) }) { Task { await transport.beginStop() } }
        }
        defer { update?.stop() }

        Task {
            for await rows in newRows {
                await transport.notifyNewMessages(maxRowid: rows.maxRowid, late: rows.late)
            }
        }
        watcher.start()
        defer { watcher.stop() }
        let ended: Result<Void, any Error>
        do {
            ended = .success(try await transport.waitForTermination())
        } catch {
            ended = .failure(error)
        }
        // HTTP can also end by failing, with no drain started.
        startDrain()
        await socketDrain.value
        try ended.get()
    }

    /// Starts the socket every stdio bridge connects to, and keeps it
    /// listening (`SocketSupervisor`). Each connection is its own dual-era
    /// session over the shared catalog.
    ///
    /// Best effort: a socket problem logs one warning, and HTTP keeps
    /// serving. The helper runs under launchd KeepAlive, so a helper that
    /// exited over its socket would restart into the same problem in a loop
    /// and take HTTP down with it. nil only when the path itself is unusable.
    static func startSocketSupervisor(override: String?, catalog: ToolCatalog) async -> SocketSupervisor? {
        let socket: SocketPath
        do throws(SocketSetupError) {
            socket = try SocketPath.resolve(override: override)
        } catch {
            Log.warning("Serving HTTP only; stdio bridges cannot connect. \(error)")
            return nil
        }
        return await SocketSupervisor.start(at: socket) { transport in
            do {
                try await serveStdio(base: transport, catalog: catalog)
            } catch {
                Log.warning("socket session ended: \(error)")
            }
        }
    }
}
