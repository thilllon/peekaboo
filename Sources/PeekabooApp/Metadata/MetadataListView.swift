import AppKit
import PeekabooCore

/// The metadata window's list: each section's header, then, unless it is collapsed, the map (in the GPS section) and its
/// fields, a name and a value a row. One view draws the rows in its dirty rectangle: a photo's update sets the rows and
/// asks for a display (no view per row: a table's labels cost the main thread 6–8 ms of layout per photo, an outline
/// view's expansion 7–11 ms). A click on a header collapses or expands its section; a right-click on a field copies it.
final class MetadataListView: NSView {
    enum Row: Equatable {
        case header(Int)
        case map
        case field(Int, Int)
    }

    static let rowHeight: CGFloat = 18
    static let mapHeight: CGFloat = 200
    static let inset: CGFloat = 10

    private(set) var sections: [MetadataReport.Section] = []
    private var collapsed: Set<String> = []
    private(set) var rows: [Row] = []
    /// Each row's top (one more: the bottom of the last).
    private var tops: [CGFloat] = [0]
    /// The map view, placed at the map row (nil: none).
    private var mapView: NSView?
    /// A header was clicked: the title of its section.
    var onToggle: ((String) -> Void)?

    override var isFlipped: Bool { true }

    /// The rows of `sections`, the collapsed ones' fields left out, with `map` at the top of the GPS section (nil: no
    /// map). Sets the view's height and asks for a display; nothing is drawn now.
    func show(_ sections: [MetadataReport.Section], collapsed: Set<String>, map: NSView?) {
        self.sections = sections
        self.collapsed = collapsed
        rows = []
        for (i, section) in sections.enumerated() {
            rows.append(.header(i))
            guard !collapsed.contains(section.title) else { continue }
            if map != nil, section.title == MetadataReport.gpsSection { rows.append(.map) }
            rows += section.fields.indices.map { .field(i, $0) }
        }
        tops = [0]
        tops.reserveCapacity(rows.count + 1)
        for row in rows { tops.append(tops[tops.count - 1] + (row == .map ? Self.mapHeight : Self.rowHeight)) }
        // The clip view's width once it has one (it follows it, `autoresizingMask`), at least its height.
        let clip = superview?.bounds.size ?? .zero
        setFrameSize(NSSize(width: clip.width > 0 ? clip.width : bounds.width,
                            height: max(tops[tops.count - 1], clip.height)))
        if mapView !== map {
            mapView?.removeFromSuperview()
            mapView = map
            if let map { addSubview(map) }
        }
        if let map, let index = rows.firstIndex(of: .map) {
            map.isHidden = false
            map.frame = NSRect(x: Self.inset, y: tops[index] + 2, width: bounds.width - 2 * Self.inset,
                               height: Self.mapHeight - 4)
            map.autoresizingMask = .width
        } else {
            map?.isHidden = true
        }
        needsDisplay = true
    }

    /// The row at `y` (nil: below the last).
    func row(at y: CGFloat) -> Int? {
        guard y >= 0, y < tops[tops.count - 1] else { return nil }
        var low = 0, high = rows.count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if tops[mid] <= y { low = mid } else { high = mid - 1 }
        }
        return low
    }

    // MARK: Drawing

    private static let size = NSFont.smallSystemFontSize
    private static let paragraph: NSParagraphStyle = {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        return style
    }()
    private static let headerAttributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.boldSystemFont(ofSize: size), .foregroundColor: NSColor.labelColor, .paragraphStyle: paragraph]
    private static let nameAttributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: size), .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: paragraph]
    private static let valueAttributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: size), .foregroundColor: NSColor.labelColor, .paragraphStyle: paragraph]

    /// The width of the names' column.
    private var nameWidth: CGFloat { min(170, (bounds.width - 2 * Self.inset) * 0.4) }

    override func draw(_ dirtyRect: NSRect) {
        guard !rows.isEmpty, let first = row(at: max(dirtyRect.minY, 0)) else { return }
        let width = bounds.width - 2 * Self.inset
        let nameWidth = self.nameWidth
        for index in first..<rows.count {
            let top = tops[index]
            guard top < dirtyRect.maxY else { break }
            let line = NSRect(x: Self.inset, y: top + 2, width: width, height: Self.rowHeight - 2)
            switch rows[index] {
            case .header(let i):
                let title = sections[i].title
                ((collapsed.contains(title) ? "▸ " : "▾ ") + title as NSString)
                    .draw(in: line, withAttributes: Self.headerAttributes)
            case .field(let i, let j):
                let field = sections[i].fields[j]
                var name = line
                name.origin.x += 12
                name.size.width = nameWidth - 16
                (field.name as NSString).draw(in: name, withAttributes: Self.nameAttributes)
                var value = line
                value.origin.x += nameWidth
                value.size.width = width - nameWidth
                (field.value as NSString).draw(in: value, withAttributes: Self.valueAttributes)
            case .map:
                break
            }
        }
    }

    override func resize(withOldSuperviewSize oldSize: NSSize) {
        super.resize(withOldSuperviewSize: oldSize)
        needsDisplay = true
    }

    // MARK: Mouse

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard let index = row(at: point.y), case .header(let i) = rows[index] else { return }
        onToggle?(sections[i].title)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let point = convert(event.locationInWindow, from: nil)
        guard let index = row(at: point.y), case .field(let i, let j) = rows[index] else { return nil }
        let field = sections[i].fields[j]
        let menu = NSMenu()
        for (title, text) in [("Copy Value", field.value), ("Copy “\(field.name)” and Value", "\(field.name): \(field.value)")] {
            let item = NSMenuItem(title: title, action: #selector(copyText(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = text
            menu.addItem(item)
        }
        return menu
    }

    @objc private func copyText(_ item: NSMenuItem) {
        guard let text = item.representedObject as? String else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
