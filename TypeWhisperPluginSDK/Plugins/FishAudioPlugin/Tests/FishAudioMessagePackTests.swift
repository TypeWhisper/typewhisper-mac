import XCTest
@testable import FishAudioPlugin

final class FishAudioMessagePackTests: XCTestCase {
    func testEncodesTheSmallestFormForEachValue() throws {
        let cases: [(MessagePackValue, [UInt8])] = [
            (.nil, [0xC0]),
            (false, [0xC2]),
            (true, [0xC3]),
            (0, [0x00]),
            (127, [0x7F]),
            (128, [0xCC, 0x80]),
            (255, [0xCC, 0xFF]),
            (256, [0xCD, 0x01, 0x00]),
            (65_536, [0xCE, 0x00, 0x01, 0x00, 0x00]),
            (4_294_967_296, [0xCF, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00]),
            (-1, [0xFF]),
            (-32, [0xE0]),
            (-33, [0xD0, 0xDF]),
            (-129, [0xD1, 0xFF, 0x7F]),
            (-32_769, [0xD2, 0xFF, 0xFF, 0x7F, 0xFF]),
            (-2_147_483_649, [0xD3, 0xFF, 0xFF, 0xFF, 0xFF, 0x7F, 0xFF, 0xFF, 0xFF]),
            (.uint(UInt64.max), [0xCF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF]),
            (1.5, [0xCB, 0x3F, 0xF8, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]),
            ("", [0xA0]),
            ("de", [0xA2, 0x64, 0x65]),
            (.binary(Data([1, 2])), [0xC4, 0x02, 0x01, 0x02]),
            ([], [0x90]),
            ([1, "a"], [0x92, 0x01, 0xA1, 0x61]),
            ([:], [0x80]),
            // Keys in sorted order.
            (["b": 2, "a": 1], [0x82, 0xA1, 0x61, 0x01, 0xA1, 0x62, 0x02]),
        ]
        for (value, bytes) in cases {
            XCTAssertEqual([UInt8](try MessagePack.encode(value)), bytes, "\(value)")
            XCTAssertEqual(try MessagePack.decode(Data(bytes)), value, "\(value)")
        }
    }

    func testLongStringsBinaryArraysAndMapsUseLengthHeaders() throws {
        let string31 = String(repeating: "x", count: 31)
        let string32 = String(repeating: "x", count: 32)
        let string256 = String(repeating: "ü", count: 128)
        XCTAssertEqual(try MessagePack.encode(.string(string31)).first, 0xBF)
        XCTAssertEqual([UInt8](try MessagePack.encode(.string(string32)).prefix(2)), [0xD9, 32])
        XCTAssertEqual([UInt8](try MessagePack.encode(.string(string256)).prefix(3)), [0xDA, 0x01, 0x00])
        XCTAssertEqual([UInt8](try MessagePack.encode(.binary(Data(count: 3_200))).prefix(3)), [0xC5, 0x0C, 0x80])
        XCTAssertEqual([UInt8](try MessagePack.encode(.binary(Data(count: 70_000))).prefix(5)), [0xC6, 0x00, 0x01, 0x11, 0x70])

        let longArray = MessagePackValue.array(Array(repeating: 1, count: 16))
        let longMap = MessagePackValue.map(Dictionary(uniqueKeysWithValues: (0..<16).map { ("k\($0)", MessagePackValue.int(Int64($0))) }))
        XCTAssertEqual([UInt8](try MessagePack.encode(longArray).prefix(3)), [0xDC, 0x00, 0x10])
        XCTAssertEqual([UInt8](try MessagePack.encode(longMap).prefix(3)), [0xDE, 0x00, 0x10])

        for value in [MessagePackValue.string(string32), .string(string256), .binary(Data(count: 70_000)), longArray, longMap] {
            XCTAssertEqual(try MessagePack.decode(try MessagePack.encode(value)), value)
        }
    }

    func testRoundTripsAFishAudioConfigMessage() throws {
        let config = FishAudioStreamRequest(languageHints: ["de", "en"], terms: ["TypeWhisper"]).config
        let decoded = try MessagePack.decode(try MessagePack.encode(config))

        XCTAssertEqual(decoded, config)
        XCTAssertEqual(decoded["type"], "config")
        XCTAssertEqual(decoded["audio"]?["sample_rate"]?.intValue, 16_000)
        XCTAssertEqual(decoded["language_hints"], ["de", "en"])
        XCTAssertEqual(decoded["context"]?["terms"], ["TypeWhisper"])
    }

    func testDecodesFormsTheEncoderDoesNotWrite() throws {
        // float 32, str 32, array 32, map 32 and a map with an integer key
        XCTAssertEqual(try MessagePack.decode(Data([0xCA, 0x3F, 0xC0, 0x00, 0x00])), .double(1.5))
        XCTAssertEqual(try MessagePack.decode(Data([0xDB, 0x00, 0x00, 0x00, 0x01, 0x61])), "a")
        XCTAssertEqual(try MessagePack.decode(Data([0xDD, 0x00, 0x00, 0x00, 0x01, 0xC3])), [true])
        XCTAssertEqual(try MessagePack.decode(Data([0xDF, 0x00, 0x00, 0x00, 0x01, 0xA1, 0x61, 0x01])), ["a": 1])
        XCTAssertEqual(try MessagePack.decode(Data([0x81, 0x07, 0xA1, 0x62])), ["7": "b"])
        XCTAssertEqual(try MessagePack.decode(Data([0xCF, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x05])), 5)
    }

    func testRefusesBrokenData() {
        XCTAssertThrowsError(try MessagePack.decode(Data())) {
            XCTAssertEqual($0 as? MessagePackError, .unexpectedEnd)
        }
        XCTAssertThrowsError(try MessagePack.decode(Data([0xA3, 0x61]))) {
            XCTAssertEqual($0 as? MessagePackError, .unexpectedEnd)
        }
        XCTAssertThrowsError(try MessagePack.decode(Data([0xDD, 0xFF, 0xFF, 0xFF, 0xFF]))) {
            XCTAssertEqual($0 as? MessagePackError, .unexpectedEnd)
        }
        XCTAssertThrowsError(try MessagePack.decode(Data([0xC3, 0xC3]))) {
            XCTAssertEqual($0 as? MessagePackError, .trailingBytes)
        }
        // fixext 1 is an extension type.
        XCTAssertThrowsError(try MessagePack.decode(Data([0xD4, 0x01, 0x00]))) {
            XCTAssertEqual($0 as? MessagePackError, .unsupportedType(0xD4))
        }
        XCTAssertThrowsError(try MessagePack.decode(Data([0xA1, 0xFF]))) {
            XCTAssertEqual($0 as? MessagePackError, .invalidString)
        }
        XCTAssertThrowsError(try MessagePack.decode(Data([0x81, 0xC3, 0x01]))) {
            XCTAssertEqual($0 as? MessagePackError, .invalidMapKey)
        }
    }

    func testRefusesContainersNestedDeeperThanTheLimit() throws {
        // Arrays of one element, each holding the next, around a nil.
        func nested(_ depth: Int) -> Data {
            Data(Array(repeating: UInt8(0x91), count: depth) + [0xC0])
        }

        XCTAssertNoThrow(try MessagePack.decode(nested(MessagePack.maximumDepth)))
        XCTAssertThrowsError(try MessagePack.decode(nested(MessagePack.maximumDepth + 1))) {
            XCTAssertEqual($0 as? MessagePackError, .tooDeep)
        }
        // Deep enough to overflow the stack without the limit.
        XCTAssertThrowsError(try MessagePack.decode(nested(1_000_000))) {
            XCTAssertEqual($0 as? MessagePackError, .tooDeep)
        }
    }
}
