import XCTest
@testable import Freedom

/// Which system a name belongs to.
final class NameSystemTests: XCTestCase {
    func testForNameRoutesBySuffix() {
        XCTAssertEqual(NameSystem.forName("wns.wei"), .wns)
        XCTAssertEqual(NameSystem.forName("Apoorv.GWEI"), .gns)
        XCTAssertEqual(NameSystem.forName("vitalik.eth"), .ens)
        XCTAssertEqual(NameSystem.forName("myapp.box"), .ens)
        // Suffix match must be dot-anchored: "gwei" contains "wei" but
        // routes to GNS, and a suffix-less string is ENS.
        XCTAssertEqual(NameSystem.forName("foo.gwei"), .gns)
        XCTAssertEqual(NameSystem.forName("somethingwei"), .ens)
    }

    func testSupportedNameSuffixes() {
        XCTAssertTrue(NameSystem.isSupportedName("a.eth"))
        XCTAssertTrue(NameSystem.isSupportedName("a.box"))
        XCTAssertTrue(NameSystem.isSupportedName("a.wei"))
        XCTAssertTrue(NameSystem.isSupportedName("a.gwei"))
        XCTAssertFalse(NameSystem.isSupportedName("a.com"))
    }
}
