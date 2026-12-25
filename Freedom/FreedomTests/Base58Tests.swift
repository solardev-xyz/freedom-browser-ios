import XCTest
@testable import Freedom

final class Base58Tests: XCTestCase {
    func testEmptyInputEncodesEmpty() {
        XCTAssertEqual(Base58.encode(Data()), "")
    }

    func testLeadingZeroBecomesOne() {
        XCTAssertEqual(Base58.encode(Data([0])), "1")
        XCTAssertEqual(Base58.encode(Data([0, 0, 1])), "112")
    }

    func testKnownVector() {
        // Bitcoin reference: "Hello World!" → 2NEpo7TZRRrLZSi2U
        let input = Data("Hello World!".utf8)
        XCTAssertEqual(Base58.encode(input), "2NEpo7TZRRrLZSi2U")
    }
}
