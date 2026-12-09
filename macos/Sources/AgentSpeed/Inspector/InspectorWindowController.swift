import AgentSpeedCore
import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Native macOS wide diagnostic window mirroring `HistoryWindowController` (920×680, `.unified` toolbar, full teardown
/// on close so idle power stays at ~0% CPU / ~0 idlew/s).
@MainActor
final class InspectorWindowController: NSObject, NSWindowDelegate {
    nonisolated static let defaultSize = NSSize(width: 920, height: 680)
    nonisolated static let minimumSize = NSSize(width: 720, height: 540)
    nonisolated static let liveRefreshInterval: TimeInterval = 5
    private static let autosaveName = "AgentSpeedInspectorWindow"

    private let model: AppModel
    private var window: NSWindow?
    private var toolbar: InspectorToolbar?
    private var titleLoop: ObservationLoop?
    private var liveTimer: Timer?
    private(set) var viewModel: InspectorViewModel?

    init(model: AppModel) {
        self.model = model
    }

    var isVisible: Bool { window?.isVisible ?? false }

    func show(agentId: String? = nil, tab: InspectorTab? = nil) {
        let (window, viewModel) = ensureWindow()
        viewModel.isOpen = true
        if let tab { viewModel.selectedTab = tab }
        viewModel.reload(preferredPath: agentId, quiet: false)
        startLiveTimer()
        if !window.isVisible, !window.setFrameUsingName(Self.autosaveName) {
            window.setContentSize(Self.defaultSize)
            window.center()
        }
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        if !NSApp.isActive { window.orderFrontRegardless() }
    }

    func close() {
        window?.close()
    }

    func windowWillClose(_ notification: Notification) {
        liveTimer?.invalidate()
        liveTimer = nil
        titleLoop?.cancel()
        titleLoop = nil
        viewModel?.isOpen = false
        if let closing = notification.object as? NSWindow, closing === window {
            if let host = closing.contentViewController as? NSHostingController<AnyView> {
                host.rootView = AnyView(EmptyView())
                host.view.layoutSubtreeIfNeeded()
            }
            closing.delegate = nil
            closing.toolbar = nil
            closing.contentViewController = nil
        }
        toolbar = nil
        viewModel = nil
        window = nil
    }

    private func startLiveTimer() {
        guard liveTimer == nil else { return }
        let timer = Timer(timeInterval: Self.liveRefreshInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let window = self.window, window.isVisible,
                      window.occlusionState.contains(.visible),
                      let viewModel = self.viewModel else { return }
                // Quietly refresh only while the focused session is actively working or on Overview/Steps.
                if viewModel.liveAgent?.phase != .idle || viewModel.selectedTab == .overview {
                    viewModel.reload(quiet: true)
                }
            }
        }
        timer.tolerance = 1.5
        RunLoop.main.add(timer, forMode: .common)
        liveTimer = timer
    }

    private func ensureWindow() -> (NSWindow, InspectorViewModel) {
        if let window, let viewModel { return (window, viewModel) }
        let viewModel = InspectorViewModel(appModel: model)
        let root = AnyView(InspectorView(model: viewModel).appEnvironment(model))
        let host = NSHostingController(rootView: root)
        host.sizingOptions = []

        let window = HistoryWindowController.makeWindow(content: host)
        window.delegate = self

        let toolbar = InspectorToolbar(model: viewModel) { [weak self] in self?.exportCSV() }
        window.toolbar = toolbar.toolbar
        if !window.setFrameUsingName(Self.autosaveName) { window.center() }
        window.setFrameAutosaveName(Self.autosaveName)

        self.window = window
        self.toolbar = toolbar
        self.viewModel = viewModel
        titleLoop = ObservationLoop { [weak self] in
            guard let self, let window = self.window else { return }
            let title = self.model.l10n("inspector.title")
            if window.title != title { window.title = title }
        }
        return (window, viewModel)
    }

    private func exportCSV() {
        guard let viewModel, let window, let data = viewModel.stepsCSVData() else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.commaSeparatedText]
        let shortId = String((viewModel.inspection?.conversationId ?? "session").prefix(8))
        panel.nameFieldStringValue = "agent-speed-steps-\(shortId).csv"
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.beginSheetModal(for: window) { response in
            MainActor.assumeIsolated {
                guard response == .OK, let url = panel.url else { return }
                try? data.write(to: url, options: .atomic)
            }
        }
    }
}
