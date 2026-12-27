import AppKit
import Foundation
@testable import Lino
import Network
import SwiftData
import SwiftUI
import Testing
import WebKit

@Suite(.serialized)
@MainActor
struct NavigationRecoveryTests {
    @Test(arguments: ["", " \t\n", "https://example.com/"])
    func addressBarDismissesBlankOrUnchangedInputWithoutNavigating(_ input: String) {
        let launcher = LauncherViewModel()
        let staleSuggestion = LauncherSuggestion(type: .suggestedQuery, title: "Stale") {
            Issue.record("Blank or unchanged input must not run a suggestion")
        }
        launcher.suggestions = [staleSuggestion]
        launcher.focusedElement = staleSuggestion.id
        var dismissCount = 0

        launcher.submitAddressBarInput(
            input,
            initialURL: "https://example.com/",
            onNavigate: { _ in Issue.record("Unexpected navigation") },
            onDismiss: { dismissCount += 1 }
        )

        #expect(dismissCount == 1)
    }

    @Test func addressBarNavigatesWhenReturnBeatsSuggestionUpdates() {
        let launcher = LauncherViewModel()
        launcher.currentText = " example.org "
        let staleSuggestion = LauncherSuggestion(type: .suggestedQuery, title: "Stale") {
            Issue.record("Return must not run a suggestion for an older query")
        }
        launcher.suggestions = [staleSuggestion]
        launcher.focusedElement = staleSuggestion.id
        var submittedInput: String?
        var dismissCount = 0

        launcher.submitAddressBarInput(
            " example.org ",
            initialURL: "https://example.com/",
            onNavigate: { submittedInput = $0 },
            onDismiss: { dismissCount += 1 }
        )

        #expect(submittedInput == "example.org")
        #expect(dismissCount == 1)
    }

    @Test func addressBarStillExecutesFocusedSuggestionForCurrentInput() throws {
        let modelContainer = try ModelConfiguration.createLinoContainer(isPrivate: true)
        let modelContext = ModelContext(modelContainer)
        let launcher = LauncherViewModel()
        launcher.configure(
            tabManager: TabManager(
                modelContainer: modelContainer,
                modelContext: modelContext,
                mediaController: MediaController(),
                startBackgroundMaintenance: false
            ),
            historyManager: HistoryManager(modelContainer: modelContainer, modelContext: modelContext),
            downloadManager: DownloadManager(modelContainer: modelContainer, modelContext: modelContext),
            appState: AppState(),
            privacyMode: PrivacyMode(isPrivate: true),
            onSubmit: { _ in }
        )
        launcher.currentText = "example.org"
        launcher.searchHandler("example.org")
        defer { launcher.reset() }
        var executed = false
        let suggestion = LauncherSuggestion(type: .suggestedQuery, title: "Example") { executed = true }
        launcher.suggestions = [suggestion]
        launcher.focusedElement = suggestion.id
        var dismissCount = 0

        launcher.submitAddressBarInput(
            "example.org",
            initialURL: "https://example.com/",
            onNavigate: { _ in Issue.record("Expected the focused suggestion instead") },
            onDismiss: { dismissCount += 1 }
        )

        #expect(executed)
        #expect(dismissCount == 1)
    }

    @Test func statusPageHostingCapturesHitsWithoutChangingDefaultPassThrough() {
        let error = URLError(.notConnectedToInternet)
        let hosting = PassThroughHostingView(rootView: StatusPageView(
            error: error,
            failedURL: nil,
            onRetry: {},
            onGoBack: nil
        ))
        let rect = NSRect(x: 0, y: 0, width: 800, height: 600)
        let window = NSWindow(contentRect: rect, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = hosting
        hosting.frame = rect
        hosting.layoutSubtreeIfNeeded()

        // The full-size SwiftUI background otherwise looks like an empty filler to AppKit.
        let point = NSPoint(x: 40, y: 40)
        hosting.capturesFullPageHits = true
        #expect(hosting.hitTest(point) != nil)

        let emptyOverlay = PassThroughHostingView(rootView: Color.clear.allowsHitTesting(false))
        window.contentView = emptyOverlay
        emptyOverlay.frame = rect
        emptyOverlay.layoutSubtreeIfNeeded()
        #expect(emptyOverlay.hitTest(point) == nil)
    }

    @Test func unchangedAddressAfterRedirectDismissesWithoutNavigation() async throws {
        let server = try RecoveryHTTPServer()
        defer { server.stop() }
        let services = WindowServicesHost(isPrivate: true)
        let tab = try #require(services.tabManager.openTab(
            url: server.url("/a"), historyManager: services.historyManager,
            downloadManager: services.downloadManager, isPrivate: true
        ))
        let page = try #require(tab.browserPage)
        defer { page.teardown() }
        try await waitUntil { page.currentURL == server.url("/a") && !page.isLoading }

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 100),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        func urlBar() -> some View {
            URLBar(onSidebarToggle: {})
                .environmentObject(services.tabManager)
                .environmentObject(services.appState)
                .environmentObject(services.sidebarManager)
                .environmentObject(services.toolbarManager)
        }
        services.appState.isURLBarEditing = true
        let host = NSHostingView(rootView: urlBar())
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        try await waitUntil { self.textField(in: host) != nil }
        let field = try #require(textField(in: host))
        #expect(field.stringValue == server.url("/a").absoluteString)

        // A server redirect changes the same tab while its address editor remains open.
        page.load(URLRequest(url: server.url("/redirect")))
        try await waitUntil { tab.url == server.url("/b") && !page.isLoading }
        host.rootView = urlBar()
        try await Task.sleep(for: .milliseconds(150))
        #expect(field.stringValue == server.url("/a").absoluteString)
        let before = server.requests
        let beforeRequest = page.navigationRequestGeneration
        let coordinator = try #require(field.delegate as? LauncherTextField.Coordinator)
        #expect(coordinator.control(field, textView: NSTextView(),
                                    doCommandBy: #selector(NSResponder.insertNewline(_:))))
        try await waitUntil { !services.appState.isURLBarEditing }
        try await waitUntil { self.textField(in: host) == nil }
        #expect(page.navigationRequestGeneration == beforeRequest)
        #expect(server.requests == before)
        #expect(tab.url == server.url("/b"))
        #expect(page.currentURL == server.url("/b"))
        #expect(textField(in: host) == nil)
        // Reopening creates a new editing session from the current URL.
        services.appState.isURLBarEditing = true
        try await waitUntil { self.textField(in: host) != nil }
        #expect(textField(in: host)?.stringValue == server.url("/b").absoluteString)
    }

    @Test(arguments: ["load", "reload", "back", "forward", "stop", "page", "retry"])
    func delayedRetryCannotSupersedeNewNavigation(_ action: String) async throws {
        let server = try RecoveryHTTPServer()
        defer { server.stop() }
        let container = TabContainer(isEphemeral: true)
        let tab = Tab(url: server.url("/b"), title: "Recovery", container: container, order: 0, isPrivate: true)
        let page = BrowserPage(
            profile: BrowserEngineProfile(identifier: container.id, isPrivate: true),
            configuration: .linoDefault(userScripts: [], privacySettings: SpacePrivacySettings()), delegate: nil
        )
        defer { page.teardown() }
        tab.browserPage = page
        page.load(URLRequest(url: server.url("/b")))
        try await waitUntil { page.currentURL == server.url("/b") && !page.isLoading }
        tab.hasNavigationError = true
        tab.navigationError = URLError(.timedOut)
        tab.failedURL = server.url("/a")
        var pending: (() -> Void)?
        tab.reload { preparedPage, isRetry, completion in
            #expect(preparedPage === page)
            #expect(isRetry)
            pending = completion
        }
        let oldCommit = page.navigationGeneration
        var newerRetry: (() -> Void)?
        switch action {
        case "load": tab.loadURL(server.url("/hold").absoluteString)
        case "reload": tab.reload()
        case "back": tab.goBack()
        case "forward": tab.goForward()
        case "stop": page.stopLoading()
        case "page":
            (page.contentView as? WKWebView)?.load(URLRequest(url: server.url("/hold")))
            try await waitUntil { server.requests.contains("/hold") }
        default:
            tab.reload { _, _, completion in newerRetry = completion }
        }
        // Release before another document can commit (the /hold response never arrives).
        #expect(page.navigationGeneration == oldCommit)
        let resumeRetry = try #require(pending)
        let beforeResume = page.navigationRequestGeneration
        resumeRetry()
        #expect(page.navigationRequestGeneration == beforeResume)
        if action == "load" { try await waitUntil { server.requests.contains("/hold") } }
        #expect(!server.requests.contains("/a"))
        newerRetry?()
    }

    @Test func retryButtonRemainsUsableAfterAnotherFailure() async throws {
        let server = try RecoveryHTTPServer()
        defer { server.stop() }
        let services = WindowServicesHost(isPrivate: true)
        let window = WindowFactory.makeMainWindow(
            contentViewController: BrowserShellViewController(services: services),
            size: CGSize(width: 1000, height: 700), minSize: NSSize(width: 500, height: 360)
        )
        defer {
            services.tabManager.teardownAllLiveWebViews()
            window.close()
        }
        let tab = try #require(services.tabManager.openTab(
            url: server.url("/retry"), historyManager: services.historyManager,
            downloadManager: services.downloadManager, isPrivate: true
        ))
        let page = try #require(tab.browserPage)
        try await waitUntil { tab.hasNavigationError }
        let content = try #require(window.contentView)
        let firstFailureRequests = server.requests.count
        try await clickRetry(in: content, window: window)
        // WebKit may retry a closed connection internally, so compare completed attempts.
        try await waitUntil { server.requests.count > firstFailureRequests && tab.hasNavigationError }
        let secondFailureRequests = server.requests.count
        server.allowRetry()
        try await clickRetry(in: content, window: window)
        try await waitUntil { server.requests.count > secondFailureRequests && !tab.hasNavigationError && !page.isLoading }
        #expect(page.currentURL == server.url("/retry"))
        #expect(tab.browserPage === page)
        #expect(page.isPrivate)
    }

    private func textField(in view: NSView) -> LauncherTextField.CustomTextField? {
        if let field = view as? LauncherTextField.CustomTextField { return field }
        return view.subviews.lazy.compactMap { textField(in: $0) }.first
    }

    // With no history or TLS warning, Retry is the only control in the status overlay.
    private func retryPoint(in view: NSView) -> NSPoint? {
        guard !view.isHidden else { return nil }
        if let overlay = view as? PassThroughHostingView<AnyView>, overlay.capturesFullPageHits {
            guard let control = overlay.subviews.first(where: {
                !$0.isHidden && !$0.frame.isEmpty && $0.frame != overlay.bounds
            }) else { return nil }
            return overlay.convert(NSPoint(x: control.frame.midX, y: control.frame.midY), to: nil)
        }
        return view.subviews.lazy.compactMap { retryPoint(in: $0) }.first
    }

    private func clickRetry(in content: NSView, window: NSWindow) async throws {
        try await waitUntil { self.retryPoint(in: content) != nil }
        let point = try #require(retryPoint(in: content))
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try #require(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0
            ))
            window.sendEvent(event)
            try await Task.sleep(for: .milliseconds(120))
        }
    }

    private func waitUntil(file: String = #fileID, line: Int = #line, _ condition: () -> Bool) async throws {
        for _ in 0..<200 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        throw RecoveryTestError.timedOut(file: file, line: line)
    }

    @Test(arguments: [true, false])
    func retryLoadsFailedURLOrFallsBackToTabURL(_ hasFailedURL: Bool) async throws {
        let tabURL = try #require(URL(string: "data:text/html,current"))
        let failedURL = try #require(URL(string: "data:text/html,failed"))
        let container = TabContainer(isEphemeral: true)
        let tab = Tab(url: tabURL, title: "Retry", container: container, order: 0, isPrivate: true)
        let profile = BrowserEngineProfile(identifier: container.id, isPrivate: true)
        let page = BrowserPage(
            profile: profile,
            configuration: .linoDefault(userScripts: [], privacySettings: SpacePrivacySettings()),
            delegate: nil
        )
        defer { page.teardown() }
        tab.browserPage = page
        tab.navigationError = URLError(.timedOut)
        tab.failedURL = hasFailedURL ? failedURL : nil
        tab.hasNavigationError = true

        tab.retryNavigation()

        let loadedURL = try await page.waitForNavigationFinish(timeoutMs: 10_000, throwOnTimeout: true)
        #expect(loadedURL == (hasFailedURL ? failedURL : tabURL))
        #expect(tab.browserPage === page)
        #expect(page.isPrivate)
        #expect(!tab.hasNavigationError)
        #expect(tab.failedURL == nil)
    }
}

private enum RecoveryTestError: Error { case timedOut(file: String, line: Int) }

/// All traffic stays on loopback. /hold leaves B uncommitted until the test tears down.
private final class RecoveryHTTPServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "NavigationRecoveryTests.HTTP")
    private let lock = NSLock()
    private var recorded: [String] = []
    private var retrySucceeds = false
    private var connections: [NWConnection] = []
    private var port: UInt16 = 0

    init() throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in
            if case .ready = state { ready.signal() }
            if case .failed = state { ready.signal() }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { connection.cancel(); return }
            self.connections.append(connection)
            connection.start(queue: self.queue)
            self.receive(connection, accumulated: Data())
        }
        listener.start(queue: queue)
        guard ready.wait(timeout: .now() + 5) == .success, let port = listener.port?.rawValue else {
            listener.cancel()
            throw RecoveryTestError.timedOut(file: #fileID, line: #line)
        }
        self.port = port
    }

    var requests: [String] { lock.withLock { recorded } }
    func url(_ path: String) -> URL { URL(string: "http://127.0.0.1:\(port)\(path)")! }
    func allowRetry() { lock.withLock { retrySucceeds = true } }
    func stop() {
        queue.sync {
            listener.cancel()
            connections.forEach { $0.cancel() }
            connections.removeAll()
        }
    }

    private func receive(_ connection: NWConnection, accumulated: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, done, error in
            guard let self, error == nil else { connection.cancel(); return }
            var buffer = accumulated
            buffer.append(data ?? Data())
            if buffer.count > 65536 { connection.cancel(); return }
            guard let text = String(data: buffer, encoding: .utf8), text.contains("\r\n\r\n") else {
                if done { connection.cancel() } else { self.receive(connection, accumulated: buffer) }
                return
            }
            let path = String(text.split(separator: " ").dropFirst().first ?? "")
            let succeeds = self.lock.withLock {
                self.recorded.append(path)
                return self.retrySucceeds
            }
            if path == "/hold" { return }
            if path == "/retry", !succeeds { connection.cancel(); return }
            let body = "<html><head><title>Recovered</title></head><body>OK</body></html>"
            let response = path == "/redirect"
                ? "HTTP/1.1 302 Found\r\nLocation: /b\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                : "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
            connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
        }
    }
}
