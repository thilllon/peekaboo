import AppKit
import ImageIO
import MachO
import UniformTypeIdentifiers
import XCTest
@testable import PeekabooApp
@testable import PeekabooCore

/// The metadata window (`view.metadata`, ⌘I, #121), on a headless viewer: built on first use, it shows every section of
/// the photo on screen, follows it only once browsing pauses, keeps sections collapsed as they were left (also in the
/// next viewer), and makes its map (loading MapKit) only when the GPS section of a photo with GPS shows. The panel is
/// ordered in out of sight, never key.
final class MetadataWindowTests: ViewerTestCase {
    /// A JPEG with EXIF, TIFF and, given a latitude, GPS north and east.
    @discardableResult
    private func writePhoto(_ name: String, gray: CGFloat = 0.4, latitude: Double? = nil,
                            longitude: Double = 2.2945) throws -> URL {
        let url = folder.appendingPathComponent(name)
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let context = CGContext(data: nil, width: 600, height: 400, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(gray: gray, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 600, height: 400))
        var properties: [CFString: Any] = [
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifFNumber: 4.0, kCGImagePropertyExifLensModel: "Lens \(name)"],
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFMake: "Canon", kCGImagePropertyTIFFModel: "EOS R5"],
        ]
        if let latitude {
            properties[kCGImagePropertyGPSDictionary] = [kCGImagePropertyGPSLatitude: latitude,
                                                         kCGImagePropertyGPSLatitudeRef: "N",
                                                         kCGImagePropertyGPSLongitude: longitude,
                                                         kCGImagePropertyGPSLongitudeRef: "E"]
        }
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, context.makeImage()!, properties as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return url
    }

    private func photos(_ count: Int) throws -> [URL] {
        try (0..<count).map { try writePhoto(String(format: "photo%02d.jpg", $0), gray: CGFloat($0) / 10 + 0.1) }
    }

    /// Opens the metadata window and waits until it shows the photo on screen.
    @discardableResult
    private func openMetadata(_ viewer: ViewerWindowController, line: UInt = #line) throws -> MetadataWindowController {
        viewer.perform(.metadata)
        let window = try XCTUnwrap(viewer.metadataWindow, "view.metadata built no window", line: line)
        XCTAssertTrue(spin(10) { window.shownFile != nil && window.shownFile == viewer.pipeline.currentFile },
                      "the window did not show the photo on screen", line: line)
        return window
    }

    private func closeMetadata(_ viewer: ViewerWindowController) {
        if viewer.menuState(for: .metadata) == .on { viewer.perform(.metadata) }
    }

    func testBuiltOnFirstUseItShowsThePhotoOnScreenAndTheKeyTogglesIt() throws {
        let viewer = try makeViewer()
        let urls = try photos(3)
        openAndWait(viewer, [urls[1]])
        XCTAssertNil(viewer.metadataWindow, "nothing of it before it is asked for")
        XCTAssertEqual(viewer.menuState(for: .metadata), .off)
        XCTAssertTrue(viewer.canPerform(.metadata, plainKeyEquivalent: false, keyWindow: nil))

        let window = try openMetadata(viewer)
        XCTAssertTrue(window.isOpen)
        XCTAssertEqual(viewer.menuState(for: .metadata), .on)
        XCTAssertFalse(window.window?.isKeyWindow ?? true, "the keys stay with the viewer")
        XCTAssertEqual(window.shownFile?.url, urls[1])
        XCTAssertEqual(window.shownSections.map(\.title), ["Image", "EXIF", "TIFF", "JFIF"])
        XCTAssertTrue(window.shownSections.allSatisfy(\.expanded), "expanded unless collapsed before")
        XCTAssertEqual(window.report?.sections.first { $0.title == "EXIF" }?.fields.first { $0.name == "Lens Model" }?.value,
                       "Lens photo01.jpg")
        // A right-click on a field offers to copy it, to the pasteboard that the viewer copies to: here one of its own.
        let list = window.listView
        let lens = try XCTUnwrap(window.rows.firstIndex { row in
            if case .field(let i, let j) = row { return window.report?.sections[i].fields[j].name == "Lens Model" }
            return false
        })
        XCTAssertEqual(list.row(at: CGFloat(lens) * MetadataListView.rowHeight + 9), lens)
        let point = list.convert(NSPoint(x: 40, y: CGFloat(lens) * MetadataListView.rowHeight + 9), to: nil)
        let menu = list.menu(for: NSEvent.mouseEvent(with: .rightMouseDown, location: point, modifierFlags: [], timestamp: 0,
                                                     windowNumber: window.window?.windowNumber ?? 0, context: nil,
                                                     eventNumber: 0, clickCount: 1, pressure: 1)!)
        XCTAssertEqual(menu?.items.map { $0.representedObject as? String },
                       ["Lens photo01.jpg", "Lens Model: Lens photo01.jpg"])
        menu?.performActionForItem(at: 1)
        let actions: FileActions = try XCTUnwrap(property(viewer, "$__lazy_storage_$_fileActions"))
        XCTAssertEqual(actions.pasteboard().string(forType: .string), "Lens Model: Lens photo01.jpg")
        XCTAssertNotEqual(actions.pasteboard().name, .general)
        actions.pasteboard().releaseGlobally()

        viewer.perform(.metadata)
        XCTAssertFalse(window.isOpen)
        XCTAssertEqual(viewer.menuState(for: .metadata), .off)
        viewer.perform(.metadata)
        XCTAssertTrue(viewer.metadataWindow === window, "built once")
        XCTAssertTrue(window.isOpen)

        XCTAssertEqual(Keymap.default.resolve(try KeyChord.parseSequence("cmd+i"), context: .normal), .actions([.metadata]))
        XCTAssertEqual(Action(id: "view.metadata"), .metadata)
        XCTAssertEqual(Action.metadata.id, "view.metadata")
        closeMetadata(viewer)
    }

    /// Steps in a row ask for nothing: only the photo browsing stops on is read and shown, once.
    func testItFollowsThePhotoOnScreenOnlyOnceBrowsingPauses() throws {
        let viewer = try makeViewer()
        let urls = try photos(8)
        openAndWait(viewer, [urls[0]])
        let window = try openMetadata(viewer)
        let applied = window.applied
        // A quiet time far longer than the steps, so that a stalled run loop (a loaded parallel run) cannot make a
        // pause of them; shortened once they are done, which the check already waiting reads when it fires.
        viewer.metadataQuietTime = 2
        for _ in 0..<5 {
            viewer.perform(.next)
            spin(0.06)
            XCTAssertEqual(window.requestedFile?.url, urls[0], "nothing asked for while browsing")
        }
        viewer.metadataQuietTime = 0.4
        XCTAssertEqual(viewer.pipeline.currentFile?.url, urls[5])
        XCTAssertTrue(spin(5) { window.shownFile?.url == urls[5] }, "the window did not follow the photo browsing stopped on")
        spin(0.6)
        XCTAssertEqual(window.applied, applied + 1, "one update, at the pause")
        XCTAssertEqual(window.report?.sections.first { $0.title == "EXIF" }?.fields.first { $0.name == "Lens Model" }?.value,
                       "Lens photo05.jpg")

        // Closed, it follows nothing; opened again, the photo on screen at once.
        viewer.perform(.metadata)
        viewer.perform(.next)
        spin(0.6)
        XCTAssertEqual(window.requestedFile?.url, urls[5])
        viewer.perform(.metadata)
        XCTAssertTrue(spin(5) { window.shownFile?.url == urls[6] })
        closeMetadata(viewer)
    }

    /// A photo written in place (a new size or date: its `version`) is read again; opened on no photo, the window says so.
    func testAFileWrittenInPlaceIsReadAgainAndNoPhotoShows() throws {
        let window = MetadataWindowController(uiState: .inMemory(), presentation: .headless)
        var reads: [String] = []
        let lock = NSLock()
        window.read = { file in
            lock.withLock { reads.append(file.version) }
            return MetadataReport(sections: [.init("EXIF", [.init("Lens Model", file.version)])])
        }
        window.display(nil)
        XCTAssertEqual(window.applied, 1, "no photo: shown at once")
        XCTAssertNil(window.shownFile)
        XCTAssertNil(window.report)
        window.display(nil)
        XCTAssertEqual(window.applied, 1, "asked for already")

        let url = folder.appendingPathComponent("a.jpg")
        let first = ImageFile(url: url, name: "a.jpg", byteSize: 100, modified: 1, fileID: 1)
        window.display(first)
        XCTAssertTrue(spin(5) { window.applied == 2 })
        window.display(first)
        let saved = ImageFile(url: url, name: "a.jpg", byteSize: 120, modified: 2, fileID: 1)
        window.display(saved)
        XCTAssertTrue(spin(5) { window.applied == 3 }, "the version written in place was not read")
        XCTAssertEqual(window.report?.sections.first?.fields.first?.value, saved.version)
        XCTAssertEqual(window.shownFile?.version, saved.version)
        XCTAssertEqual(lock.withLock { reads }, [first.version, saved.version], "each version read once")
    }

    /// The photo on screen saved over by another app: the viewer shows the new version, and the window reads it.
    func testThePhotoOnScreenSavedOverIsReadAgain() throws {
        let viewer = try makeViewer()
        let urls = try photos(2)
        openAndWait(viewer, [urls[0]])
        viewer.metadataQuietTime = 0.1
        let window = try openMetadata(viewer)
        let lens = { window.report?.sections.first { $0.title == "EXIF" }?.fields.first { $0.name == "Lens Model" }?.value }
        XCTAssertEqual(lens(), "Lens photo00.jpg")
        let other = try writePhoto("other.jpg", gray: 0.9)
        _ = try FileManager.default.replaceItemAt(urls[0], withItemAt: other)
        XCTAssertTrue(spin(10) { lens() == "Lens other.jpg" }, "the window kept the old version's metadata")
        closeMetadata(viewer)
    }

    /// A section collapsed stays collapsed for the next photo and in the next viewer's window; expanded again, it is
    /// forgotten.
    func testCollapsedSectionsAreRemembered() throws {
        let state = ViewerUIState.inMemory()
        let viewer = try makeViewer(uiState: state)
        let urls = try photos(2)
        openAndWait(viewer, [urls[0]])
        viewer.metadataQuietTime = 0.1
        let window = try openMetadata(viewer)
        // A click on its header collapses a section.
        let exifHeader = try XCTUnwrap(window.rows.firstIndex { row in
            if case .header(let i) = row { return window.report?.sections[i].title == "EXIF" } else { return false }
        })
        let list = window.listView
        let point = list.convert(NSPoint(x: 40, y: CGFloat(exifHeader) * MetadataListView.rowHeight + 5), to: nil)
        list.mouseDown(with: NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [], timestamp: 0,
                                                windowNumber: window.window?.windowNumber ?? 0, context: nil,
                                                eventNumber: 0, clickCount: 1, pressure: 1)!)
        XCTAssertEqual(state.collapsedSections(), ["EXIF"])
        viewer.perform(.next)
        XCTAssertTrue(spin(5) { window.shownFile?.url == urls[1] })
        XCTAssertEqual(window.shownSections.filter { !$0.expanded }.map(\.title), ["EXIF"])
        // Its header stays, its fields are no rows.
        let exif = try XCTUnwrap(window.report?.sections.firstIndex { $0.title == "EXIF" })
        XCTAssertTrue(window.rows.contains(.header(exif)))
        XCTAssertFalse(window.rows.contains { if case .field(exif, _) = $0 { return true } else { return false } })
        XCTAssertEqual(window.rows.count, window.report.map { $0.sections.count + $0.sections.filter { $0.title != "EXIF" }
            .reduce(0) { $0 + $1.fields.count } })
        closeMetadata(viewer)
        viewer.window?.close()
        spin(0.05)

        let next = try makeViewer(uiState: state)
        openAndWait(next, [urls[0]])
        let again = try openMetadata(next)
        XCTAssertEqual(again.shownSections.filter { !$0.expanded }.map(\.title), ["EXIF"])
        again.setSection("EXIF", expanded: true)
        XCTAssertEqual(state.collapsedSections(), [])
        closeMetadata(next)
    }

    /// No map for a photo without GPS or while its section is collapsed; expanded, the map (MapKit) shows the place.
    func testTheMapIsMadeOnlyWhenTheGPSSectionShows() throws {
        let state = ViewerUIState.inMemory(collapsedSections: ["GPS"])
        let viewer = try makeViewer(uiState: state)
        let plain = try writePhoto("a.jpg")
        try writePhoto("b.jpg", latitude: 48.8584)
        openAndWait(viewer, [plain])
        viewer.metadataQuietTime = 0.1
        let window = try openMetadata(viewer)
        XCTAssertNil(window.report?.location)
        XCTAssertFalse(window.shownSections.contains { $0.title == "GPS" })
        viewer.perform(.next)
        XCTAssertTrue(spin(5) { window.shownFile?.name == "b.jpg" })
        XCTAssertEqual(window.shownSections.first { $0.title == "GPS" }?.expanded, false)
        XCTAssertNil(window.map, "collapsed: no map")
        XCTAssertFalse(window.rows.contains(.map))

        window.setSection("GPS", expanded: true)
        XCTAssertFalse(window.rows.contains(.map), "the rows show at once, the map once MapKit is loaded")
        spin(5) { window.map != nil && window.rows.contains(.map) }
        guard let map = window.map else { throw XCTSkip("MapKit is not available") }
        XCTAssertTrue(MapPane.isFrameworkLoaded)
        let gps = try XCTUnwrap(window.report?.sections.firstIndex { $0.title == "GPS" })
        let header = try XCTUnwrap(window.rows.firstIndex(of: .header(gps)))
        XCTAssertEqual(window.rows[header + 1], .map, "the map first in its section")
        let center = try XCTUnwrap(map.center)
        XCTAssertEqual(center.latitude, 48.8584, accuracy: 1e-3)
        XCTAssertEqual(center.longitude, 2.2945, accuracy: 1e-3)
        XCTAssertEqual(state.collapsedSections(), [])
        closeMetadata(viewer)
    }

    /// Its close button ends it as ⌘I does; the viewer's close closes it.
    func testClosingTheWindowOrTheViewerEndsIt() throws {
        let viewer = try makeViewer()
        let urls = try photos(2)
        openAndWait(viewer, [urls[0]])
        let window = try openMetadata(viewer)
        window.window?.performClose(nil)
        XCTAssertFalse(window.isOpen)
        XCTAssertEqual(viewer.menuState(for: .metadata), .off)
        viewer.perform(.metadata)
        XCTAssertTrue(window.isOpen)
        viewer.window?.close()
        spin(0.05)
        XCTAssertFalse(window.isOpen, "closed with the viewer")
    }

    /// The interactive window keeps its autosave name after `NSWindowController.init(window:)` (which clears it on
    /// macOS 26), so a resize is saved under it from the start (#189); a headless one has none (#182). Neither is shown.
    func testOnlyTheInteractiveWindowKeepsItsAutosaveName() throws {
        let key = "NSWindow Frame \(MetadataWindowController.frameAutosaveName)"
        let defaults = UserDefaults.standard
        let previous = defaults.object(forKey: key)
        defer { defaults.set(previous, forKey: key) }
        let interactive = MetadataWindowController(uiState: .inMemory(), presentation: .interactive)
        let headless = MetadataWindowController(uiState: .inMemory(), presentation: .headless)
        defer { interactive.window?.close(); headless.window?.close() }
        let window = try XCTUnwrap(interactive.window)
        XCTAssertEqual(window.frameAutosaveName, MetadataWindowController.frameAutosaveName)
        XCTAssertEqual(headless.window?.frameAutosaveName, "")
        window.setFrame(NSRect(x: 120, y: 140, width: 430, height: 370), display: false)
        spin(0.1)
        // "x y width height screen-x screen-y screen-width screen-height"
        XCTAssertEqual(defaults.string(forKey: key)?.split(separator: " ").dropFirst(2).prefix(2), ["430", "370"],
                       "the metadata window's resize was not saved under \(MetadataWindowController.frameAutosaveName)")
        XCTAssertFalse(window.isVisible)
    }

    /// MapKit is loaded on first use only: nothing of the app (built into this test bundle) links it, so launch never
    /// loads it. Nor PDFKit and Quartz, which printing (#133) does without.
    func testNothingLinksMapKitOrPDFKit() throws {
        var info = Dl_info()
        let metadata = unsafeBitCast(MetadataWindowController.self as AnyClass, to: UnsafeRawPointer.self)
        XCTAssertNotEqual(dladdr(metadata, &info), 0)
        let header = try XCTUnwrap(info.dli_fbase?.assumingMemoryBound(to: mach_header_64.self))
        var libraries: [String] = []
        var command = UnsafeRawPointer(header).advanced(by: MemoryLayout<mach_header_64>.size)
        for _ in 0..<header.pointee.ncmds {
            let load = command.assumingMemoryBound(to: load_command.self).pointee
            if [UInt32(LC_LOAD_DYLIB), UInt32(LC_LOAD_WEAK_DYLIB), UInt32(LC_REEXPORT_DYLIB), LC_LOAD_UPWARD_DYLIB]
                .contains(load.cmd) {
                let dylib = command.assumingMemoryBound(to: dylib_command.self).pointee
                libraries.append(String(cString: command.advanced(by: Int(dylib.dylib.name.offset))
                    .assumingMemoryBound(to: CChar.self)))
            }
            command = command.advanced(by: Int(load.cmdsize))
        }
        XCTAssertTrue(libraries.contains { $0.contains("AppKit.framework") }, "\(libraries)")
        for name in ["/MapKit.framework", "/PDFKit.framework", "/Quartz.framework"] {
            XCTAssertFalse(libraries.contains { $0.contains(name) }, "\(name) in \(libraries)")
        }
    }
}
