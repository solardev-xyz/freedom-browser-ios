import XCTest
@testable import Freedom

/// The bundled licence inventory matches what the app actually ships:
/// the FreedomMobile pin, every Swift package in Package.resolved, a
/// text for every licence a Rust crate names, the openlv bundle's
/// version. Regenerate with `scripts/licenses/generate.py` when this
/// fails after a bump.
final class LicensesTests: XCTestCase {
    private var repoRoot: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    func testInventoryMatchesTheFreedomMobilePin() throws {
        let inventory = try LicenseInventory.load()
        let packageSwift = try String(contentsOf: repoRoot.appendingPathComponent("Packages/SwarmKit/Package.swift"), encoding: .utf8)
        let pinned = try XCTUnwrap(packageSwift.firstMatch(of: /releases\/download\/(v[0-9.]+)\/FreedomMobile/)?.1)
        XCTAssertEqual(inventory.ffiTag, String(pinned), "regenerate licenses.json for the new FreedomMobile pin")
        XCTAssertGreaterThan(inventory.rustCrates.count, 500)
        XCTAssertEqual(inventory.components.map(\.name).count, 4)
    }

    func testInventoryMatchesTheOpenLVBundle() throws {
        let inventory = try LicenseInventory.load()
        let bundle = try String(contentsOf: repoRoot.appendingPathComponent("Freedom/Freedom/Wallet/OpenLV/openlv.iife.js"), encoding: .utf8)
        let bundled = try XCTUnwrap(bundle.prefix(600).firstMatch(of: /@openlv\/session@([0-9][0-9A-Za-z.\-]*)/)?.1)
        let openlv = try XCTUnwrap(inventory.entry(id: "js:openlv"))
        XCTAssertEqual(openlv.version, String(bundled), "regenerate licenses.json (JS_LIBRARIES) for the new openlv.iife.js")
        XCTAssertEqual(inventory.jsLibraries.map(\.id), [
            "js:openlv", "js:websocket-mqtt", "js:noble-ciphers", "js:noble-curves", "js:noble-hashes",
            "js:eventemitter3", "js:ts-pattern",
        ])
        for library in inventory.jsLibraries {
            XCTAssertNotNil(library.copyright, library.id)
            XCTAssertFalse(inventory.texts(for: library).isEmpty, "no text for \(library.id)")
        }
        for id in ["js:openlv", "js:websocket-mqtt"] {
            // The LGPL-3.0 adds permissions to the GPL-3.0; both texts ship.
            let entry = try XCTUnwrap(inventory.entry(id: id))
            XCTAssertEqual(inventory.texts(for: entry).map(\.title),
                           ["GNU LESSER GENERAL PUBLIC LICENSE", "GNU GENERAL PUBLIC LICENSE"], id)
        }
    }

    func testEverySwiftPackageIsListed() throws {
        let inventory = try LicenseInventory.load()
        let resolved = repoRoot.appendingPathComponent("Freedom/Freedom.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved")
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: resolved)) as? [String: Any]
        let pins = try XCTUnwrap(json?["pins"] as? [[String: Any]])
        let identities = Set(pins.compactMap { $0["identity"] as? String }.map { "swift:\($0)" })
        XCTAssertEqual(Set(inventory.swiftPackages.map(\.id)), identities, "regenerate licenses.json for the changed Swift packages")
        for package in inventory.swiftPackages {
            XCTAssertFalse(inventory.texts(for: package).isEmpty, "\(package.name) has no licence text")
        }
    }

    func testEveryEntryHasALicenceAndAText() throws {
        let inventory = try LicenseInventory.load()
        // Exceptions without an SPDX text: `WITH` exceptions and crates
        // that only point at a licence file in their repository.
        let allowed: Set<String> = ["LLVM-exception", "see", "repository", "unknown"]
        for entry in inventory.all {
            XCTAssertFalse(entry.license.isEmpty, entry.id)
            XCTAssertFalse(entry.name.isEmpty, entry.id)
        }
        for crate in inventory.rustCrates {
            for id in LicenseInventory.spdxIDs(in: crate.license) where !allowed.contains(id) {
                XCTAssertNotNil(inventory.spdxTexts[id], "no SPDX text for \(id) (\(crate.id))")
            }
            XCTAssertFalse(inventory.texts(for: crate).isEmpty, "no text for \(crate.id)")
        }
        for component in inventory.components {
            XCTAssertFalse(inventory.texts(for: component).isEmpty, "no text for \(component.id)")
        }
        let myotis = try XCTUnwrap(inventory.components.first { $0.id.contains("myotis") })
        XCTAssertTrue(myotis.notice?.contains("Dirk Jäckel") == true, "Apache-2.0 §4(d): Myotis NOTICE must ship")
        XCTAssertEqual(inventory.filterLists.map(\.id).sorted(), [
            "data:public-suffix-list", "list:easylist", "list:easylist-annoyances", "list:easylist-cookies",
            "list:easyprivacy", "list:ublock", "list:ublock-resources",
        ])
        for id in ["list:ublock", "list:ublock-resources"] {
            let entry = try XCTUnwrap(inventory.entry(id: id))
            XCTAssertEqual(entry.license, "GPL-3.0-only", id)
            XCTAssertTrue(inventory.texts(for: entry).first?.text.contains("GNU GENERAL PUBLIC LICENSE") == true,
                          "GPL-3.0 §4: the licence text travels with \(id)")
        }
        let suffixes = try XCTUnwrap(inventory.entry(id: "data:public-suffix-list"))
        XCTAssertTrue(inventory.texts(for: suffixes).first?.text.contains("Mozilla Public License") == true)
    }

    func testSPDXExpressionParsing() {
        XCTAssertEqual(LicenseInventory.spdxIDs(in: "MIT OR Apache-2.0"), ["MIT", "Apache-2.0"])
        XCTAssertEqual(LicenseInventory.spdxIDs(in: "(MIT OR Apache-2.0) AND Unicode-3.0"), ["MIT", "Apache-2.0", "Unicode-3.0"])
        XCTAssertEqual(LicenseInventory.spdxIDs(in: "Apache-2.0 WITH LLVM-exception OR MIT"), ["Apache-2.0", "LLVM-exception", "MIT"])
        XCTAssertEqual(LicenseInventory.spdxIDs(in: "MIT/Apache-2.0"), ["MIT", "Apache-2.0"])
    }
}
