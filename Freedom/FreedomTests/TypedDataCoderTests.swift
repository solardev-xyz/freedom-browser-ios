import XCTest
import web3
@testable import Freedom

/// `TypedDataCoder.decode` hands on only what `TypedDataHasher` can hash,
/// so a payload that would fail at signing never reaches the user.
final class TypedDataCoderTests: XCTestCase {
    /// Minimal valid v4 payload — Mail primary type, domain + types
    /// complete.
    private func payload(
        types: [String: Any],
        primaryType: String = "Mail",
        message: [String: Any] = ["contents": "hi"]
    ) -> [String: Any] {
        [
            "types": types,
            "primaryType": primaryType,
            "domain": ["name": "Test", "chainId": 1],
            "message": message,
        ]
    }

    private let mailType: [Any] = [["name": "contents", "type": "string"]]
    private let domainType: [Any] = [
        ["name": "name", "type": "string"],
        ["name": "chainId", "type": "uint256"],
    ]

    func testDecodesValidPayloadObjectAndString() throws {
        let object = payload(types: ["EIP712Domain": domainType, "Mail": mailType])
        let fromObject = try TypedDataCoder.decode(object)
        XCTAssertEqual(fromObject.primaryType, "Mail")

        let json = try JSONSerialization.data(withJSONObject: object)
        let fromString = try TypedDataCoder.decode(String(data: json, encoding: .utf8)!)
        XCTAssertEqual(fromString, fromObject)

        XCTAssertEqual(
            try TypedDataHasher.signableHash(fromObject), try fromObject.signableHash(),
            "web3.swift gets a plain payload right, so the two agree"
        )
    }

    /// Dapps do omit it.
    func testRejectsMissingEIP712DomainType() {
        let object = payload(types: ["Mail": mailType])
        XCTAssertThrowsError(try TypedDataCoder.decode(object)) { error in
            XCTAssertEqual(
                error as? TypedDataCoder.Error,
                .missingType("EIP712Domain")
            )
        }
    }

    func testRejectsUnknownPrimaryType() {
        let object = payload(
            types: ["EIP712Domain": domainType, "Mail": mailType],
            primaryType: "Order"
        )
        XCTAssertThrowsError(try TypedDataCoder.decode(object)) { error in
            XCTAssertEqual(error as? TypedDataCoder.Error, .missingType("Order"))
        }
    }

    /// EIP-712 requires a bare struct name.
    func testRejectsArraySuffixedPrimaryType() {
        let object = payload(
            types: ["EIP712Domain": domainType, "Mail": mailType],
            primaryType: "Mail[]"
        )
        XCTAssertThrowsError(try TypedDataCoder.decode(object)) { error in
            XCTAssertEqual(error as? TypedDataCoder.Error, .missingType("Mail[]"))
        }
    }

    func testRejectsUndefinedFieldType() {
        let object = payload(
            types: ["EIP712Domain": domainType, "Mail": [["name": "from", "type": "Person"]]],
            message: ["from": "0x1111111111111111111111111111111111111111"]
        )
        XCTAssertThrowsError(try TypedDataCoder.decode(object)) { error in
            XCTAssertEqual(error as? TypedDataCoder.Error, .missingType("Person"))
        }
    }

    /// `JSONSerialization` raises on these instead of throwing.
    func testRejectsValuesJSONCannotHold() {
        for value: Any in [Double.nan, Double.infinity, Date()] {
            let object = payload(
                types: ["EIP712Domain": domainType, "Mail": mailType], message: ["contents": value]
            )
            XCTAssertThrowsError(try TypedDataCoder.decode(object))
        }
    }

    /// `Fixtures/typed-data-vectors.json`: payloads with the hash ethers 6
    /// gives them, or no hash where they must be refused. Most are
    /// freedom-core's signing vectors; `strict-` ones ethers signs, by
    /// guessing at a value or a name that isn't what its type says.
    func testMatchesEthersVectors() throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "typed-data-vectors", withExtension: "json"))
        let vectors = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [[String: Any]])
        XCTAssertGreaterThan(vectors.count, 80)
        for vector in vectors {
            let id = try XCTUnwrap(vector["id"] as? String)
            let payload = try XCTUnwrap(vector["payload"])
            let hash = try? TypedDataHasher.signableHash(TypedDataCoder.decode(payload)).web3.hexString
            XCTAssertEqual(hash, vector["hash"] as? String, id)
        }
    }

    /// EIP-712 has no `uint`: ethers rewrites it to `uint256`, viem refuses
    /// it, and this wallet has always hashed what the page wrote.
    func testShortIntegerNamesAreHashedAsWritten() throws {
        let typed = try TypedDataCoder.decode(payload(
            types: ["EIP712Domain": domainType, "Mail": [["name": "a", "type": "uint"]]],
            message: ["a": 7]
        ))
        XCTAssertEqual(try TypedDataHasher.signableHash(typed), try typed.signableHash())
    }

    /// A page could otherwise show "Uniswap" over a signature that names
    /// no one.
    func testWhatIsNotSignedIsNotShown() throws {
        let signed: [String: Any] = [
            "types": [
                "EIP712Domain": [["name": "chainId", "type": "uint256"]],
                "Cart": [["name": "items", "type": "Item[][1]"], ["name": "buyer", "type": "Buyer"]],
                "Item": [["name": "id", "type": "uint8"]], "Buyer": [["name": "ids", "type": "uint8[]"]],
            ],
            "primaryType": "Cart",
            "domain": ["chainId": 100],
            "message": ["items": [[["id": 1], ["id": 2]]], "buyer": ["ids": [3, 4]]],
        ]
        var padded = signed
        padded["domain"] = ["chainId": 100, "name": "Uniswap"]
        padded["message"] = [
            "items": [[["id": 1, "note": "a"], ["id": 2, "note": ["b": 1]]]], "buyer": ["ids": [3, 4], "Item": 1], "to": "c",
        ] as [String: Any]
        let shown = try TypedDataCoder.decode(padded)
        XCTAssertEqual(shown, try TypedDataCoder.decode(signed))
        XCTAssertEqual(shown, try JSONDecoder().decode(TypedData.self, from: JSONSerialization.data(withJSONObject: signed)))
        let asSent = try JSONDecoder().decode(TypedData.self, from: JSONSerialization.data(withJSONObject: padded))
        XCTAssertEqual(try TypedDataHasher.signableHash(shown), try TypedDataHasher.signableHash(asSent))
    }

    /// What a hostile page can make the app chew on has to stay small.
    func testRefusesOversizedTypes() {
        let many = Dictionary(uniqueKeysWithValues: (0..<300).map { ("T\($0)", mailType) })
        let deep = [["name": "contents", "type": "uint8" + String(repeating: "[]", count: 100_000)]]
        for types: [String: Any] in [
            many.merging(["EIP712Domain": domainType, "Mail": mailType]) { $1 },
            ["EIP712Domain": domainType, "Mail": deep],
        ] {
            XCTAssertThrowsError(try TypedDataCoder.decode(payload(types: types, message: ["contents": []])))
        }
    }

    func testRejectsNonJSONParam() {
        XCTAssertThrowsError(try TypedDataCoder.decode(42))
    }
}
