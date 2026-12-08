#if os(macOS)
import AppKit
import ServiceManagement
import notify
import MacBlockerCore
import MacBlockerWebUI
import VaultActivityCore
import VaultClassifierApp

/// Process-level lifecycle owner for the macOS app.
///
/// Hosting the web-app bridge hub here (rather than inside a SwiftUI view) keeps
/// it alive for the whole app session: it survives closing the editor window,
/// and registering the app as a login item makes it relaunch at login. Surviving
/// an explicit Quit or a crash would require a launchd agent — that is a
/// separate, later step.
open class BlockerAppDelegate: NSObject, NSApplicationDelegate {
    public override init() { super.init() }

    /// Retains the running MCP server for the app session.
    private var mcpServer: VaultMCPHTTPServer?
    private var mcpStartRetry: DispatchWorkItem?
    private var isShuttingDown = false
    private var deferredQuit: DeferredApplicationQuit?

    /// Records app-usage time into the local Activity log (opt-in per category).
    private var activityRecorder: ActivityRecorderService?

    /// Another running copy of this app: same bundle id, or — for a
    /// development binary without a bundle — the same executable.
    static func otherRunningCopy() -> NSRunningApplication? {
        let me = NSRunningApplication.current
        let myPath = me.executableURL?.resolvingSymlinksInPath().path
        return NSWorkspace.shared.runningApplications.first { app in
            guard app.processIdentifier != me.processIdentifier else { return false }
            if let id = me.bundleIdentifier { return app.bundleIdentifier == id }
            return myPath != nil && app.executableURL?.resolvingSymlinksInPath().path == myPath
        }
    }

    open func applicationDidFinishLaunching(_ notification: Notification) {
        if CommandLine.arguments.contains("--unregister-login-item") {
            unregisterLoginItemForUninstall()
            NSApp.terminate(nil)
            return
        }

        // Only one Mac Vault runs (owner 2026-09-26): a second copy brings the
        // running one forward and quits — it never joins it.
        if let running = Self.otherRunningCopy() {
            running.activate()
            NSApp.terminate(nil)
            return
        }

        // Mac Vault hosts the authenticated local hub on loopback.
        ConnectionHub.shared.start()

        // The Vault Classifier is a component of this app. Starting its tagging
        // service here — not when its page is first opened — keeps tags flowing
        // to the browser for the whole session, including after the window is
        // closed (the process stays alive; see below). Mac Vault's ConnectionHub
        // (started above) is the sole hub host; the classifier never hosts, it
        // only joins as a client (see SharedHubClient).
        MainActor.assumeIsolated {
            VaultClassifierPage.shared.nativeText = { key, fallback in
                VaultNativeLanguage.text(key, fallback: fallback)
            }
            VaultClassifierPage.shared.start()
        }

        // App blocking runs for the whole session, window open or not; only
        // quitting the app stops it.
        MainActor.assumeIsolated { MacEnforcementBridge.shared.start() }
        registerDevelopmentCloseWindowsTrigger()

        // The floating quick-add "+" (off by default; follows the editor's switch).
        MainActor.assumeIsolated { QuickAddPanel.shared.reload() }

        // The Activity log records app-usage time (native) and browser activity
        // (flushed by the extension over the hub). One store is shared by the
        // recorder and the hub; each category records only while enabled (default
        // off), and the store is the backstop.
        let activityStore = ActivityStore.standard()
        ConnectionHub.shared.activityStore = activityStore
        MainActor.assumeIsolated {
            ActivityPage.shared.configure(
                store: activityStore,
                recordWatchedFacts: { keys in
                    MainActor.assumeIsolated { WatchedFactsRecorder.record(keys: keys, in: activityStore) }
                },
                collection: ActivityCollectionBridge(
                    state: { MainActor.assumeIsolated { VaultClassifierPage.shared.collectionState() } },
                    setRecord: { id, record in MainActor.assumeIsolated { VaultClassifierPage.shared.setCollectionRecord(platformID: id, record: record) } },
                    setKeep: { id, days in MainActor.assumeIsolated { VaultClassifierPage.shared.setCollectionKeep(platformID: id, days: days) } },
                    clear: { id in MainActor.assumeIsolated { VaultClassifierPage.shared.clearCollectedData(platformID: id) } },
                    tagTree: { MainActor.assumeIsolated { VaultClassifierPage.shared.tagTree() } }
                )
            )
        }
        let activityRecorder = ActivityRecorderService(store: activityStore, maxStepSeconds: 4)
        MainActor.assumeIsolated { MacEnforcementBridge.shared.activityRecorder = activityRecorder }
        self.activityRecorder = activityRecorder

        // A just-quit app can still be releasing its secret or local port.
        // Retry instead of leaving this app session without an MCP endpoint.
        // The endpoint is never opened until its bearer token is available.
        startMCPWhenReady(activityStore: activityStore)

        // Relaunch at login so tag blocking (and the hub) resume after a reboot
        // without the user reopening the app — otherwise protection silently
        // stays off until they do. Production, bundled builds only; a user can
        // still turn it off in System Settings ▸ Login Items.
        registerLoginItem()
    }

    private func startMCPWhenReady(activityStore: ActivityStore) {
        guard !isShuttingDown, mcpServer == nil else { return }
        guard let token = LocalHubAuthentication.mcpBearerToken() else {
            let retry = DispatchWorkItem { [weak self] in
                self?.startMCPWhenReady(activityStore: activityStore)
            }
            mcpStartRetry?.cancel()
            mcpStartRetry = retry
            DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: retry)
            return
        }
        mcpStartRetry?.cancel()
        mcpStartRetry = nil
        let server = VaultMCPHTTPServer.vault(
            token: token,
            additionalTools: ClassifierMCPTools.tools() + ExtensionMCPTools.tools()
                + LinkMCPTools.tools() + ActivityMCPTools.tools(store: activityStore)
        )
        server.start()
        mcpServer = server
        MCPConnectorRegistry.shared.authTokenProvider = { LocalHubAuthentication.mcpBearerToken() }
        MCPConnectorRegistry.isLaunchAutoConnectEnabled = true
        MCPConnectorRegistry.shared.applyDefaultConnections()
    }

    /// Keep the process — and therefore the hub — running after the last editor
    /// window is closed.
    open func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    /// Warn before quitting while web-app bridge links are active: quitting
    /// disconnects this client, so linked browsers will see this Mac as offline and shared
    /// changes won't sync until the app is reopened.
    open func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        MainActor.assumeIsolated {
            let quit = deferredQuit ?? DeferredApplicationQuit()
            deferredQuit = quit
            return quit.request(confirm: {
                guard ConnectionHub.shared.activeClusterCount() > 0 else { return true }
                let alert = NSAlert()
                alert.messageText = VaultNativeLanguage.text("native.quitLinked.title", fallback: "Quit Vault and disconnect linked groups?")
                alert.informativeText = VaultNativeLanguage.text("native.quitLinked.body", fallback: "You have linked groups. Quitting disconnects Vault, so linked browsers will show this Mac as offline and shared changes won't sync until you reopen the app.")
                alert.addButton(withTitle: VaultNativeLanguage.text("native.quit", fallback: "Quit"))
                alert.addButton(withTitle: VaultNativeLanguage.text("native.cancel", fallback: "Cancel"))
                let accepted = alert.runModal() == .alertFirstButtonReturn
                return accepted
            }, prepare: { [self] in
                await resolveUnsavedClassifierChanges()
            }, shutdown: { [self] in
                isShuttingDown = true
                mcpStartRetry?.cancel()
                mcpStartRetry = nil
                mcpServer?.stop()
                MacEnforcementBridge.shared.stop()
                activityRecorder?.stop()
                ConnectionHub.shared.stop()
                RuleAIService.shared.shutdown()
                await VaultClassifierPage.shared.shutdown()
                await RuleAIService.shared.shutdownAndWait()
            }, reply: { sender.reply(toApplicationShouldTerminate: $0) })
        }
    }

    @MainActor
    private func resolveUnsavedClassifierChanges() async -> Bool {
        let page = VaultClassifierPage.shared
        while let status = page.beginShutdownIfPublished() {
            let alert = NSAlert()
            alert.messageText = VaultNativeLanguage.text("native.unsaved.quitTitle", fallback: "Save changes before quitting Vault?")
            alert.informativeText = VaultNativeLanguage.text("native.unsaved.quitBody", fallback: "Some changes haven’t been saved. Retry saving them, discard them and quit, or cancel to keep Vault open.")
                + (page.localizedStorageIssue(page.storageActionIssue ?? status.issue).map { "\n\n" + $0 } ?? "")
            alert.addButton(withTitle: VaultNativeLanguage.text("native.unsaved.retry", fallback: "Retry"))
            alert.addButton(withTitle: VaultNativeLanguage.text("native.unsaved.discardQuit", fallback: "Discard & Quit"))
            alert.addButton(withTitle: VaultNativeLanguage.text("native.cancel", fallback: "Cancel"))
            switch alert.runModal() {
            case .alertFirstButtonReturn:
                page.retryStoragePublication(generation: status.generation)
            case .alertSecondButtonReturn:
                guard await page.discardStoragePublication(generation: status.generation) else { continue }
            default:
                return false
            }
        }
        return true
    }

    /// DEVELOPMENT BUILDS ONLY (test scaffolding). Posting
    /// `notifyutil -p com.adamancia.vault.development.close-windows` closes the
    /// app's titled windows exactly as the user closing them would, so a remote
    /// test host can prove the app keeps working with its window closed —
    /// without screen-automation permissions. Never registered in production.
    private var closeWindowsToken: Int32 = 0
    private func registerDevelopmentCloseWindowsTrigger() {
        guard VaultRuntimeEnvironment.current == .development else { return }
        notify_register_dispatch("com.adamancia.vault.development.close-windows", &closeWindowsToken, .main) { _ in
            MainActor.assumeIsolated {
                for window in NSApp.windows where window.isVisible && window.styleMask.contains(.titled) {
                    window.performClose(nil)
                }
            }
        }
    }

    open func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated { MacEnforcementBridge.shared.stop() }
        activityRecorder?.stop()
        MainActor.assumeIsolated { VaultClassifierPage.shared.flushPendingWrites() }
        ConnectionHub.shared.stop()
    }

    /// Registers the app as a login item so the hub is back after a reboot.
    private func registerLoginItem() {
        guard VaultRuntimeEnvironment.current == .production else { return }
        do {
            if SMAppService.mainApp.status != .enabled { try SMAppService.mainApp.register() }
        } catch {
            // Non-fatal: an un-bundled dev build cannot register, and the user
            // may have overridden the item in System Settings ▸ Login Items.
            NSLog("[Mac Vault] login-item registration failed: \(error)")
        }
    }

    private func unregisterLoginItemForUninstall() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            NSLog("[Mac Vault] uninstall login-item unregister failed: \(error)")
        }
    }
}
#endif
