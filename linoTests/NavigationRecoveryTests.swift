import AppKit
@testable import Lino
import SwiftData
import SwiftUI
import Testing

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
