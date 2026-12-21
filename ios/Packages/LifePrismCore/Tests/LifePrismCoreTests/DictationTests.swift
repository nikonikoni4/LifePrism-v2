import Foundation
@testable import LifePrismAdapters
import LifePrismShared
import XCTest

final class DictationTests: XCTestCase {
    func testPreviewCanBeCorrectedButNeverBecomesAFinalOnRelease() throws {
        var transcript = DictationTranscript()
        XCTAssertEqual(try transcript.receive("今天去公", isFinal: false), .preview("今天去公"))
        XCTAssertEqual(try transcript.receive("今天去公司", isFinal: false), .preview("今天去公司"))
        XCTAssertNil(transcript.release())
        XCTAssertNil(transcript.finalText)
        XCTAssertEqual(try transcript.receive("  今天去公园。 ", isFinal: true), .finalText("今天去公园。"))
        XCTAssertNil(try transcript.receive("迟到的结果", isFinal: true))
        XCTAssertNil(transcript.release())
    }

    func testEarlyFinalWaitsForExplicitReleaseAndIsEmittedOnce() throws {
        var transcript = DictationTranscript()
        XCTAssertEqual(try transcript.receive("在路上", isFinal: true), .preview("在路上"))
        XCTAssertNil(try transcript.receive("旧预览", isFinal: false))
        XCTAssertEqual(transcript.release(), .finalText("在路上"))
        XCTAssertNil(transcript.release())
        // Dropping the old session on cancel must also drop a final held before release.
        transcript = DictationTranscript()
        XCTAssertNil(transcript.release())
    }

    func testEmptyFinalCannotSendAnEarlierPreview() throws {
        var transcript = DictationTranscript()
        _ = try transcript.receive("临时文字", isFinal: false)
        XCTAssertNil(transcript.release())
        XCTAssertThrowsError(try transcript.receive(" \n\t ", isFinal: true)) {
            XCTAssertEqual($0 as? SpeechInputError, .noSpeech)
        }
        XCTAssertNil(transcript.finalText)
    }

    #if !os(iOS)
    func testUnsupportedPlatformFailsWithoutNetworkFallback() async throws {
        let speech = OnDeviceSpeechInput()
        do {
            _ = try await speech.begin(id: UUID(), language: "zh-CN")
            XCTFail("Unsupported platforms cannot start dictation")
        } catch { XCTAssertEqual(error as? SpeechInputError, .unavailable) }
    }
    #endif
}
