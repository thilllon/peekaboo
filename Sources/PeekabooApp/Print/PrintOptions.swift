import AppKit
import PeekabooCore

/// Peekaboo's section of the print panel (#133): how the photos lie on their pages. A change shows in the preview at once.
final class PrintOptions: NSViewController, NSPrintPanelAccessorizing {
    private let pages: PrintPages
    /// The targets of the controls, which reference them weakly.
    private var actions: [ControlAction] = []
    /// The panel draws its preview again, and asks how many pages there are, when this changes.
    @objc dynamic private(set) var revision = 0

    init(_ pages: PrintPages) {
        self.pages = pages
        super.init(nibName: nil, bundle: nil)
        title = "Photos"
    }

    required init?(coder: NSCoder) { nil }

    func redraw() { revision += 1 }

    func keyPathsForValuesAffectingPreview() -> Set<String> { ["revision"] }

    @objc class func keyPathsForValuesAffectingLocalizedSummaryItems() -> Set<String> { ["revision"] }

    /// `4 × 5` in the panel's summary; one photo has a page of its own.
    func localizedSummaryItems() -> [[NSPrintPanel.AccessorySummaryKey: String]] {
        guard pages.photos.count > 1 else { return [] }
        let layout = pages.layout
        return [[.itemName: "Photos on a page", .itemDescription: "\(layout.columns) × \(layout.rows)"]]
    }

    override func loadView() {
        // One photo turns its page instead (`FileActions.print`).
        let isOne = pages.photos.count == 1
        var rows = [("Caption:", [box("File name", \.names), box("Rating, flag and labels", \.marks)]),
                    (isOne ? "Photo:" : "Photos:", [box("Crop to fill", \.crops)] + (isOne ? [] : [box("Turn to fit", \.turns)]))]
            as [(String, [NSView])]
        if !isOne {
            rows.insert(("On a page:", [popUp("Columns", \.columns), NSTextField(labelWithString: "columns"),
                                        popUp("Rows", \.rows), NSTextField(labelWithString: "rows")]), at: 0)
        }
        let grid = NSGridView(views: rows.map { [NSTextField(labelWithString: $0), NSStackView(views: $1)] })
        grid.column(at: 0).xPlacement = .trailing
        grid.rowAlignment = .firstBaseline
        grid.translatesAutoresizingMaskIntoConstraints = false
        view = NSView()
        view.addSubview(grid)
        NSLayoutConstraint.activate([
            grid.topAnchor.constraint(equalTo: view.topAnchor, constant: 10),
            view.bottomAnchor.constraint(equalTo: grid.bottomAnchor, constant: 10),
            grid.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
            view.trailingAnchor.constraint(greaterThanOrEqualTo: grid.trailingAnchor, constant: 20),
        ])
        view.setFrameSize(view.fittingSize)
    }

    private func box(_ title: String, _ option: WritableKeyPath<SheetLayout, Bool>) -> NSButton {
        let box = NSButton(checkboxWithTitle: title, target: nil, action: nil)
        box.state = pages.layout[keyPath: option] ? .on : .off
        connect(box) { $0[keyPath: option] = ($1 as? NSButton)?.state == .on }
        return box
    }

    /// 1 to 12; `name` is what VoiceOver calls it.
    private func popUp(_ name: String, _ option: WritableKeyPath<SheetLayout, Int>) -> NSPopUpButton {
        let popUp = NSPopUpButton(frame: .zero, pullsDown: false)
        popUp.addItems(withTitles: (1...SheetLayout.most).map(String.init))
        popUp.selectItem(at: pages.layout[keyPath: option] - 1)
        popUp.setAccessibilityLabel(name)
        connect(popUp) { layout, control in
            if let popUp = control as? NSPopUpButton { layout[keyPath: option] = popUp.indexOfSelectedItem + 1 }
        }
        return popUp
    }

    /// What `control` is set to goes to the pages, and the panel draws them again.
    private func connect(_ control: NSControl, _ change: @escaping (inout SheetLayout, NSControl) -> Void) {
        let action = ControlAction { [weak self] control in
            guard let self else { return }
            change(&pages.layout, control)
            redraw()
        }
        actions.append(action)
        control.target = action
        control.action = #selector(ControlAction.fire(_:))
    }
}
