import XCTest
@testable import PeekabooCore

/// What `file.export:<recipe>` says (#127): `ExportRecipe`, and the action that names it.
final class ExportRecipeTests: XCTestCase {
    private func reason(_ text: String) -> String? {
        do {
            _ = try ExportRecipe(text)
            return nil
        } catch {
            return "\(error)"
        }
    }

    func testDefaults() throws {
        let recipe = try ExportRecipe("size=full")
        XCTAssertEqual(recipe.format, .jpeg)
        XCTAssertNil(recipe.size)
        XCTAssertEqual(recipe.quality, 85)
        XCTAssertFalse(recipe.keepsColor)
        XCTAssertEqual(recipe.metadata, .noLocation, "an exported photo goes to other people")
        XCTAssertEqual(recipe.folder, "./Export")
        XCTAssertEqual(recipe.name, "{stem}")
        XCTAssertEqual(try ExportRecipe("to=./Export size=full"), recipe)
    }

    func testEverySettingIsRead() throws {
        let recipe = try ExportRecipe("format=heic size=2048 quality=70 color=original metadata=none to=./Web name={stem}_web")
        XCTAssertEqual(recipe.format, .heic)
        XCTAssertEqual(recipe.size, 2048)
        XCTAssertEqual(recipe.quality, 70)
        XCTAssertTrue(recipe.keepsColor)
        XCTAssertEqual(recipe.metadata, .none)
        XCTAssertEqual(recipe.folder, "./Web")
        XCTAssertEqual(recipe.name, "{stem}_web")
        XCTAssertEqual(try ExportRecipe("name={stem}_web to=./Web metadata=none color=original quality=70 size=2048 format=heic"),
                       recipe, "in any order")
        XCTAssertEqual(try ExportRecipe("metadata=all color=srgb format=jpeg").metadata, .all)
        for (text, size) in [("size=16", 16), ("size=65535", 65_535)] { XCTAssertEqual(try ExportRecipe(text).size, size) }
        for (text, quality) in [("quality=1", 1), ("quality=100", 100)] { XCTAssertEqual(try ExportRecipe(text).quality, quality) }
    }

    /// Only what names a folder or a file holds spaces, as many as it says, and it ends where the next setting begins.
    func testFoldersAndNamesWithSpaces() throws {
        let recipe = try ExportRecipe("to=/Photos/For the  couple size=2048  name={date} no. {index} ")
        XCTAssertEqual(recipe.folder, "/Photos/For the  couple")
        XCTAssertEqual(recipe.size, 2048)
        XCTAssertEqual(recipe.name, "{date} no. {index}")
        // Nothing but a word of lower-case letters begins a setting.
        XCTAssertEqual(try ExportRecipe("to=/Photos/A=B 1=2 결혼=식").folder, "/Photos/A=B 1=2 결혼=식")
        XCTAssertEqual(try ExportRecipe("  size=2048   quality=70 ").quality, 70)
        XCTAssertEqual(try ExportRecipe("to=/Photos/Large size and quality").folder, "/Photos/Large size and quality")
        XCTAssertEqual(try ExportRecipe("to=/Photos/Jane's \"best\"").folder, "/Photos/Jane's \"best\"")
    }

    /// The name of the export: the photo's own by the template, with the extension of what is made, whatever the photo's is.
    func testTheNameOfTheExport() throws {
        let file = FileOperations.imageFile(at: URL(fileURLWithPath: "/shoot/IMG_0042.CR3"))
        func name(_ recipe: String) throws -> String { try ExportRecipe(recipe).fileName(for: file, index: 0, count: 1, capture: nil) }
        XCTAssertEqual(try name("size=full"), "IMG_0042.jpg")
        XCTAssertEqual(try name("format=heic name={stem} small"), "IMG_0042 small.heic")
        XCTAssertEqual(try name("name={stem}_{ext}"), "IMG_0042_CR3.jpg", "the photo's own extension, where it is asked for")
        let counted = try ExportRecipe("name={index:3} of {count}")
        XCTAssertEqual(try counted.fileName(for: file, index: 6, count: 40, capture: nil), "007 of 40.jpg")
        XCTAssertTrue(counted.numbers)
        XCTAssertFalse(try ExportRecipe("name={date}_{stem}").numbers)
    }

    func testWhatItRefuses() {
        let settings = "(format, size, quality, color, metadata, to, name)"
        let refused: [(String, String)] = [
            ("format=png", "format must be jpeg or heic, got png"),
            ("size=big", "size must be full or a number of pixels from 16 to 65535, got big"),
            ("size=15", "size must be full or a number of pixels from 16 to 65535, got 15"),
            ("size=65536", "size must be full or a number of pixels from 16 to 65535, got 65536"),
            ("quality=0.8", "quality must be a number from 1 to 100, got 0.8"),
            ("quality=0", "quality must be a number from 1 to 100, got 0"),
            ("quality=101", "quality must be a number from 1 to 100, got 101"),
            ("color=p3", "color must be srgb or original, got p3"),
            ("metadata=gps", "metadata must be no-location, all or none, got gps"),
            ("width=2048", "unknown setting width \(settings)"),
            ("2048", "unknown setting 2048 \(settings)"),
            ("size=2048 px", "unknown setting px \(settings)"),
            ("Size=2048", "unknown setting Size=2048 \(settings)"),
            ("to=./Web qualty=70", "unknown setting qualty \(settings)"),
            ("size=2048 size=1024", "size is given twice"),
            ("to=", "to is empty"),
            ("to= size=2048", "to is empty"),
            ("name={stem}/{nope}", "unknown placeholder {nope}"),
            ("size = 2048", "size needs its value without spaces: size=2048"),
            ("size =2048", "size needs its value without spaces: size=2048"),
            ("size= 2048", "size needs its value without spaces: size=2048"),
            ("quality", "quality needs its value without spaces: quality=85"),
            ("to=./Web size = 1024", "size needs its value without spaces: size=2048"),
            ("to=./Web size =1024", "size needs its value without spaces: size=2048"),
            ("name={stem} to = ./Web", "to needs its value without spaces: to=./Web"),
            ("to=\"~/My Web\"", "to takes no quotes: to=~/My Web"),
            ("name='{stem} web' size=2048", "name takes no quotes: name={stem} web"),
        ]
        for (text, why) in refused {
            XCTAssertTrue(reason(text)?.hasPrefix(why) == true, "\(text): \(reason(text) ?? "accepted")")
        }
    }

    /// What the export sheet (#127) shows for a key, and remembers: the format, and what is not left out.
    func testItsTextGivesItBack() throws {
        XCTAssertEqual(ExportRecipe().text, "format=jpeg")
        XCTAssertEqual(try ExportRecipe(""), ExportRecipe())
        for text in ["format=heic", "format=jpeg size=2048", "format=jpeg quality=100", "format=jpeg color=original",
                     "format=jpeg metadata=all", "format=jpeg metadata=none", "format=jpeg to=~/Desktop/For the  Web",
                     "format=jpeg name={date}_{index:3} of {count}",
                     "format=heic size=16 quality=1 color=original metadata=none to=web name={stem} web"] {
            XCTAssertEqual(try ExportRecipe(text).text, text)
        }
        XCTAssertEqual(try ExportRecipe("name={stem} to=./Export size=full quality=85").text, "format=jpeg")
        // A folder that no recipe can say does not come back.
        var odd = ExportRecipe()
        odd.folder = "/Photos/a size=20"
        XCTAssertNotEqual(try ExportRecipe(odd.text), odd)
        odd.folder = "/Photos/a sizes=20"
        XCTAssertThrowsError(try ExportRecipe(odd.text))
    }

    func testActions() throws {
        let id = "file.export:size=2048 to=./Web"
        XCTAssertEqual(Action(id: id), .export("size=2048 to=./Web"))
        XCTAssertEqual(Action(id: id)?.id, id)
        XCTAssertEqual(Action(id: id)?.target, "./Web")
        XCTAssertEqual(Action(id: "file.export:size=2048")?.target, "./Export")
        XCTAssertEqual(Action(id: "batch.picks:" + id), .batch(.picks, .export("size=2048 to=./Web")))
        XCTAssertEqual(Action(id: "batch.filtered:" + id)?.id, "batch.filtered:" + id)
        XCTAssertEqual(Action(id: "batch.filtered:" + id)?.target, "./Web")
        // Without a recipe, the sheet asks.
        for (id, action) in [("file.export", Action.export(nil)), ("batch.picks:file.export", .batch(.picks, .export(nil))),
                             ("batch.filtered:file.export", .batch(.filtered, .export(nil)))] {
            XCTAssertEqual(Action(id: id), action)
            XCTAssertEqual(action.id, id)
            XCTAssertNil(action.target)
        }
        for unknown in ["file.export:", "file.export:size=big", "batch.picks:file.export:", "batch.picks:file.export:size=big"] {
            XCTAssertNil(Action(id: unknown), unknown)
        }
    }

    /// A mistake in the config is named, and a folder that is no slot is reported, as for a copy.
    func testTheConfigSaysWhatIsWrong() throws {
        func error(_ action: String) -> String? {
            do {
                _ = try AppConfig(toml: "[slots]\nweb = \"/Photos/Web\"\n[keys]\n\"1\" = \"\(action)\"\n")
                return nil
            } catch let error as ConfigError {
                return error.messages.joined(separator: "; ")
            } catch {
                return "\(error)"
            }
        }
        XCTAssertNil(error("file.export:size=2048 to=web"))
        XCTAssertNil(error("file.export:size=2048"))
        XCTAssertEqual(error("file.export:size=big"), "config.toml:4: unknown action \"file.export:size=big\" (size must be full or a "
                       + "number of pixels from 16 to 65535, got big)")
        XCTAssertEqual(error("file.export:to=wbe"), "config.toml:4: unknown slot \"wbe\" (add it under [slots])")
        XCTAssertNil(error("file.export"))
        XCTAssertNil(error("batch.filtered:file.export"))
        XCTAssertEqual(error("file.exprt"), "config.toml:4: unknown action \"file.exprt\" (did you mean \"file.export\"?)")
        XCTAssertNil(error("batch.picks:file.export:size=2048 to=web"))
        XCTAssertEqual(error("batch.filtered:file.export:size=big"), "config.toml:4: unknown action \"batch.filtered:file.export:size=big"
                       + "\" (size must be full or a number of pixels from 16 to 65535, got big)")
        XCTAssertEqual(error("batch.picks:file.export:to=wbe"), "config.toml:4: unknown slot \"wbe\" (add it under [slots])")
    }
}
