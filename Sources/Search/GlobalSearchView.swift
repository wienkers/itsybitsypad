import AppKit
import Bonsplit

/// In-window search field and grouped keyboard-selectable results.
final class GlobalSearchView: NSView, NSSearchFieldDelegate, NSTableViewDataSource, NSTableViewDelegate {
    enum Selection {
        case tab(TabID)
        case recentFile(URL)
        case match(tabID: UUID, NSRange)
    }

    var onActivate: ((Selection) -> Void)?
    var onClose: (() -> Void)?
    var tabsProvider: () -> [GlobalSearch.Source] = { [] }

    private enum Row {
        case header(title: String, count: Int? = nil)
        case openTab(Tab)
        case recentFile(URL)
        case match(tabID: UUID, GlobalSearchMatch)

        var selection: Selection? {
            switch self {
            case .header: nil
            case .openTab(let tab): .tab(tab.id)
            case .recentFile(let url): .recentFile(url)
            case .match(let id, let match): .match(tabID: id, match.range)
            }
        }
    }

    private let searchField = NSSearchField()
    private let scrollView = NSScrollView()
    private let tableView = NSTableView()
    private let emptyLabel = NSTextField(labelWithString: "")

    private var quickRows: [Row] = []
    private var rows: [Row] = []
    private var searchTask: Task<[GlobalSearchTabResult], Never>?
    private var currentQuery: String?
    private var queryGeneration: UInt64 = 0

    private static let headerRowID = NSUserInterfaceItemIdentifier("gsHeader")
    private static let resultRowID = NSUserInterfaceItemIdentifier("gsResult")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setup()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setup()
    }

    private func setup() {
        searchField.translatesAutoresizingMaskIntoConstraints = false
        searchField.placeholderString = String(localized: "search.global.placeholder", defaultValue: "Search all tabs…")
        searchField.font = NSFont.systemFont(ofSize: 18)
        searchField.isBezeled = false
        searchField.isBordered = false
        searchField.drawsBackground = false
        searchField.focusRingType = .none
        searchField.delegate = self
        searchField.target = self
        searchField.action = #selector(searchChanged)
        searchField.sendsWholeSearchString = true
        searchField.setAccessibilityLabel(searchField.placeholderString)

        let divider = NSBox()
        divider.translatesAutoresizingMaskIntoConstraints = false
        divider.boxType = .separator

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("gsColumn"))
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)
        tableView.headerView = nil
        tableView.backgroundColor = .clear
        tableView.selectionHighlightStyle = .regular
        tableView.intercellSpacing = .zero
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.action = #selector(tableClicked)
        tableView.style = .inset

        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.documentView = tableView
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true

        emptyLabel.translatesAutoresizingMaskIntoConstraints = false
        emptyLabel.font = NSFont.systemFont(ofSize: 13)
        emptyLabel.textColor = .secondaryLabelColor
        emptyLabel.alignment = .center

        addSubview(searchField)
        addSubview(divider)
        addSubview(scrollView)
        addSubview(emptyLabel)

        NSLayoutConstraint.activate([
            searchField.topAnchor.constraint(equalTo: topAnchor, constant: 12),
            searchField.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 15),
            searchField.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -15),
            searchField.heightAnchor.constraint(equalToConstant: 28),

            divider.topAnchor.constraint(equalTo: searchField.bottomAnchor, constant: 10),
            divider.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            divider.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),

            scrollView.topAnchor.constraint(equalTo: divider.bottomAnchor, constant: 4),
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),

            emptyLabel.centerXAnchor.constraint(equalTo: scrollView.centerXAnchor),
            emptyLabel.topAnchor.constraint(equalTo: scrollView.topAnchor, constant: 24),
        ])
    }

    func prepareForDisplay(openTabs: [Tab], recentURLs: [URL]) {
        searchField.stringValue = ""
        quickRows = []
        if !openTabs.isEmpty {
            quickRows.append(.header(title: String(localized: "search.global.open_tabs", defaultValue: "Open tabs")))
            quickRows.append(contentsOf: openTabs.map(Row.openTab))
        }
        if !recentURLs.isEmpty {
            quickRows.append(.header(title: String(localized: "search.global.recent_files", defaultValue: "Recent files")))
            quickRows.append(contentsOf: recentURLs.map(Row.recentFile))
        }
        searchChanged()
        window?.makeFirstResponder(searchField)
    }

    func cancelSearch() {
        queryGeneration &+= 1
        currentQuery = nil
        searchTask?.cancel()
        searchTask = nil
    }

    func controlTextDidChange(_ notification: Notification) {
        searchChanged()
    }

    @objc private func searchChanged() {
        let query = searchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard currentQuery != query else { return }
        cancelSearch()
        currentQuery = query
        guard !query.isEmpty else {
            showRows(quickRows, emptyMessage: String(localized: "search.global.empty", defaultValue: "No open tabs or recent files"))
            return
        }

        let generation = queryGeneration
        let sources = tabsProvider()
        let worker = Task.detached(priority: .userInitiated) {
            GlobalSearch.run(query: query, in: sources)
        }
        searchTask = worker

        Task { [weak self] in
            let results = await worker.value
            guard let self, !worker.isCancelled, self.queryGeneration == generation else { return }
            self.searchTask = nil
            let rows = results.flatMap { result -> [Row] in
                [.header(title: result.tabName, count: result.matches.count)] +
                    result.matches.map { .match(tabID: result.tabID, $0) }
            }
            self.showRows(rows, emptyMessage: String(localized: "search.global.no_matches", defaultValue: "No matches"))
        }
    }

    private func showRows(_ rows: [Row], emptyMessage: String? = nil) {
        self.rows = rows
        tableView.reloadData()
        emptyLabel.stringValue = emptyMessage ?? ""
        emptyLabel.isHidden = !rows.isEmpty || emptyMessage == nil
        if let first = rows.firstIndex(where: { $0.selection != nil }) {
            selectRow(first)
        } else {
            tableView.deselectAll(nil)
        }
    }

    func moveSelection(by offset: Int) {
        let start = tableView.selectedRow + offset
        var index = start
        while rows.indices.contains(index) {
            if rows[index].selection != nil {
                selectRow(index)
                return
            }
            index += offset
        }
    }

    private func selectRow(_ index: Int) {
        tableView.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
        tableView.scrollRowToVisible(index)
    }

    private func activateRow(_ index: Int) {
        guard rows.indices.contains(index), let selection = rows[index].selection else { return }
        onActivate?(selection)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.moveDown(_:)):
            moveSelection(by: 1)
        case #selector(NSResponder.moveUp(_:)):
            moveSelection(by: -1)
        case #selector(NSResponder.insertNewline(_:)):
            activateRow(tableView.selectedRow)
        case #selector(NSResponder.cancelOperation(_:)):
            onClose?()
        default:
            return false
        }
        return true
    }

    @objc private func tableClicked() {
        let index = tableView.clickedRow
        guard rows.indices.contains(index), rows[index].selection != nil else {
            window?.makeFirstResponder(searchField)
            return
        }
        activateRow(index)
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        rows[row].selection == nil ? 24 : 28
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        rows[row].selection != nil
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        AlwaysEmphasizedRowView()
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        if case .header(let title, let count) = rows[row] {
            let view = tableView.makeView(withIdentifier: Self.headerRowID, owner: self) as? GlobalSearchHeaderCell
                ?? GlobalSearchHeaderCell()
            view.identifier = Self.headerRowID
            view.configure(name: title, count: count)
            return view
        }

        let view = tableView.makeView(withIdentifier: Self.resultRowID, owner: self) as? GlobalSearchResultCell
            ?? GlobalSearchResultCell()
        view.identifier = Self.resultRowID
        switch rows[row] {
        case .header:
            break
        case .openTab(let tab):
            view.configure(title: tab.title, detail: nil, toolTip: nil)
        case .recentFile(let url):
            view.configure(title: url.lastPathComponent, detail: url.deletingLastPathComponent().lastPathComponent, toolTip: url.path)
        case .match(_, let match):
            view.configure(match: match)
        }
        return view
    }
}

/// Draws an accent-coloured selection even while the search field holds first responder,
/// so the highlighted result always reads as "current" (Spotlight-style).
private final class AlwaysEmphasizedRowView: NSTableRowView {
    override var isEmphasized: Bool {
        get { true }
        set { }
    }
}

// MARK: - Header cell

private final class GlobalSearchHeaderCell: NSTableCellView {
    private let icon = NSImageView()
    private let nameLabel = NSTextField(labelWithString: "")
    private let countLabel = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setup()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setup()
    }

    private func setup() {
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.image = NSImage(systemSymbolName: "doc.text", accessibilityDescription: nil)
        icon.contentTintColor = .secondaryLabelColor
        icon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 10, weight: .regular)
        icon.setContentHuggingPriority(.required, for: .horizontal)

        nameLabel.translatesAutoresizingMaskIntoConstraints = false
        nameLabel.font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        nameLabel.textColor = .secondaryLabelColor
        nameLabel.lineBreakMode = .byTruncatingTail
        nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let titleStack = NSStackView(views: [icon, nameLabel])
        titleStack.orientation = .horizontal
        titleStack.alignment = .centerY
        titleStack.spacing = 5
        titleStack.detachesHiddenViews = true
        titleStack.translatesAutoresizingMaskIntoConstraints = false

        countLabel.translatesAutoresizingMaskIntoConstraints = false
        countLabel.font = NSFont.systemFont(ofSize: 11)
        countLabel.textColor = .secondaryLabelColor
        countLabel.setContentHuggingPriority(.required, for: .horizontal)

        addSubview(titleStack)
        addSubview(countLabel)

        NSLayoutConstraint.activate([
            titleStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            titleStack.centerYAnchor.constraint(equalTo: centerYAnchor),

            countLabel.leadingAnchor.constraint(greaterThanOrEqualTo: titleStack.trailingAnchor, constant: 8),
            countLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            countLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    func configure(name: String, count: Int?) {
        nameLabel.stringValue = name
        icon.isHidden = count == nil
        guard let count else {
            countLabel.stringValue = ""
            return
        }
        countLabel.stringValue = count == 1
            ? String(localized: "search.global.match_one", defaultValue: "1 match")
            : String(localized: "search.global.match_many", defaultValue: "\(count) matches")
    }
}

// MARK: - Result cell

private final class GlobalSearchResultCell: NSTableCellView {
    private let label = NSTextField(labelWithString: "")
    private let badge = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setup()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setup()
    }

    private func setup() {
        label.font = NSFont.systemFont(ofSize: 13)
        label.lineBreakMode = .byTruncatingTail
        label.cell?.usesSingleLineMode = true
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        textField = label

        badge.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        badge.alignment = .center
        badge.wantsLayer = true
        badge.layer?.cornerRadius = 4
        badge.layer?.backgroundColor = NSColor.gray.withAlphaComponent(0.20).cgColor
        badge.widthAnchor.constraint(greaterThanOrEqualToConstant: 34).isActive = true

        let stack = NSStackView(views: [badge, label])
        stack.alignment = .centerY
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 9),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -9),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    func configure(title: String, detail: String?, toolTip: String?) {
        badge.isHidden = true
        self.toolTip = toolTip
        let text = NSMutableAttributedString(string: title)
        if let detail, !detail.isEmpty {
            text.append(NSAttributedString(
                string: "   " + detail,
                attributes: [.font: NSFont.systemFont(ofSize: 11)]
            ))
        }
        label.attributedStringValue = text
    }

    func configure(match: GlobalSearchMatch) {
        toolTip = nil
        badge.isHidden = match.highlightRange.location == NSNotFound
        badge.stringValue = match.lineNumber.formatted(.number.grouping(.never))
        badge.setAccessibilityLabel(String(localized: "search.global.line_number", defaultValue: "Line \(match.lineNumber)"))

        let text = NSMutableAttributedString(string: match.snippet)
        if match.highlightRange.location != NSNotFound,
           NSMaxRange(match.highlightRange) <= text.length {
            text.addAttribute(.font, value: NSFont.systemFont(ofSize: 13, weight: .bold), range: match.highlightRange)
        }
        label.attributedStringValue = text
    }

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet {
            badge.cell?.backgroundStyle = backgroundStyle
            let emphasized = backgroundStyle == .emphasized
            badge.textColor = emphasized ? .white : .secondaryLabelColor
            badge.layer?.backgroundColor = (emphasized
                ? NSColor.white.withAlphaComponent(0.22)
                : NSColor.gray.withAlphaComponent(0.20)).cgColor
        }
    }
}
