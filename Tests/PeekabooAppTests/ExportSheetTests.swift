import AppKit
import Carbon.HIToolbox
import ImageIO
import XCTest
@testable import PeekabooApp
@testable import PeekabooCore

/// The export sheet (#127): the recipe that its controls give, why they give none, and what the viewer does with the answer. The
/// sheet is built and laid out as AppKit would show it, but never shown; the Trash is a folder of the test's.
final class ExportSheetTests: ViewerTestCase {
    private var export: URL { folder.appendingPathComponent("Export", isDirectory: true) }

    override func setUpWithError() throws {
        try super.setUpWithError()
        FileOperations.trashFolder = root.appendingPathComponent("Trash", isDirectory: true)
    }

    override func tearDown() {
        FileOperations.trashFolder = nil
        super.tearDown()
    }

    // MARK: Helpers

    /// Of a photo that is nowhere, but as `first` says.
    private func question(_ start: String = "", count: Int = 1, first: String = "/Photos/Wedding/IMG_0042.CR3",
                          companions: [String] = [], capture: CaptureMetadata? = nil) throws -> ExportQuestion {
        let url = URL(fileURLWithPath: first, isDirectory: false)
        return ExportQuestion(title: "Export", informative: "", id: count == 1 ? "file.export" : "batch.picks:file.export",
                              start: try ExportRecipe(start), first: ImageFile(url: url, name: url.lastPathComponent, byteSize: 1,
                                                                               modified: 0, fileID: 1, companions: companions),
                              count: count, capture: capture)
    }

    private func form(_ question: ExportQuestion, slots: [String: String] = [:],
                      choose: @escaping () -> String? = { nil }) -> ExportForm {
        ExportForm(question, slots: { slots }) { _, done in choose().map(done) }
    }

    private func set(_ control: NSControl, _ change: () -> Void) {
        change()
        control.sendAction(control.action, to: control.target)
    }

    private func pick(_ popUp: NSPopUpButton, _ title: String, line: UInt = #line) {
        XCTAssertNotNil(popUp.item(withTitle: title), "\(popUp.itemTitles)", line: line)
        set(popUp) { popUp.selectItem(withTitle: title) }
    }

    private func type(_ text: String, in field: NSTextField) {
        field.stringValue = text
        field.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field))
    }

    private func fileActions(_ viewer: ViewerWindowController) throws -> FileActions {
        _ = viewer.isRunningFileOperation  // made when first used
        return try XCTUnwrap(property(viewer, "$__lazy_storage_$_fileActions"))
    }

    private func names(_ folder: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
    }

    private func done(_ viewer: ViewerWindowController, line: UInt = #line) {
        XCTAssertTrue(spin(30) { !viewer.isRunningFileOperation }, "it did not end", line: line)
    }

    /// Four photos, 1 and 3 picked, open on the first.
    private func openPicks(_ viewer: ViewerWindowController) throws -> [URL] {
        let urls = writeSequence(4, width: 300, height: 200)
        for url in [urls[1], urls[3]] { try FileOperations.write(FileOperations.flag("pick", in: FileOperations.tags(of: url)), to: url) }
        guard FileOperations.isPicked(urls[1]) else { throw XCTSkip("volume does not store Finder tags") }
        openAndWait(viewer, [urls[0]])
        XCTAssertTrue(spin(30) {
            let picks: PickSet? = self.property(viewer, "picks")
            return picks?.isReading == false && picks?.count == 2
        }, "the folder's tags were not read")
        return urls
    }

    // MARK: The controls

    /// The first answers, then every control's: what the sheet says it makes, and the action for a key.
    func testTheFormGivesItsRecipe() throws {
        let first = form(try question())
        XCTAssertEqual(first.recipe, ExportRecipe())
        XCTAssertEqual([first.format, first.color, first.metadata, first.folder].map(\.titleOfSelectedItem),
                       ["JPEG", "sRGB, for the web", "Without the location", "Export, next to the photo"])
        XCTAssertEqual([first.size.stringValue, first.name.stringValue], ["Full size", "{stem}"])
        XCTAssertEqual(first.quality.integerValue, 85)
        XCTAssertEqual(first.key.stringValue, "file.export:format=jpeg")
        XCTAssertEqual(first.file.stringValue, "/Photos/Wedding/Export/IMG_0042.jpg")

        let form = form(try question(count: 37), slots: ["web": "/Photos/Web", "1": "./Selects"])
        var last = "batch.picks:file.export:format=jpeg"
        func check(_ added: String, _ file: String? = nil, line: UInt = #line) {
            last += added
            XCTAssertEqual(form.key.stringValue, last, line: line)
            XCTAssertEqual(form.recipe?.text, String(last.dropFirst("batch.picks:file.export:".count)), line: line)
            if let file { XCTAssertEqual(form.file.stringValue, file, line: line) }
        }
        check("", "/Photos/Wedding/Export/IMG_0042.jpg")
        XCTAssertEqual(form.size.numberOfVisibleItems, form.size.numberOfItems)
        form.size.selectItem(withObjectValue: "2048 px")
        form.look()
        check(" size=2048")
        set(form.quality) { form.quality.doubleValue = 70.4 }
        check(" quality=70")
        XCTAssertEqual(form.quality.doubleValue, 70, "as VoiceOver reads it")
        XCTAssertTrue(form.view.descendants.contains { ($0 as? NSTextField)?.stringValue == "70" }, "beside the slider")
        pick(form.color, "The photo’s own")
        check(" color=original")
        pick(form.metadata, "None")
        check(" metadata=none")
        XCTAssertEqual(form.folder.itemTitles, ["Export, next to each photo", "1   Selects  (./Selects)", "web   Web  (/Photos/Web)", "",
                                                "Other Folder…"])
        pick(form.folder, "web   Web  (/Photos/Web)")
        check(" to=web", "/Photos/Web/IMG_0042.jpg")
        type("{index:3} of {count}", in: form.name)
        check(" name={index:3} of {count}", "/Photos/Web/001 of 37.jpg")
        pick(form.format, "HEIC")
        last = last.replacingOccurrences(of: "jpeg", with: "heic")
        check("", "/Photos/Web/001 of 37.heic")
        pick(form.metadata, "With the location")
        XCTAssertEqual(form.recipe?.metadata, .all)

        // The next one starts with all of it.
        let recipe = try XCTUnwrap(form.recipe), next = self.form(try question(recipe.text), slots: ["web": "/Photos/Web"])
        XCTAssertEqual(next.recipe, recipe)
        XCTAssertEqual([next.format, next.color, next.metadata, next.folder].map(\.titleOfSelectedItem),
                       ["HEIC", "The photo’s own", "With the location", "web   Web  (/Photos/Web)"])
        XCTAssertEqual([next.size.stringValue, next.name.stringValue], ["2048 px", "{index:3} of {count}"])
        XCTAssertEqual(next.quality.integerValue, 70)
    }

    /// A name with the capture time says it once that is known, else the folder alone: never a time that the export does not have.
    func testTheFileIsNamedAsFarAsItIsKnown() throws {
        var capture = CaptureMetadata()
        capture.camera = "Canon EOS R5 #0123"
        XCTAssertEqual(form(try question("name={camera}", capture: capture)).file.stringValue,
                       "/Photos/Wedding/Export/Canon EOS R5.jpg")
        let unknown = form(try question("name={camera}"))
        XCTAssertEqual(unknown.file.stringValue, "/Photos/Wedding/Export/")
        XCTAssertNotNil(unknown.recipe)
    }

    /// Export is off while an answer is wrong, and the sheet says why instead of the action; right again, both are back.
    func testAWrongSizeOrNameTurnsExportOff() throws {
        let (alert, form) = try fileActions(makeViewer()).exportSheet(question())
        let export = alert.buttons[0]
        XCTAssertTrue(export.isEnabled)
        func check(_ field: NSTextField, _ text: String, _ why: String?, line: UInt = #line) {
            type(text, in: field)
            XCTAssertEqual(export.isEnabled, why == nil, text, line: line)
            XCTAssertEqual(form.recipe == nil, why != nil, text, line: line)
            guard let why else {
                XCTAssertTrue(form.key.stringValue.hasPrefix("file.export:format=jpeg"), form.key.stringValue, line: line)
                return XCTAssertEqual(form.key.textColor, .labelColor, text, line: line)
            }
            XCTAssertTrue(form.key.stringValue.hasPrefix(why), form.key.stringValue, line: line)
            XCTAssertEqual(form.key.textColor, .systemRed, text, line: line)
            XCTAssertEqual(form.file.stringValue, "", text, line: line)
        }
        let range = "The long side is Full size or a number of pixels from 16 to 65535"
        for text in ["big", "15", "65536", "", "2048 cm", "2,048", "-300", "20.5"] { check(form.size, text, range) }
        for (text, size) in [("1500", 1500), (" 1500 px ", 1500), ("16px", 16), ("65535", 65_535), ("full size", nil)] as [(String, Int?)] {
            check(form.size, text, nil)
            XCTAssertEqual(form.recipe?.size, size, text)
        }
        let unsaid = "A recipe cannot have this name"
        for (text, why) in [("{foo}", "unknown placeholder {foo}"), ("{stem", "a { without its }"), ("", "IMG_0042.CR3: the new name is empty"),
                            ("  ", "IMG_0042.CR3: the new name is empty"), (".{stem}", "IMG_0042.CR3: a name that starts with . would hide"),
                            (String(repeating: "x", count: 300), "IMG_0042.CR3: xxx"), ("{stem} size=2", unsaid), ("x to=y", unsaid),
                            ("a small=b", unsaid), ("'{stem}'", unsaid)] {
            check(form.name, text, why)
        }
        check(form.name, " {stem} web ", nil)
        XCTAssertEqual(form.recipe?.name, "{stem} web")
    }

    /// Other Folder… gives any folder but one that no recipe can say, which needs a slot; the panel cancelled leaves the one
    /// there was.
    func testAFolderNoRecipeCanSayNeedsASlot() throws {
        var chosen: String?
        let slots = ["odd": "/Photos/a size=big", "a size=2": "/Photos/Two", "ask": "/Photos/Ask"]
        let form = form(try question(), slots: slots) { chosen }
        pick(form.folder, "odd   a size=big  (/Photos/a size=big)")
        XCTAssertEqual(form.file.stringValue, "/Photos/a size=big/IMG_0042.jpg")
        pick(form.folder, "Other Folder…")
        XCTAssertEqual(form.folder.titleOfSelectedItem, "odd   a size=big  (/Photos/a size=big)", "cancelled")
        XCTAssertEqual(form.recipe?.folder, "odd")

        chosen = "~/Desktop/For the Web"
        pick(form.folder, "Other Folder…")
        XCTAssertEqual(form.folder.titleOfSelectedItem, chosen)
        XCTAssertEqual(form.recipe?.text, "format=jpeg to=~/Desktop/For the Web")
        XCTAssertEqual(form.file.stringValue, "~/Desktop/For the Web/IMG_0042.jpg")

        chosen = "/Photos/a size=big"
        pick(form.folder, "Other Folder…")
        XCTAssertEqual(form.folder.titleOfSelectedItem, chosen)
        XCTAssertNil(form.recipe)
        XCTAssertTrue(form.key.stringValue.hasPrefix("This folder needs a slot"), form.key.stringValue)
        for slot in ["a size=2   Two  (/Photos/Two)", "ask   Ask  (/Photos/Ask)"] {
            pick(form.folder, slot)
            XCTAssertNil(form.recipe, slot)
            XCTAssertTrue(form.key.stringValue.hasPrefix("This slot needs another name"), form.key.stringValue)
        }
        pick(form.folder, "Export, next to the photo")
        XCTAssertEqual(form.recipe, ExportRecipe())
    }

    /// The parser of the keys, and a slot's path, lose the space.
    func testAFolderWhoseNameEndsInASpaceIsRefused() throws {
        let form = form(try question()) { "/Photos/Web " }
        pick(form.folder, "Other Folder…")
        XCTAssertNil(form.recipe)
        XCTAssertEqual(form.key.stringValue, "Exports cannot go to a folder whose name ends in a space: choose another")
    }

    /// In the photo's own folder the name of the photo, of its RAW or of a sidecar is taken: never that name, which would read as
    /// if the photo were replaced.
    func testBesideThePhotoItHasANumber() throws {
        func file(_ recipe: String, _ first: String, _ companions: [String] = [], count: Int = 1) throws -> String {
            form(try question(recipe, count: count, first: "/Photos/Wedding/" + first, companions: companions)).file.stringValue
        }
        for own in ["to=/Photos/Wedding", "to=./", "to=../Wedding"] {
            XCTAssertEqual(try file(own, "IMG_0042.JPG"), "/Photos/Wedding/IMG_0042 2.jpg", own)
            XCTAssertEqual(try file(own, "IMG_0042.CR3", count: 2), "/Photos/Wedding/IMG_0042 2.jpg", own)
        }
        XCTAssertEqual(try file("format=heic to=./", "a.jpg", ["a.CR3"]), "/Photos/Wedding/a 2.heic")
        XCTAssertEqual(try file("format=heic to=./", "a.jpg", ["a.jpg.xmp"]), "/Photos/Wedding/a 2.heic")
        XCTAssertEqual(try file("format=heic to=./", "a.jpg"), "/Photos/Wedding/a.heic")
        XCTAssertEqual(try file("to=./ name={stem}_web", "a.jpg"), "/Photos/Wedding/a_web.jpg")
        XCTAssertEqual(try file("to=/Photos/Web", "a.jpg"), "/Photos/Web/a.jpg")
    }

    /// The slot of the last answers went from the config: the sheet shows it and says so, and puts nothing else in its place.
    func testASlotThatIsGoneIsNamed() throws {
        let form = form(try question("size=2048 to=3"), slots: ["1": "./Selects"])
        XCTAssertEqual(form.folder.titleOfSelectedItem, "3")
        XCTAssertNil(form.recipe)
        XCTAssertEqual(form.key.stringValue, "Slot 3 is not set: add it under [slots] in config.toml")
        pick(form.folder, "1   Selects  (./Selects)")
        XCTAssertEqual(form.recipe?.text, "format=jpeg size=2048 to=1")
    }

    // MARK: The sheet

    /// Return is Export, wherever the focus is: a field with an action of its own would keep the key. Escape is Cancel. The focus
    /// starts in the name, and Tab goes round to every control, whatever Keyboard navigation in System Settings says.
    func testTheKeyboardReachesAllOfIt() throws {
        let (alert, form) = try fileActions(makeViewer()).exportSheet(question())
        alert.layout()
        let window = alert.window
        XCTAssertEqual(alert.buttons.map(\.title), ["Export", "Cancel"])
        XCTAssertTrue(window.defaultButtonCell === alert.buttons[0].cell)
        XCTAssertEqual(alert.buttons[1].keyEquivalent, "\u{1b}")
        XCTAssertNil(form.size.action)
        XCTAssertNil(form.name.action)
        XCTAssertTrue(window.initialFirstResponder === form.name)
        let controls: [(view: NSView, label: String)] = [
            (form.name, "Name"), (form.file, "New file"), (form.key, "For a key"), (form.format, "Format"), (form.size, "Long side"),
            (form.quality, "Quality"), (form.color, "Color"), (form.metadata, "Metadata"), (form.folder, "Folder"),
        ]
        var reached: [String?] = []
        window.makeFirstResponder(form.name)
        for _ in 0...controls.count {
            var focus = window.firstResponder
            if let editor = focus as? NSTextView, editor.isFieldEditor { focus = editor.delegate as? NSResponder }
            reached.append(controls.first { $0.view === focus }?.label)
            if let editor = window.firstResponder as? NSTextView { editor.insertTab(nil) } else { window.selectNextKeyView(nil) }
        }
        XCTAssertEqual(reached, controls.map(\.label) + ["Name"])
        for control in controls {
            XCTAssertEqual((control.view as? NSControl)?.accessibilityLabel(), control.label)
        }
        XCTAssertFalse(window.isVisible)
    }

    /// The rows are placed by hand: all of it is in the sheet, nothing lies on anything else, and every label is there in full.
    func testNothingOverlaps() throws {
        let form = form(try question(count: 2))
        let views = form.view.subviews
        XCTAssertGreaterThan(views.count, 18)
        for (k, view) in views.enumerated() {
            let rect = view.alignmentRect(forFrame: view.frame)
            XCTAssertTrue(form.view.bounds.insetBy(dx: -0.5, dy: -0.5).contains(rect), "\(view)")
            XCTAssertGreaterThanOrEqual(rect.height, view.intrinsicContentSize.height, "\(view)")
            if let label = view as? NSTextField, !label.isEditable, !label.isSelectable {
                XCTAssertGreaterThanOrEqual(rect.width, label.intrinsicContentSize.width, "\(label.stringValue)")
            }
            for other in views[(k + 1)...] {
                XCTAssertFalse(other.alignmentRect(forFrame: other.frame).insetBy(dx: 0.5, dy: 0.5).intersects(rect), "\(view) \(other)")
            }
        }
    }

    /// An arrow key moves the quality by one, to its ends.
    func testAnArrowKeyIsOnePercent() throws {
        let viewer = try makeViewer(), (alert, form) = try fileActions(viewer).exportSheet(question("quality=98"))
        alert.layout()
        XCTAssertTrue(alert.window.makeFirstResponder(form.quality))
        let up = (kVK_UpArrow, NSUpArrowFunctionKey), right = (kVK_RightArrow, NSRightArrowFunctionKey)
        let down = (kVK_DownArrow, NSDownArrowFunctionKey), left = (kVK_LeftArrow, NSLeftArrowFunctionKey)
        for (key, quality) in [(left, 97), (down, 96), (right, 97), (up, 98), (up, 99), (up, 100), (right, 100)] {
            let character = String(try XCTUnwrap(UnicodeScalar(key.1)))
            form.quality.keyDown(with: keyDown(viewer, keyCode: key.0, characters: character, modifiers: [.numericPad, .function]))
            XCTAssertEqual(form.recipe?.quality, quality)
        }
    }

    /// ⌘C in the sheet, which no menu item sends it, copies the action for a key, whole, and the fields take it too.
    func testTheEditingKeysWorkInEveryField() throws {
        final class Editor: NSTextView {
            var copied = 0
            override func copy(_ sender: Any?) { copied += 1 }  // the pasteboard is left alone
        }
        final class Delegate: NSObject, NSWindowDelegate {
            let editor = Editor(frame: NSRect(x: 0, y: 0, width: 200, height: 24))
            func windowWillReturnFieldEditor(_ sender: NSWindow, to client: Any?) -> Any? { editor }
        }
        let form = form(try question("to=/Photos/A folder with a name that is long enough to take more than the three lines there are "
            + "for the action/and one more in it, so that the end of it does not show in the sheet, but is there all the same/Web"))
        let window = NSWindow(contentRect: form.view.frame, styleMask: [.titled], backing: .buffered, defer: true)  // never ordered in
        window.isReleasedWhenClosed = false
        let delegate = Delegate()
        delegate.editor.isFieldEditor = true
        window.delegate = delegate
        window.contentView?.addSubview(form.view)
        let copy = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
                                                  windowNumber: 0, context: nil, characters: "c", charactersIgnoringModifiers: "c",
                                                  isARepeat: false, keyCode: UInt16(kVK_ANSI_C)))
        for (k, field) in [form.name, form.size, form.key].enumerated() {
            XCTAssertTrue(window.makeFirstResponder(field))
            XCTAssertTrue(form.view.performKeyEquivalent(with: copy))
            XCTAssertEqual(delegate.editor.copied, k + 1)
        }
        XCTAssertEqual(delegate.editor.string, form.key.stringValue)
        XCTAssertEqual(delegate.editor.selectedRange().length, (form.key.stringValue as NSString).length)
        window.makeFirstResponder(form.format)
        XCTAssertFalse(form.view.performKeyEquivalent(with: copy))
    }

    /// A sheet on its window, which AppKit updates after every event while it shows.
    private func sheet(_ start: String = "", in viewer: ViewerWindowController) throws -> (alert: NSAlert, form: ExportForm) {
        let sheet = try fileActions(viewer).exportSheet(question(start))
        sheet.alert.layout()
        return sheet
    }

    /// The long side is what the box holds: a row that the arrow keys pass in its list is told as if it were picked, and Escape
    /// leaves the text there was.
    func testARowOnlyPassedInTheListIsNoAnswer() throws {
        let (alert, form) = try sheet("size=2048", in: makeViewer())
        func pass(_ row: String) {
            let text = form.size.stringValue
            form.size.selectItem(withObjectValue: row)
            form.size.stringValue = text
            alert.window.update()
        }
        pass("1080 px")
        XCTAssertEqual(form.recipe?.text, "format=jpeg size=2048")
        XCTAssertTrue(form.key.stringValue.hasSuffix(" size=2048"), form.key.stringValue)
        type("big", in: form.size)
        pass("4096 px")
        XCTAssertNil(form.recipe)
        XCTAssertFalse(alert.buttons[0].isEnabled)
        form.size.selectItem(withObjectValue: "1600 px")
        alert.window.update()
        XCTAssertEqual(form.recipe?.text, "format=jpeg size=1600")
        XCTAssertTrue(alert.buttons[0].isEnabled)
    }

    /// A syllable that an input method still composes, which no delegate hears of, is in the name that the sheet says, and stays
    /// in composition.
    func testASyllableBeingComposedIsInTheName() throws {
        let (alert, form) = try sheet(in: makeViewer())
        XCTAssertTrue(alert.window.makeFirstResponder(form.name))
        let editor = try XCTUnwrap(form.name.currentEditor() as? NSTextView)
        editor.setSelectedRange(NSRange(location: 6, length: 0))
        editor.insertText(" 김민", replacementRange: NSRange(location: NSNotFound, length: 0))
        for (composed, name) in [("ㅈ", "IMG_0042 김민ㅈ"), ("지", "IMG_0042 김민지")] {
            editor.setMarkedText(composed, selectedRange: NSRange(location: 1, length: 0),
                                 replacementRange: NSRange(location: NSNotFound, length: 0))
            alert.window.update()
            XCTAssertEqual(form.file.stringValue, "/Photos/Wedding/Export/\(name).jpg")
            XCTAssertTrue(editor.hasMarkedText())
        }
    }

    /// An assistive app sets a field without its focus, and nobody is told: Export answers with what the fields hold, or refuses.
    func testExportReadsTheFieldsAgain() throws {
        let viewer = try makeViewer(), actions = try fileActions(viewer), (_, form) = try sheet(in: viewer)
        form.size.cell?.accessibilitySetValue("2048 px", forAttribute: .value)
        XCTAssertEqual(actions.exported(form)?.text, "format=jpeg size=2048")
        XCTAssertNil(toastText(viewer))
        form.name.cell?.accessibilitySetValue("{foo}", forAttribute: .value)
        XCTAssertNil(actions.exported(form))
        XCTAssertTrue(toastText(viewer)?.hasPrefix("Nothing exported: unknown placeholder {foo}") == true, toastText(viewer) ?? "")
    }

    /// An undo that waits for a photo on its way still runs when Export then finds a text that it cannot take.
    func testARefusedAnswerLeavesTheUndosInLineAlone() throws {
        let viewer = try makeViewer(), actions = try fileActions(viewer), urls = writeSequence(3, width: 300, height: 200)
        let out = root.appendingPathComponent("out", isDirectory: true), moving = Hold()
        defer {
            moving.release()
            (FileOperations.movesByCopying, FileOperations.whileCopying) = (false, nil)
        }
        openAndWait(viewer, [urls[0]])
        FileOperations.movesByCopying = true
        FileOperations.whileCopying = { _ in moving.pass() }
        viewer.perform(.move(out.path))
        XCTAssertTrue(spin(30) { moving.isReached }, "it is not being moved")
        viewer.perform(.undo)
        XCTAssertEqual(toastText(viewer), "Undo waits · still moving img00.jpg to out")
        viewer.answerExport = { question in
            let form = actions.exportSheet(question).form
            form.name.cell?.accessibilitySetValue("{foo}", forAttribute: .value)
            return actions.exported(form)
        }
        viewer.perform(.export(nil))
        XCTAssertTrue(toastText(viewer)?.hasPrefix("Nothing exported: unknown placeholder {foo}") == true, toastText(viewer) ?? "")
        moving.release()
        XCTAssertTrue(spin(30) { !viewer.isRunningFileOperation && self.names(out).isEmpty }, "it was not undone: \(names(out))")
        XCTAssertEqual(names(folder), ["img00.jpg", "img01.jpg", "img02.jpg"])
    }

    /// VoiceOver says why Export is off once it has begun to read the sheet, and then every other reason, each once.
    func testEveryReasonIsSaid() throws {
        let (alert, form) = try sheet("to=3", in: makeViewer())
        var said: [String] = []
        form.say = { said.append($0) }
        form.quietTime = 0
        drainMainQueue()
        XCTAssertEqual(said, [], "before the sheet is up")
        alert.window.update()
        XCTAssertEqual(said, [], "in the turn that shows it")
        XCTAssertTrue(spin(30) { !said.isEmpty })
        let slot = "Slot 3 is not set: add it under [slots] in config.toml", size = "The long side is Full size or a number of pixels "
            + "from 16 to 65535"
        XCTAssertEqual(said, [slot])
        for text in ["b", "bi", "2048"] { type(text, in: form.size) }
        alert.window.update()
        XCTAssertEqual(said, [slot, size, slot])
        pick(form.folder, "Export, next to the photo")
        type("b", in: form.size)
        XCTAssertEqual(said, [slot, size, slot, size])
    }

    /// Nothing holds the sheet once it is answered.
    func testNothingOfTheSheetStays() throws {
        let actions = try fileActions(makeViewer())
        weak var form: ExportForm?
        weak var view: NSView?
        try autoreleasepool {
            let sheet = try actions.exportSheet(question())
            (form, view) = (sheet.form, sheet.form.view)
            type("{foo}", in: sheet.form.name)
            XCTAssertNotNil(form)
        }
        XCTAssertTrue(spin(5) { form == nil && view == nil })
    }

    // MARK: The viewer

    /// ⌘E and one Return: a JPEG of the photo on screen, in its size, in `Export` next to it.
    func testTheFirstAnswersExportThePhoto() throws {
        let viewer = try makeViewer(), urls = writeSequence(2, width: 300, height: 200)
        openAndWait(viewer, [urls[1]])
        var asked: ExportQuestion?
        viewer.answerExport = { [unowned self] question in
            asked = question
            return form(question).recipe
        }
        XCTAssertTrue(viewer.handleKey(keyDown(viewer, keyCode: kVK_ANSI_E, characters: "e", modifiers: .command)))
        done(viewer)
        XCTAssertEqual(asked?.title, "Export “img01.jpg”")
        XCTAssertEqual(asked?.informative, "A copy in a new format. Smaller photos keep their size, HDR photos are exported in SDR, and "
            + "nothing is ever replaced. Undo (⌘Z) puts the copy in the Trash.")
        XCTAssertEqual(asked.map { [$0.id, $0.first.name, String($0.count)] }, ["file.export", "img01.jpg", "1"])
        XCTAssertTrue(toastText(viewer)?.hasPrefix("Exported img01.jpg to Export · ") == true, toastText(viewer) ?? "")
        XCTAssertEqual(names(export), ["img01.jpg"])
        let made = try XCTUnwrap(CGImageSourceCreateWithURL(export.appendingPathComponent("img01.jpg") as CFURL, nil))
        let properties = CGImageSourceCopyPropertiesAtIndex(made, 0, nil) as? [CFString: Any]
        XCTAssertEqual([kCGImagePropertyPixelWidth, kCGImagePropertyPixelHeight].map { properties?[$0] as? Int }, [300, 200])
        viewer.perform(.undo)
        done(viewer)
        XCTAssertEqual(names(export), [])
    }

    /// ⇧⌘E asks once for all the picks, a filter's export for what it keeps.
    func testABatchAsksOnce() throws {
        let viewer = try makeViewer()
        _ = try openPicks(viewer)
        var asked: [ExportQuestion] = []
        viewer.answerExport = { question in
            asked.append(question)
            return question.start
        }
        XCTAssertTrue(viewer.handleKey(keyDown(viewer, keyCode: kVK_ANSI_E, characters: "e", modifiers: [.command, .shift])))
        done(viewer)
        XCTAssertTrue(toastText(viewer)?.hasPrefix("Exported 2 picks to Export · ") == true, toastText(viewer) ?? "")
        XCTAssertEqual(names(export), ["img01.jpg", "img03.jpg"])
        XCTAssertTrue(asked.first?.informative.hasPrefix("Copies in a new format.") == true)
        viewer.perform(.batch(.filtered, .export(nil)))
        XCTAssertEqual(toastText(viewer), "No filter on: View › Filter chooses one")
        viewer.perform(.filter("unflagged"))
        viewer.perform(.batch(.filtered, .export(nil)))
        done(viewer)
        XCTAssertEqual(names(export), ["img00.jpg", "img01.jpg", "img02.jpg", "img03.jpg"])
        XCTAssertEqual(asked.map(\.title), ["Export 2 Picks", "Export 2 Photos"])
        XCTAssertEqual(asked.map(\.id), ["batch.picks:file.export", "batch.filtered:file.export"])
        XCTAssertEqual(asked.map(\.first.name), ["img01.jpg", "img00.jpg"])
    }

    /// The answers of the last export are the next sheet's first ones, of one photo or many; a sheet cancelled changes nothing.
    func testTheSheetStartsFromTheLastAnswers() throws {
        let state = ViewerUIState.inMemory(), viewer = try makeViewer(uiState: state)
        _ = try openPicks(viewer)
        var starts: [String] = [], answer: ExportRecipe? = try ExportRecipe("format=heic size=100 to=./Small name={index}")
        viewer.answerExport = { question in
            starts.append(question.start.text)
            return answer
        }
        viewer.perform(.export(nil))
        done(viewer)
        XCTAssertEqual(names(folder.appendingPathComponent("Small")), ["1.heic"])
        answer = nil
        viewer.perform(.batch(.picks, .export(nil)))
        viewer.perform(.export(nil))
        let last = "format=heic size=100 to=./Small name={index}"
        XCTAssertEqual(starts, ["format=jpeg", last, last])
        XCTAssertEqual(state.exportedRecipe(), last)
        // An export by a key of its own leaves them.
        viewer.perform(.export("size=50"))
        done(viewer)
        XCTAssertEqual(state.exportRecipe().text, last)
    }

    func testUnreadableAnswersGiveTheFirstOnes() throws {
        let state = ViewerUIState.inMemory()
        XCTAssertEqual(state.exportRecipe(), ExportRecipe())
        for text in ["size=huge", "", "format=avif", "\u{0}"] {
            state.setExportedRecipe(text)
            XCTAssertEqual(state.exportRecipe(), ExportRecipe(), text)
        }
        state.setExportedRecipe("quality=60")
        XCTAssertEqual(state.exportRecipe().quality, 60)
    }

    func testCancelExportsNothing() throws {
        let viewer = try makeViewer()
        let urls = try openPicks(viewer)
        var asked = 0
        viewer.answerExport = { _ in
            asked += 1
            return nil
        }
        for action in [Action.export(nil), .batch(.picks, .export(nil))] {
            viewer.perform(action)
            XCTAssertFalse(viewer.isRunningFileOperation)
        }
        XCTAssertEqual(asked, 2)
        XCTAssertNil(toastText(viewer))
        XCTAssertEqual(names(folder), urls.map(\.lastPathComponent))
    }

    /// The picks are those there are once the sheet is answered.
    func testThePicksAreReadAgainAfterTheSheet() throws {
        let viewer = try makeViewer()
        _ = try openPicks(viewer)
        viewer.answerExport = { [unowned viewer] question in
            viewer.perform(.flag("pick"))
            return question.start
        }
        viewer.perform(.batch(.picks, .export(nil)))
        done(viewer)
        XCTAssertEqual(names(export), ["img00.jpg", "img01.jpg", "img03.jpg"])
        for name in names(folder) where name.hasSuffix(".jpg") {
            viewer.perform(.jump((viewer.pipeline.files.firstIndex { $0.name == name } ?? 0) - viewer.pipeline.index))
            viewer.perform(.flag("none"))
        }
        viewer.perform(.flag("pick"))
        viewer.answerExport = { [unowned viewer] question in
            viewer.perform(.flag("none"))
            return question.start
        }
        viewer.perform(.batch(.picks, .export(nil)))
        XCTAssertEqual(toastText(viewer), "No picks: P picks the photo on screen")
    }

    /// The answer is for what the sheet named: not for another photo, another folder or another filter that came meanwhile.
    func testTheAnswerIsForWhatWasAsked() throws {
        let viewer = try makeViewer()
        let urls = try openPicks(viewer)
        let other = writeSequence(2, in: root.appendingPathComponent("other", isDirectory: true), prefix: "o", width: 60, height: 40)
        func answer(_ meanwhile: @escaping () -> Void) {
            viewer.answerExport = { question in
                meanwhile()
                return question.start
            }
        }
        answer { [unowned viewer] in viewer.perform(.next) }
        viewer.perform(.export(nil))
        XCTAssertEqual(toastText(viewer), "Nothing exported: another photo is on screen now")
        viewer.perform(.filter("unflagged"))
        answer { [unowned viewer] in viewer.perform(.filter("no_rejects")) }
        viewer.perform(.batch(.filtered, .export(nil)))
        XCTAssertEqual(toastText(viewer), "Nothing exported: the filter was changed first")
        viewer.perform(.filter("none"))
        answer { [unowned self, unowned viewer] in openAndWait(viewer, [other[0]]) }
        viewer.perform(.batch(.picks, .export(nil)))
        XCTAssertEqual(toastText(viewer), "Nothing exported: a folder was opened first")
        done(viewer)
        XCTAssertEqual(names(folder), urls.map(\.lastPathComponent))
        XCTAssertEqual(names(other[0].deletingLastPathComponent()), ["o00.jpg", "o01.jpg"])
    }

    /// A slot that Settings or an editor sets, changes or takes away behind the sheet: the sheet says where the export goes now, and
    /// it goes there.
    func testTheSheetFollowsTheSlots() throws {
        let state = ViewerUIState.inMemory()
        state.setExportedRecipe("size=100 to=web")
        let viewer = try makeViewer(toml: "", uiState: state), url = writeSequence(1, width: 300, height: 200)[0]
        openAndWait(viewer, [url])
        let store: ConfigStore = try XCTUnwrap(property(viewer, "configStore")), actions = try fileActions(viewer)
        func set(_ slots: String) {
            XCTAssertNoThrow(try Data("[slots]\n\(slots)".utf8).write(to: root.appendingPathComponent("config.toml")))
            store.load()
        }
        viewer.answerExport = { [unowned self] question in
            let (alert, form) = actions.exportSheet(question)
            XCTAssertTrue(form.key.stringValue.hasPrefix("Slot web is not set"), form.key.stringValue)
            XCTAssertFalse(alert.buttons[0].isEnabled)
            set("web = \"./A\"")
            XCTAssertEqual(form.folder.titleOfSelectedItem, "web   A  (./A)")
            XCTAssertEqual(form.file.stringValue, abbreviatedPath(folder.path) + "/A/img00.jpg")
            XCTAssertTrue(alert.buttons[0].isEnabled)
            set("other = \"./A\"")
            XCTAssertNil(form.recipe)
            XCTAssertFalse(alert.buttons[0].isEnabled)
            set("web = \"./B\"")
            XCTAssertEqual(form.file.stringValue, abbreviatedPath(folder.path) + "/B/img00.jpg")
            return actions.exported(form)
        }
        viewer.perform(.export(nil))
        done(viewer)
        XCTAssertEqual(names(folder), ["B", "img00.jpg"])
        XCTAssertEqual(names(folder.appendingPathComponent("B")), ["img00.jpg"])
    }

    /// Exported beside itself, the photo's copy has the name that the sheet said.
    func testTheNumberIsTheOneItGets() throws {
        let viewer = try makeViewer(), url = writeSequence(1, width: 300, height: 200)[0]
        openAndWait(viewer, [url])
        let own = folder.path
        var said = ""
        viewer.answerExport = { [unowned self] question in
            let form = form(question) { own }
            pick(form.folder, "Other Folder…")
            said = (form.file.stringValue as NSString).lastPathComponent
            return form.recipe
        }
        viewer.perform(.export(nil))
        done(viewer)
        XCTAssertEqual(said, "img00 2.jpg")
        XCTAssertEqual(names(folder), ["img00 2.jpg", "img00.jpg"])
    }

    /// The sheet is about the photo on screen: a key's list of actions ends there, and does not go on to the next photo behind it.
    func testAListOfActionsEndsAtTheSheet() throws {
        let viewer = try makeViewer(), actions = try fileActions(viewer)
        _ = try openPicks(viewer)
        var answer: ((ExportRecipe?) -> Void)?
        actions.askExport = { _, _, done in answer = done }
        viewer.run([.export(nil), .next])
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "img00.jpg")
        try XCTUnwrap(answer)(ExportRecipe())
        done(viewer)
        XCTAssertEqual(names(export), ["img00.jpg"])
        answer = nil
        viewer.run([.batch(.picks, .export(nil)), .batch(.picks, .flag("none"))])
        try XCTUnwrap(answer)(ExportRecipe())
        done(viewer)
        XCTAssertEqual(names(export), ["img00.jpg", "img01.jpg", "img03.jpg"])
        var name: ((String?) -> Void)?
        actions.askRename = { _, _, done in name = done }
        viewer.run([.batch(.picks, .rename(nil)), .next])
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "img00.jpg")
        try XCTUnwrap(name)(nil)
        name = nil
        viewer.run([.rename(nil), .next])
        try XCTUnwrap(name)("first")
        done(viewer)
        XCTAssertTrue(names(folder).contains("first.jpg"), "\(names(folder))")
        viewer.run([.export("size=50 to=./Small"), .next])
        done(viewer)
        XCTAssertEqual(viewer.pipeline.currentFile?.name, "img01.jpg", "no sheet, no end")
    }

    /// The photo under the name that another app gave it meanwhile is still the one that the sheet asked about.
    func testAPhotoRenamedBehindTheSheetIsExported() throws {
        let viewer = try makeViewer(), url = writeSequence(1, width: 300, height: 200)[0]
        openAndWait(viewer, [url])
        viewer.answerExport = { [unowned self, unowned viewer] question in
            try? FileManager.default.moveItem(at: url, to: folder.appendingPathComponent("b.jpg"))
            XCTAssertTrue(spin(30) { viewer.pipeline.currentFile?.name == "b.jpg" }, "it was not listed")
            return question.start
        }
        viewer.perform(.export(nil))
        done(viewer)
        XCTAssertEqual(names(export), ["b.jpg"])
    }

    /// Behind the sheet no menu key does anything to the photo (⌘⌫ would trash it); without a window there is no sheet.
    func testMenuKeysDoNothingBehindASheet() throws {
        let viewer = try makeViewer(), url = writeSequence(1)[0]
        openAndWait(viewer, [url])
        let window = try XCTUnwrap(viewer.window)
        func can(_ action: Action) -> Bool { viewer.canPerform(action, plainKeyEquivalent: false, keyWindow: nil) }
        let sheet = NSPanel(contentRect: NSRect(x: -30_000, y: -30_000, width: 10, height: 10), styleMask: .borderless,
                            backing: .buffered, defer: true)
        sheet.alphaValue = 0
        sheet.isReleasedWhenClosed = false
        let actions: [Action] = [.trash, .rename(nil), .export(nil), .batch(.picks, .export(nil))]
        XCTAssertEqual(actions.map(can), [true, true, true, true])
        window.beginSheet(sheet)
        XCTAssertEqual(actions.map(can), [false, false, false, false])
        window.endSheet(sheet)
        sheet.orderOut(nil)
        XCTAssertTrue(spin(10) { window.attachedSheet == nil })
        window.close()
        XCTAssertEqual([Action.export(nil), .batch(.picks, .export(nil)), .batch(.filtered, .export(nil))].map(can), [false, false, false])
        viewer.answerExport = { _ in
            XCTFail("asked without a window")
            return nil
        }
        viewer.perform(.export(nil))
        viewer.perform(.batch(.picks, .export(nil)))
    }

    /// The File menu has the three, each on a key that no other item has, the context menu has the photo's, and the help lists them.
    func testTheMenusAndTheHelpNameTheExports() throws {
        let menu = MainMenu.make(keymap: Keymap.default, target: NSObject())
        let file = try XCTUnwrap(menu.items.first { $0.title == "File" }?.submenu)
        let picks = Action.batch(.picks, .export(nil))
        for (action, title, modifiers) in [(Action.export(nil), "Export…", [.command]), (picks, "All Picks: Export…", [.command, .shift]),
                                           (.batch(.filtered, .export(nil)), "Filtered Photos: Export…", nil)]
            as [(Action, String, NSEvent.ModifierFlags?)] {
            let item = try XCTUnwrap(file.items.first { ($0.representedObject as? ActionBox)?.action == action }, title)
            XCTAssertEqual(item.title, title)
            XCTAssertEqual(item.keyEquivalent, modifiers == nil ? "" : "e", title)
            if let modifiers { XCTAssertEqual(item.keyEquivalentModifierMask, modifiers, title) }
        }
        func onE(_ menu: NSMenu) -> [String] {
            menu.items.flatMap { ($0.keyEquivalent.lowercased() == "e" && $0.keyEquivalentModifierMask.contains(.command) ? [$0.title] : [])
                + ($0.submenu.map(onE) ?? []) }
        }
        XCTAssertEqual(onE(menu), ["Export…", "All Picks: Export…"])
        for (section, keys, title) in [("File", "⌘E", "Export…"), ("Rate, Label & Pick", "⇧⌘E", "All Picks: Export…")] {
            let lines = try XCTUnwrap(KeyLabels.helpSections(Keymap.default).first { $0.title == section }).lines
            XCTAssertTrue(lines.contains { $0.keys == keys && $0.title == title }, "\(lines)")
        }
    }
}

private extension NSView {
    var descendants: [NSView] { subviews + subviews.flatMap(\.descendants) }
}
