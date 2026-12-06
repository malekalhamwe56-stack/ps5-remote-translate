import XCTest
@testable import PS5SubtitleTranslate

final class SubtitleParserTests: XCTestCase {
    func testParsesSRTTimestampsAndUnicodeText() throws {
        let source = """
        1
        00:00:01,250 --> 00:00:03,500
        Hello, world!
        مرحبا
        """

        let cues = try SubtitleParser.parse(source)

        XCTAssertEqual(cues.count, 1)
        XCTAssertEqual(cues[0].start, 1.25, accuracy: 0.001)
        XCTAssertEqual(cues[0].end, 3.5, accuracy: 0.001)
        XCTAssertEqual(cues[0].text, "Hello, world!\nمرحبا")
    }

    func testParsesWebVTTIdentifierAndCueSettings() throws {
        let source = """
        WEBVTT

        intro
        00:01.000 --> 00:02.500 align:start position:10%
        こんにちは
        """

        let cues = try SubtitleParser.parse(source)

        XCTAssertEqual(cues.count, 1)
        XCTAssertEqual(cues[0].start, 1.0, accuracy: 0.001)
        XCTAssertEqual(cues[0].end, 2.5, accuracy: 0.001)
        XCTAssertEqual(cues[0].text, "こんにちは")
    }

    func testExportsTranslatedSRTAndKeepsTiming() throws {
        let cues = try SubtitleParser.parse("""
        1
        00:00:01,000 --> 00:00:02,250
        Start
        """)

        let output = SubtitleParser.exportSRT(cues, translations: [cues[0].id: "ابدأ"])

        XCTAssertEqual(output, "1\n00:00:01,000 --> 00:00:02,250\nابدأ\n")
    }

    func testRejectsCueWhoseEndPrecedesItsStart() {
        let source = "1\n00:00:03,000 --> 00:00:02,000\nBad timing"

        XCTAssertThrowsError(try SubtitleParser.parse(source)) { error in
            guard let parserError = error as? SubtitleParserError else {
                XCTFail("Expected SubtitleParserError, got \(error)")
                return
            }
            guard case let .invalidTiming(number) = parserError else {
                XCTFail("Expected invalidTiming, got \(parserError)")
                return
            }
            XCTAssertEqual(number, 1)
        }
    }

    func testRejectsFilesWithoutSubtitleCues() {
        XCTAssertThrowsError(try SubtitleParser.parse("WEBVTT\n\nNOTE metadata only")) { error in
            guard let parserError = error as? SubtitleParserError else {
                XCTFail("Expected SubtitleParserError, got \(error)")
                return
            }
            guard case .noValidCues = parserError else {
                XCTFail("Expected noValidCues, got \(parserError)")
                return
            }
        }
    }
}
