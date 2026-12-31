import XCTest
@testable import PeekabooCore

/// Which cards an import finds, and which files on them (#131).
final class ImportSourceTests: ImportTestCase {
    private func paths(_ source: ImportSource) throws -> [String] {
        try XCTUnwrap(source.list()).files.map { String($0.url.path.dropFirst(source.root.path.count + 1)) }
    }

    func testEveryVisibleFileOfDCIMAndTheClipFoldersIsFound() throws {
        for path in ["DCIM/101CANON/IMG_0002.JPG", "DCIM/100CANON/IMG_0001.CR3", "DCIM/100CANON/IMG_0001.JPG",
                     "DCIM/100CANON/IMG_0001.WAV", "DCIM/100CANON/IMG_0001.xmp", "DCIM/100CANON/unknown.xyz", "DCIM/100CANON/.hidden.JPG",
                     "DCIM/.Trashes/IMG_0009.JPG", "PRIVATE/M4ROOT/CLIP/C0001.MP4", "PRIVATE/M4ROOT/THMBNL/C0001T01.JPG",
                     "PRIVATE/AVCHD/BDMV/STREAM/00001.MTS", "MISC/AUTPRINT.MRK", "top.JPG"] {
            try write("EOS_DIGITAL/" + path)
        }
        let card = try source("EOS_DIGITAL")
        XCTAssertTrue(card.isCard)
        XCTAssertEqual(try paths(card), ["DCIM/100CANON/IMG_0001.CR3", "DCIM/100CANON/IMG_0001.JPG", "DCIM/100CANON/IMG_0001.WAV",
                                         "DCIM/100CANON/IMG_0001.xmp", "DCIM/100CANON/unknown.xyz", "DCIM/101CANON/IMG_0002.JPG",
                                         "PRIVATE/M4ROOT/CLIP/C0001.MP4", "PRIVATE/AVCHD/BDMV/STREAM/00001.MTS"])
        // A folder without a DCIM: all of it, with its subfolders.
        let folder = try source("EOS_DIGITAL/PRIVATE")
        XCTAssertFalse(folder.isCard)
        XCTAssertEqual(try paths(folder), ["AVCHD/BDMV/STREAM/00001.MTS", "M4ROOT/CLIP/C0001.MP4", "M4ROOT/THMBNL/C0001T01.JPG"])
        XCTAssertNil(try card.list(isStopped: { true }))
    }

    /// What somebody adds is read whole, also when a card was copied into it: what lies beside the `DCIM` may be photos too.
    func testAnAddedFolderIsReadWholeAlsoWithADCIM() throws {
        for path in ["DCIM/100NIKON/IMG_0001.JPG", "DCIM/100NIKON/NC_FLLST.DAT", "Drone/DJI_0001.JPG", "top.JPG"] { try write("Shoot/" + path) }
        let added = try folder("Shoot")
        XCTAssertFalse(added.isCard)
        XCTAssertEqual(try paths(added), ["top.JPG", "DCIM/100NIKON/IMG_0001.JPG", "Drone/DJI_0001.JPG"], "all but the camera's list")
        XCTAssertEqual(try paths(source("Shoot")), ["DCIM/100NIKON/IMG_0001.JPG"], "a card has a place for its photos")
    }

    /// Every volume counts its folders from the same numbers: two disks in one folder are two, and a folder that comes again on one
    /// disk (as a damaged card may have it) is read once, which is said.
    func testAFolderIsKnownByItsDiskToo() throws {
        for path in ["A/DCIM/IMG_0001.JPG", "B/DCIM/IMG_0002.JPG"] { try write("Volumes/" + path) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Volumes/C"), withIntermediateDirectories: true)
        defer { ImportSource.identity = nil }
        let volumes = try folder("Volumes")
        func number(_ url: URL) -> UInt64 { url.lastPathComponent == "Volumes" ? 1 : url.lastPathComponent == "DCIM" ? 3 : 2 }
        ImportSource.identity = { url in (url.path.contains("/Volumes/A") ? 1 : url.path.contains("/Volumes/B") ? 2 : 3, number(url)) }
        XCTAssertEqual(try volumes.list(), try .init(files: ["A/DCIM/IMG_0001.JPG", "B/DCIM/IMG_0002.JPG"].map(file)))
        ImportSource.identity = { url in (1, number(url)) }
        XCTAssertEqual(try volumes.list(), try .init(files: ["A/DCIM/IMG_0001.JPG"].map(file),
                                                     unread: ["Volumes/B: it is the same folder as Volumes/A"]), "nothing is in C")
    }

    private func file(_ path: String) throws -> ImageFile {
        let url = root.appendingPathComponent("Volumes/" + path)
        return try XCTUnwrap(FolderScanner.listBulk(url.deletingLastPathComponent())?.first { $0.name == url.lastPathComponent })
    }

    func testSourcesOfOneNameAreToldApart() throws {
        for path in ["Canon/DCIM", "Nikon/DCIM", "x/a/CARD", "y/a/CARD", "EOS"] { try write(path + "/IMG_0001.JPG") }
        let all = try ["Canon/DCIM", "EOS", "Nikon/DCIM", "x/a/CARD", "y/a/CARD"].map(folder)
        let apart = ImportSource.apart(all)
        XCTAssertEqual(apart.map(\.name), ["Canon/DCIM", "EOS", "Nikon/DCIM", "x/a/CARD", "y/a/CARD"])
        XCTAssertEqual(apart.map(\.root), all.map(\.root))
        XCTAssertEqual(apart[0].title(of: apart[0].root.appendingPathComponent("IMG_0001.JPG")), "Canon/DCIM/IMG_0001.JPG")
        XCTAssertEqual(ImportSource.apart([all[0], all[1]]).map(\.name), ["DCIM", "EOS"])
    }

    /// The disk of a folder may come back under another device number: then the source is what was listed last, or every file that
    /// cannot be read would say that the folder was taken out.
    func testASourceIsWhatItWasWhenItWasListed() throws {
        try write("CARD/DCIM/IMG_0001.JPG")
        var card = try source("CARD")
        card.device += 1
        XCTAssertFalse(card.isThere)
        XCTAssertTrue(card.refreshed().isThere)
        try FileManager.default.removeItem(at: card.root)
        XCTAssertFalse(card.refreshed().isThere)
    }

    func testLinksPackagesAndCameraListsAreLeftOut() throws {
        try write("CARD/DCIM/100NIKON/DSC_0001.NEF")
        try write("CARD/DCIM/100NIKON/NC_FLLST.DAT")
        try write("CARD/DCIM/CANONMSC/M0100.CTG")
        try write("Old/Photos.photoslibrary/originals/IMG_0001.JPG")
        try write("Old/list.ctg")
        try write("Old/IMG_0002.JPG")
        let fm = FileManager.default
        try fm.createSymbolicLink(at: root.appendingPathComponent("CARD/DCIM/100NIKON/DSC_0002.NEF"),
                                  withDestinationURL: root.appendingPathComponent("CARD/DCIM/100NIKON/DSC_0001.NEF"))
        try fm.createSymbolicLink(at: root.appendingPathComponent("Old/more"), withDestinationURL: root.appendingPathComponent("CARD"))
        XCTAssertEqual(try paths(source("CARD")), ["DCIM/100NIKON/DSC_0001.NEF"])
        XCTAssertEqual(try paths(source("Old")), ["IMG_0002.JPG", "list.ctg"], "a list means something off a card only")
        XCTAssertNil(ImportSource(folder: root.appendingPathComponent("Old/more")), "a link is no source")
    }

    /// The newest photo or clip tells a card that was put in again from one with new photos: what else is on a card does not.
    func testTheNewestIsAPhotoOrAClip() throws {
        func newest() throws -> String? { try XCTUnwrap(source("CARD").list()).newest?.name }
        try write("CARD/DCIM/100CANON/IMG_0001.XMP", at: noon + 9)
        try write("CARD/DCIM/100CANON/IMG_0001.THM", at: noon + 9)
        XCTAssertNil(try newest())
        try write("CARD/DCIM/100CANON/IMG_0002.CR3", at: noon + 2)
        try write("CARD/DCIM/100CANON/IMG_0001.JPG", at: noon + 1)
        XCTAssertEqual(try newest(), "IMG_0002.CR3")
        try write("CARD/PRIVATE/M4ROOT/CLIP/C0001.MP4", at: noon + 3)
        XCTAssertEqual(try newest(), "C0001.MP4")
    }

    /// The volumes of a test, each a folder with a `DCIM` unless it is said to have none.
    private func volume(_ name: String, isLocal: Bool = true, owner: uid_t = 501, hasPhotos: Bool = true) throws -> AppInstall.Volume {
        let url = root.appendingPathComponent("Volumes/" + name, isDirectory: true)
        try FileManager.default.createDirectory(at: hasPhotos ? url.appendingPathComponent("DCIM") : url, withIntermediateDirectories: true)
        return AppInstall.Volume(url: url, isReadOnly: false, isLocal: isLocal, owner: owner)
    }

    private var volumesPath: String { root.path + "/Volumes/" }

    func testOnlyRemovableOrCameraVolumesAreLookedAt() throws {
        let disks = ["EOS_DIGITAL": DiskDescription(isRemovable: true, fileSystem: "exfat", volumeName: "EOS_DIGITAL"),
                     "EOS_DIGITAL 1": DiskDescription(isRemovable: false, fileSystem: "exfat", volumeName: "EOS_DIGITAL"),
                     "LUMIX": DiskDescription(isRemovable: false, fileSystem: "msdos", volumeName: ""),
                     "Formatted": DiskDescription(isRemovable: true, fileSystem: "hfs", volumeName: "Formatted"),
                     "Archive": DiskDescription(isRemovable: false, fileSystem: "apfs", volumeName: "Archive"),
                     "Stick": DiskDescription(isRemovable: true, fileSystem: "exfat", volumeName: "Stick")]
        let volumes = try ["EOS_DIGITAL", "EOS_DIGITAL 1", "LUMIX", "Formatted", "Archive"].map { try volume($0) }
            + [volume("Stick", hasPhotos: false), volume("Unknown")]
        let cards = ImportSource.cards(in: volumes, under: volumesPath, user: 501) { disks[$0.lastPathComponent] }
        XCTAssertEqual(cards.map(\.name), ["EOS_DIGITAL", "EOS_DIGITAL 1", "LUMIX", "Formatted"])
        XCTAssertEqual(cards.map(\.label), ["EOS_DIGITAL", "EOS_DIGITAL", "LUMIX", "Formatted"], "{card} is the volume's own name")
        XCTAssertTrue(cards.allSatisfy(\.isCard))
    }

    /// What goes with a card that is ejected: what else is on it, and never a card that lies in the other slot of its reader.
    func testAllVolumesOfACardGoWithIt() throws {
        func disk(_ media: Set<UInt64>, isRemovable: Bool = true, isEjectable: Bool = true) -> DiskDescription {
            DiskDescription(isRemovable: isRemovable, fileSystem: "exfat", volumeName: "", isEjectable: isEjectable, media: media)
        }
        let disks = ["CARD": disk([1]), "Other slot": disk([2]), "First": disk([3]), "Second": disk([3]), "System": disk([3]),
                     "Reader": disk([4], isRemovable: false), "Drive": disk([5], isRemovable: false),
                     "Drive 2": disk([5, 6], isRemovable: false), "Built in": disk([7], isRemovable: false, isEjectable: false),
                     "Unknown": disk([]), "Unknown 2": disk([])]
        var volumes = try disks.keys.sorted().map { try volume($0, hasPhotos: $0 != "System") }
        volumes.append(try volume("Share", isLocal: false))
        let cards = ImportSource.cards(in: volumes, under: volumesPath, user: 501) { disks[$0.lastPathComponent] }
        func ejected(_ name: String, isAdded: Bool = false) throws -> [String] {
            let source = try isAdded ? folder("Volumes/" + name) : XCTUnwrap(cards.first { $0.name == name }, name)
            return source.ejected(among: volumes) { url in
                XCTAssertNotEqual(url.lastPathComponent, "Share")
                return disks[url.lastPathComponent]
            }.map(\.lastPathComponent)
        }
        XCTAssertEqual(try ejected("CARD"), ["CARD"])
        XCTAssertEqual(try ejected("First"), ["First", "Second", "System"])
        XCTAssertEqual(try ejected("Second"), ["Second", "First", "System"], "its own is the first")
        XCTAssertEqual(try ejected("Reader"), ["Reader"], "a card, though its reader calls it a fixed disk")
        XCTAssertEqual(try ejected("Drive"), [], "somebody's drive, with other volumes")
        XCTAssertEqual(try ejected("Built in"), [])
        XCTAssertEqual(try ejected("Unknown"), [], "nothing says what else would go")
        XCTAssertEqual(try ejected("CARD", isAdded: true), [], "a folder that was added")
        volumes.removeAll { $0.url.lastPathComponent == "CARD" }
        XCTAssertEqual(try ejected("CARD"), [], "not mounted any more, though the folder is there")
        try FileManager.default.removeItem(at: root.appendingPathComponent("Volumes/First"))
        XCTAssertEqual(try ejected("First"), [], "gone")
    }

    func testDiskImagesSharesAndOtherAccountsVolumesAreNeverRead() throws {
        let image = try volume("Image"), share = try volume("Share", isLocal: false), other = try volume("Other", owner: 502)
        let system = try volume("System", owner: 0)
        var asked: [String] = []
        func cards(_ volumes: [AppInstall.Volume], under: String? = nil) -> [String] {
            ImportSource.cards(in: volumes, under: under ?? volumesPath, user: 501) { url in
                asked.append(url.lastPathComponent)
                return DiskDescription(isDiskImage: url.lastPathComponent == "Image", isRemovable: true, fileSystem: "exfat", volumeName: "")
            }.map(\.name)
        }
        XCTAssertEqual(cards([image, share, other, system]), ["System"], "one that no person mounted is this user's too")
        XCTAssertEqual(asked, ["Image", "System"], "a share and another account's volume are not even described")
        XCTAssertEqual(cards([system], under: "/Volumes/"), [])
        XCTAssertEqual(cards([system, system]), ["System"], "of two that are mounted at one place only one can be seen")
    }

    func testACardThatMacOSKeepsFromPeekabooIsStillThere() throws {
        try XCTSkipIf(geteuid() == 0, "root may read everything")
        let card = try volume("CARD")
        chmod(card.url.path, 0)
        let cards = ImportSource.cards(in: [card], under: volumesPath, user: 501) { _ in
            DiskDescription(isRemovable: true, fileSystem: "exfat", volumeName: "CARD")
        }
        XCTAssertEqual(cards.map(\.name), ["CARD"])
        XCTAssertThrowsError(try cards.first?.list()) { XCTAssertEqual(FolderScanner.posixCode($0), EACCES) }
    }

    func testAFolderThatCannotBeListedIsNamed() throws {
        try XCTSkipIf(geteuid() == 0, "root may read everything")
        try write("CARD/DCIM/100CANON/IMG_0001.JPG")
        try write("CARD/DCIM/101CANON/IMG_0002.JPG")
        chmod(root.appendingPathComponent("CARD/DCIM/101CANON").path, 0)
        let listing = try XCTUnwrap(source("CARD").list())
        XCTAssertEqual(listing.files.map(\.name), ["IMG_0001.JPG"])
        XCTAssertEqual(listing.unread, ["CARD/DCIM/101CANON: Permission denied"])
    }

    /// On a damaged card a name may be there of which nothing can be looked up: macOS leaves it out of a listing without a word, so
    /// it is said. What is left out and can be looked up (it came meanwhile) is a file like the others.
    func testWhatAListingLeavesOutIsSaidOrFound() throws {
        for path in ["100CANON/IMG_0001.JPG", "101CANON/IMG_0004.JPG"] { try write("CARD/DCIM/" + path) }
        let card = try source("CARD"), folder = root.appendingPathComponent("CARD/DCIM/100CANON")
        defer { ImportSource.names = nil }
        var looks = 0
        ImportSource.names = { url, names in
            guard url.lastPathComponent == "100CANON" else { return names }
            looks += 1
            guard looks == 1 else { return names + ["IMG_0002.JPG"] }
            // (The listing has been made.)
            try? Data([1, 2, 3]).write(to: folder.appendingPathComponent("IMG_0003.JPG"))
            _ = try? self.write("CARD/DCIM/100CANON/more/IMG_0005.JPG")
            try? FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("link.JPG"), withDestinationURL: folder)
            try? Data().write(to: folder.appendingPathComponent("hidden.JPG"))
            chflags(folder.appendingPathComponent("hidden.JPG").path, UInt32(UF_HIDDEN))
            return names + ["IMG_0002.JPG", "IMG_0003.JPG", "deleted.JPG", "hidden.JPG", "link.JPG", "more", ".Trashes"]
        }
        let listing = try XCTUnwrap(card.list())
        XCTAssertEqual(listing.files.map(\.name), ["IMG_0001.JPG", "IMG_0003.JPG", "IMG_0005.JPG", "IMG_0004.JPG"])
        XCTAssertEqual(listing.files[1].byteSize, 3)
        XCTAssertEqual(listing.files[1], try FolderScanner.listBulk(folder)?.first { $0.name == "IMG_0003.JPG" }, "as any listing has it")
        XCTAssertEqual(listing.unread, ["CARD/DCIM/100CANON/IMG_0002.JPG: No such file or directory"], "not the one deleted meanwhile")
        XCTAssertEqual(looks, 2)
    }

    func testASourceKnowsWhatIsInItAndWhenItIsGone() throws {
        try write("CARD/DCIM/100CANON/IMG_0001.JPG")
        let card = try source("CARD")
        let link = root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: card.root.appendingPathComponent("DCIM"))
        XCTAssertTrue(card.holds(card.root))
        XCTAssertTrue(card.holds(card.root.appendingPathComponent("DCIM/2026/not there yet")))
        XCTAssertTrue(card.holds(link.appendingPathComponent("2026")), "through a link")
        XCTAssertFalse(card.holds(to))
        XCTAssertFalse(card.holds(root))
        XCTAssertTrue(card.isThere)
        try FileManager.default.moveItem(at: card.root, to: root.appendingPathComponent("away"))
        XCTAssertFalse(card.isThere)
    }

    func testADiskIsDescribedWithoutReadingIt() throws {
        // The startup disk: no image, nothing that comes out.
        let disk = try XCTUnwrap(DiskDescription(URL(fileURLWithPath: "/")))
        XCTAssertFalse(disk.isDiskImage)
        XCTAssertFalse(disk.isRemovable)
        XCTAssertEqual(disk.fileSystem, "apfs")
        XCTAssertFalse(disk.media.isEmpty)
        XCTAssertEqual(disk.media, DiskDescription(URL(fileURLWithPath: "/System/Volumes/Data"))?.media, "two volumes of one disk")
        XCTAssertNil(DiskDescription(root), "a folder is no volume")
        XCTAssertTrue(ImportDisk.isIn(disk.media))
        XCTAssertFalse(ImportDisk.isIn([1]))
    }
}
