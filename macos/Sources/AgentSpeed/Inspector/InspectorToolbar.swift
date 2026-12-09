import AgentSpeedCore
import AppKit

/// Native macOS unified toolbar for the Session Inspector window (matching `HistoryToolbar` layout):
/// leading session picker, centered 3-tab segmented control, trailing refresh & CSV export buttons.
@MainActor
final class InspectorToolbar: NSObject, NSToolbarDelegate {
    private static let sessionID = NSToolbarItem.Identifier("inspector.session")
    private static let tabsID = NSToolbarItem.Identifier("inspector.tabs")
    private static let refreshID = NSToolbarItem.Identifier("inspector.refresh")
    private static let exportID = NSToolbarItem.Identifier("inspector.export")

    private let model: InspectorViewModel
    private let onExport: () -> Void
    private let sessionPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let tabControl = NSSegmentedControl()
    private var refreshItem: NSToolbarItem?
    private var exportItem: NSToolbarItem?
    private var loop: ObservationLoop?
    private var shownSessionIds: [String] = []
    private var shownLanguage: AppLanguage?

    let toolbar: NSToolbar

    init(model: InspectorViewModel, onExport: @escaping () -> Void) {
        self.model = model
        self.onExport = onExport
        toolbar = NSToolbar(identifier: "AgentSpeedInspectorToolbar")
        super.init()
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        toolbar.centeredItemIdentifiers = [Self.tabsID]

        sessionPopup.bezelStyle = .toolbar
        sessionPopup.target = self
        sessionPopup.action = #selector(sessionChanged(_:))
        if let cell = sessionPopup.cell as? NSPopUpButtonCell {
            cell.usesSingleLineMode = true
            cell.lineBreakMode = .byTruncatingTail
            cell.truncatesLastVisibleLine = true
        }
        sessionPopup.widthAnchor.constraint(lessThanOrEqualToConstant: 230).isActive = true
        sessionPopup.widthAnchor.constraint(greaterThanOrEqualToConstant: 140).isActive = true

        tabControl.segmentCount = InspectorTab.allCases.count
        tabControl.trackingMode = .selectOne
        tabControl.segmentDistribution = .fit
        tabControl.target = self
        tabControl.action = #selector(tabChanged(_:))

        loop = ObservationLoop { [weak self] in self?.sync() }
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [Self.sessionID, .flexibleSpace, Self.tabsID, .flexibleSpace, Self.refreshID, Self.exportID]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbar(
        _ toolbar: NSToolbar,
        itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        let l10n = model.l10n
        switch itemIdentifier {
        case Self.sessionID:
            let item = NSToolbarItem(itemIdentifier: itemIdentifier)
            item.view = sessionPopup
            item.label = l10n("inspector.toolbar.session")
            item.toolTip = l10n("inspector.toolbar.session")
            return item
        case Self.tabsID:
            let item = NSToolbarItem(itemIdentifier: itemIdentifier)
            item.view = tabControl
            item.label = l10n("inspector.title")
            return item
        case Self.refreshID:
            let item = NSToolbarItem(itemIdentifier: itemIdentifier)
            let button = NSButton(image: NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: l10n("inspector.toolbar.refresh")) ?? NSImage(),
                                  target: self, action: #selector(refreshClicked(_:)))
            button.bezelStyle = .toolbar
            item.view = button
            item.label = l10n("inspector.toolbar.refresh")
            item.toolTip = l10n("inspector.toolbar.refresh")
            refreshItem = item
            return item
        case Self.exportID:
            let item = NSToolbarItem(itemIdentifier: itemIdentifier)
            let button = NSButton(title: l10n("history.export"), target: self, action: #selector(exportClicked(_:)))
            button.bezelStyle = .toolbar
            item.view = button
            item.label = l10n("history.export")
            item.toolTip = l10n("inspector.toolbar.exportHint")
            exportItem = item
            return item
        default:
            return nil
        }
    }

    private func sync() {
        let l10n = model.l10n
        let lang = l10n.language
        if shownLanguage != lang {
            shownLanguage = lang
            for tab in InspectorTab.allCases {
                tabControl.setLabel(l10n(tab.titleKey), forSegment: tab.rawValue)
            }
            if let btn = exportItem?.view as? NSButton {
                btn.title = l10n("history.export")
            }
            refreshItem?.toolTip = l10n("inspector.toolbar.refresh")
            exportItem?.toolTip = l10n("inspector.toolbar.exportHint")
        }

        if tabControl.selectedSegment != model.selectedTab.rawValue {
            tabControl.selectedSegment = model.selectedTab.rawValue
        }

        let ids = model.sessions.map(\.dbPath)
        if ids != shownSessionIds || sessionPopup.numberOfItems == 0 {
            shownSessionIds = ids
            sessionPopup.removeAllItems()
            if model.sessions.isEmpty {
                sessionPopup.addItem(withTitle: l10n("inspector.noSessions"))
                sessionPopup.isEnabled = false
            } else {
                sessionPopup.isEnabled = true
                for session in model.sessions {
                    let prefix = session.isSubagent ? "↳ " : ""
                    let title = "\(prefix)\(session.title)"
                    let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                    item.representedObject = session.dbPath
                    sessionPopup.menu?.addItem(item)
                }
            }
        }
        if let selected = model.selectedSessionPath,
           let idx = model.sessions.firstIndex(where: { $0.dbPath == selected }),
           sessionPopup.indexOfSelectedItem != idx {
            sessionPopup.selectItem(at: idx)
        }

        let canExport = (model.inspection?.steps.isEmpty == false)
        if let btn = exportItem?.view as? NSButton {
            btn.isEnabled = canExport
        }
    }

    @objc private func sessionChanged(_ sender: NSPopUpButton) {
        guard let path = sender.selectedItem?.representedObject as? String else { return }
        model.selectSession(path: path)
    }

    @objc private func tabChanged(_ sender: NSSegmentedControl) {
        if let tab = InspectorTab(rawValue: sender.selectedSegment) {
            model.selectedTab = tab
        }
    }

    @objc private func refreshClicked(_ sender: Any?) {
        model.reload(quiet: false)
    }

    @objc private func exportClicked(_ sender: Any?) {
        onExport()
    }
}
