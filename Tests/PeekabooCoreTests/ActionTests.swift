import XCTest
@testable import PeekabooCore

final class ActionTests: XCTestCase {
    func testSimpleIDsRoundTrip() throws {
        for id in Action.simpleIDs {
            let action = try XCTUnwrap(Action(id: id), id)
            XCTAssertEqual(action.id, id)
        }
    }

    func testArgumentIDs() {
        XCTAssertEqual(Action(id: "nav.jump:+10"), .jump(10))
        XCTAssertEqual(Action(id: "nav.jump:-10"), .jump(-10))
        XCTAssertEqual(Action(id: "zoom.set:2"), .zoomSet(2))
        XCTAssertEqual(Action(id: "pan.edge:top"), .panEdge(.top))
        XCTAssertEqual(Action(id: "file.move:keep"), .move("keep"))
        XCTAssertEqual(Action(id: "file.copy:~/Pictures/Best"), .copy("~/Pictures/Best"))
        XCTAssertEqual(Action(id: "file.copy_picks:ask"), .copyPicks("ask"))
        XCTAssertEqual(Action(id: "file.copy_picks:./_selects"), .copyPicks("./_selects"))
        XCTAssertEqual(Action(id: "view.picks_only"), .picksOnly)
        XCTAssertEqual(Action(id: "view.image_list"), .imageList)
        XCTAssertEqual(Action.imageList.id, "view.image_list")
        XCTAssertEqual(Action.imageList.namespace, "view")
        XCTAssertEqual(Action(id: "view.grid"), .grid)
        XCTAssertEqual(Action.grid.id, "view.grid")
        XCTAssertEqual(Action.grid.namespace, "view")
        XCTAssertEqual(Action(id: "zoom.face"), .zoomFace)
        XCTAssertEqual(Action.zoomFace.id, "zoom.face")
        XCTAssertEqual(Action.zoomFace.namespace, "zoom")
        XCTAssertEqual(Action(id: "zoom.af_point"), .zoomAFPoint)
        XCTAssertEqual(Action.zoomAFPoint.id, "zoom.af_point")
        XCTAssertEqual(Action(id: "view.pixel_grid"), .pixelGrid)
        XCTAssertEqual(Action.pixelGrid.id, "view.pixel_grid")
        XCTAssertEqual(Action.pixelGrid.namespace, "view")
        for (id, action) in [("view.histogram", Action.histogram), ("view.clipping", .clipping),
                             ("view.focus_peaking", .focusPeaking), ("view.exposure_boost", .exposureBoost)] {
            XCTAssertEqual(Action(id: id), action)
            XCTAssertEqual(action.id, id)
            XCTAssertEqual(action.namespace, "view")
        }
        XCTAssertEqual(Action(id: "nav.next_burst"), .nextBurst)
        XCTAssertEqual(Action(id: "nav.prev_burst"), .previousBurst)
        XCTAssertEqual(Action.previousBurst.id, "nav.prev_burst")
        XCTAssertEqual(Action.nextBurst.namespace, "nav")
        XCTAssertEqual(Action(id: "view.bursts"), .bursts)
        XCTAssertEqual(Action.bursts.id, "view.bursts")
        XCTAssertEqual(Action(id: "file.open_with:com.apple.Preview"), .openWith("com.apple.Preview"))
        XCTAssertEqual(Action(id: "meta.rate:3"), .rate(3))
        XCTAssertEqual(Action(id: "meta.label:red"), .label("red"))
        XCTAssertEqual(Action(id: "meta.flag:pick"), .flag("pick"))
        XCTAssertEqual(Action(id: "exec:open -R {path}"), .exec("open -R {path}"))
        for action in [Action.jump(10), .jump(-3), .zoomSet(2), .zoomSet(0.5), .move("1"), .copyPicks("last"), .rate(0),
                       .exec("x {path}"), .copyFiltered("ask"), .filter("label:red")] {
            XCTAssertEqual(Action(id: action.id), action, action.id)
        }
    }

    /// What brings the viewer forward from the thumbnail grid (#115): how the photo is shown, and saving that (#126). The steps,
    /// the marks, the filters and what is done to files stay in the grid, and so does an action that is new, until it is added
    /// here.
    func testWhatIsAboutThePictureOnScreen() throws {
        let inViewer = Set(["zoom.set:2", "pan.edge:top", "view.compare:2"] + Action.simpleIDs.filter {
            ["zoom", "pan"].contains(String($0.prefix { $0 != "." }))
        } + ["view.fullscreen", "view.fullscreen_native", "view.hud", "view.hud_hide", "view.background", "view.help",
             "view.play_pause", "view.frame_next", "view.frame_prev",
             "view.rotate_cw", "view.rotate_ccw", "view.flip_h", "view.flip_v", "file.save_rotation", "view.image_list",
             "view.raw", "view.hdr", "view.pixel_grid", "view.histogram", "view.clipping", "view.focus_peaking",
             "view.exposure_boost", "view.slideshow"])
        let arguments = ["nav.jump:10", "zoom.set:2", "pan.edge:top", "view.compare:2", "view.filter:rejects", "meta.rate:3",
                         "meta.label:red", "meta.flag:pick", "file.move:1", "file.copy:ask", "file.copy_picks:ask",
                         "file.move_rejects:ask", "file.open_with:editor", "exec:true"]
        for id in Action.simpleIDs + arguments {
            XCTAssertEqual(try XCTUnwrap(Action(id: id), id).concernsPicture, inViewer.contains(id), id)
        }
        XCTAssertEqual(inViewer.subtracting(Action.simpleIDs + arguments), [], "no such action")
    }

    /// The filter's ids (#98): each criterion of View › Filter, the photo on screen's label, clearing it, and copying what
    /// it keeps. The picks are `view.picks_only`'s.
    func testFilterIDs() {
        XCTAssertEqual(Action.filters, ["unflagged", "rejects", "no_rejects", "rating:1", "rating:2", "rating:3", "rating:4",
                                        "rating:5", "unrated", "label:red", "label:orange", "label:yellow", "label:green",
                                        "label:blue", "label:purple", "label:gray", "same", "none"])
        for criterion in Action.filters {
            let action = Action.filter(criterion)
            XCTAssertEqual(Action(id: "view.filter:\(criterion)"), action, criterion)
            XCTAssertEqual(action.id, "view.filter:\(criterion)")
            XCTAssertEqual(action.namespace, "view")
            XCTAssertFalse(action.marks)
        }
        XCTAssertEqual(Action(id: "file.copy_filtered:ask"), .copyFiltered("ask"))
        XCTAssertEqual(Action(id: "file.copy_filtered:~/Selects"), .copyFiltered("~/Selects"))
        XCTAssertEqual(Action.copyFiltered("last").namespace, "file")
    }

    /// Every reject at once (#109): to the Trash, or to a move's targets.
    func testRejectsIDs() {
        XCTAssertEqual(Action(id: "file.trash_rejects"), .trashRejects)
        XCTAssertEqual(Action.trashRejects.id, "file.trash_rejects")
        XCTAssertTrue(Action.simpleIDs.contains("file.trash_rejects"))
        for target in ["ask", "last", "rejects", "./_rejects", "~/Rejects"] {
            XCTAssertEqual(Action(id: "file.move_rejects:\(target)"), .moveRejects(target), target)
            XCTAssertEqual(Action.moveRejects(target).id, "file.move_rejects:\(target)")
        }
        XCTAssertEqual(Action.moveRejects("ask").namespace, "file")
        XCTAssertFalse(Action.trashRejects.marks)
        XCTAssertNil(Action(id: "file.move_rejects:"))
        XCTAssertNil(Action(id: "file.trash_rejects:all"))
    }

    /// Auto-advance's toggle is a meta action, and marking then going on goes on in the direction of travel (#102):
    /// backwards, the marks-then-steps lists step back; anything else runs as it is written.
    func testMarkingGoesOnInTheDirectionOfTravel() {
        XCTAssertEqual(Action(id: "meta.auto_advance"), .autoAdvance)
        XCTAssertEqual(Action.autoAdvance.namespace, "meta")
        XCTAssertFalse(Action.autoAdvance.marks)
        XCTAssertTrue([Action.rate(3), .label("red"), .flag("reject")].allSatisfy(\.marks))
        let marked: [[Action]] = [[.flag("reject"), .next], [.rate(3), .next], [.rate(3), .label("red"), .next],
                                  [.rate(3), .next, .next]]
        for actions in marked {
            XCTAssertEqual(Action.inDirectionOfTravel(actions, direction: 1), actions)
            XCTAssertEqual(Action.inDirectionOfTravel(actions, direction: -1), actions.map { $0 == .next ? .previous : $0 })
        }
        let others: [[Action]] = [[.next], [.previous], [.rate(3)], [.copy("3"), .next], [.next, .rate(3)],
                                  [.rate(3), .next, .zoomFit], [.rate(3), .zoomFit, .next], [.flag("pick"), .previous]]
        for actions in others { XCTAssertEqual(Action.inDirectionOfTravel(actions, direction: -1), actions, "\(actions)") }
    }

    /// The selection of the thumbnail grid (#115): its actions, and a batch of what is selected. What goes to another photo, which
    /// Shift extends the selection with, is every `nav.` action and nothing else.
    func testSelectionIDs() {
        for (id, action) in [("select.all", Action.selectAll), ("select.none", .selectNone), ("select.invert", .selectInvert),
                             ("select.again", .selectAgain)] {
            XCTAssertEqual(Action(id: id), action)
            XCTAssertEqual(action.id, id)
            XCTAssertEqual(action.namespace, "select")
            XCTAssertFalse(action.isBatchable, id)
            XCTAssertFalse(action.concernsPicture, "\(id) is the grid's")
        }
        for id in Action.simpleIDs + ["nav.jump:3", "zoom.set:2", "file.move:keep", "meta.rate:3", "pan.edge:left"] {
            XCTAssertEqual(Action(id: id)?.moves, id.hasPrefix("nav."), id)
        }
        XCTAssertEqual(Action(id: "batch.selected:file.move:keep"), .batch(.selected, .move("keep")))
        // What gives files to other apps is for those selected, not for the picks or the filter's photos.
        for action in [Action.share, .reveal, .copyImage, .copyPath, .copyName, .openWithChooser] {
            XCTAssertEqual(Action(id: "batch.selected:\(action.id)"), .batch(.selected, action))
            XCTAssertNil(Action(id: "batch.picks:\(action.id)"))
            XCTAssertNil(Action(id: "batch.filtered:\(action.id)"))
        }
        XCTAssertEqual(Action.batch(.selected, .move("keep")).target, "keep")
        for bad in ["select", "select.", "select.all:1", "select.photos", "batch.selected", "batch.selected:", "batch.selected:select.all",
                    "batch.selected:file.delete", "batch.selected:batch.selected:file.trash", "batch.:file.trash", "batch:file.trash"] {
            XCTAssertNil(Action(id: bad), bad)
        }
    }

    /// A batch (#124): a file action, an `exec:` or a mark (#115) on every pick (`batch.picks:`), every photo the filter keeps
    /// (`batch.filtered:`) or every one selected (`batch.selected:`). Only the actions that make sense on many photos; the inner id
    /// parses as on its own.
    func testBatchIDs() {
        XCTAssertEqual(Action(id: "batch.picks:file.trash"), .batch(.picks, .trash))
        XCTAssertEqual(Action(id: "batch.filtered:file.move:./_out"), .batch(.filtered, .move("./_out")))
        XCTAssertEqual(Action(id: "batch.picks:exec:sips -Z 2048 {path} --out ~/Desktop/{name}"),
                       .batch(.picks, .exec("sips -Z 2048 {path} --out ~/Desktop/{name}")))
        XCTAssertEqual(Action(id: "batch.picks:file.open_with:preview"), .batch(.picks, .openWith("preview")))
        for action in [Action.batch(.picks, .copy("ask")), .batch(.filtered, .exec("a {index}:{count}")),
                       .batch(.filtered, .trash), .batch(.picks, .move("last")), .batch(.picks, .print), .batch(.picks, .rate(4)),
                       .batch(.filtered, .rate(0)), .batch(.filtered, .label("red")), .batch(.picks, .label("none")),
                       .batch(.filtered, .flag("pick")), .batch(.picks, .flag("none")), .batch(.selected, .trash),
                       .batch(.selected, .flag("reject")), .batch(.selected, .export("size=2048"))] {
            XCTAssertEqual(Action(id: action.id), action, action.id)
            XCTAssertEqual(action.namespace, "batch")
        }
        XCTAssertEqual(Action(id: "batch.picks:meta.rate:3"), .batch(.picks, .rate(3)))
        XCTAssertEqual(Action.batch(.picks, .move("keep")).target, "keep")
        XCTAssertEqual(Action.batch(.picks, .exec("x")).target, nil)
        for bad in ["batch.picks", "batch.picks:", "batch.all:file.trash", "batch.picks:file.reveal", "batch.picks:nav.next",
                    "batch.picks:file.delete", "batch.filtered:batch.picks:file.trash", "batch.picks:exec:",
                    "batch.picks:file.move:", "batch.picks:meta.rate:6", "batch.picks:meta.rate:", "batch.filtered:meta.label:pink",
                    "batch.picks:meta.flag:maybe", "batch.picks:meta.auto_advance"] {
            XCTAssertNil(Action(id: bad), bad)
        }
    }

    func testRejectsInvalidIDs() {
        for bad in ["bogus", "nav.jump:0", "nav.jump:x", "zoom.set:-1", "zoom.set:0", "file.move:", "file.copy_picks:",
                    "view.picks_only:all", "view.image_list:open", "meta.rate:6", "view.filter", "view.filter:",
                    "view.filter:picks", "view.filter:rating:0", "view.filter:rating:6", "view.filter:label:none",
                    "view.filter:label:pink", "view.filter:maybe", "view.filter:hold", "file.copy_filtered:",
                    "meta.label:pink", "meta.flag:maybe", "pan.edge:middle", "exec:", "exec:   "] {
            XCTAssertNil(Action(id: bad), bad)
        }
    }

    /// An id another app sends (#134) may be any text: a batch of batches ends at the second, however many there are, and a
    /// text far longer than every id is near none of them.
    func testAnIDOfAnyLengthIsLookedAtInNoTime() {
        XCTAssertNil(Action(id: "batch.picks:batch.picks:file.trash"))
        XCTAssertNil(Action(id: "batch.picks: batch.filtered:file.trash"))
        XCTAssertNil(Action(id: String(repeating: "batch.picks: ", count: 200_000) + "file.trash"))
        let start = Date()
        XCTAssertEqual(Action.suggestion(for: String(repeating: "nav.next", count: 200_000)), "")
        XCTAssertLessThan(Date().timeIntervalSince(start), 1)
        let longest = "file.copy_filtered"
        XCTAssertEqual(Action.suggestion(for: longest + "abc"), " (did you mean \"\(longest)\"?)")
        XCTAssertEqual(Action.suggestion(for: longest + "abcd"), "")
    }

    func testOrientedSize() {
        let info = ImageInfo(pixelWidth: 4000, pixelHeight: 3000, orientation: .right, typeIdentifier: "public.jpeg",
                             hasAlpha: false, hasGainMap: false, frameCount: 1, colorProfileName: nil, exif: [:])
        XCTAssertTrue(info.swapsAxes)
        XCTAssertEqual(info.orientedWidth, 3000)
        XCTAssertEqual(info.orientedHeight, 4000)
    }
}

final class ImageFileTests: XCTestCase {
    func testIdentityIsTheURL() {
        let url = URL(fileURLWithPath: "/tmp/a.jpg")
        let early = ImageFile(url: url, name: "a.jpg", byteSize: 0, modified: 0, fileID: 0)
        let listed = ImageFile(url: url, name: "a.jpg", byteSize: 123, modified: 99, fileID: 7)
        XCTAssertEqual(early, listed)
        XCTAssertEqual(Set([early, listed]).count, 1)
        XCTAssertNotEqual(early.version, listed.version)
    }
}
