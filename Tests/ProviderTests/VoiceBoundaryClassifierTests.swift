import Foundation
import XCTest
@testable import Providers

final class VoiceBoundaryClassifierTests: XCTestCase {
    func testAssembledRequestUsesPrivateStructuredHTTPSAndPreservesInput() async throws {
        let transport = FakeTransport(json: """
        {"status":"completed","output":[{"type":"reasoning"},{"type":"message","content":[
          {"type":"output_text","text":"{\\"kind\\":\\"append\\",\\"prefix\\":\\" Fixture β\\"}"}]}]}
        """)
        let classifier = try OpenAIVoiceBoundaryClassifier(apiKey: fakeKey, transport: transport)
        let input = VoiceBoundaryInput(recentContext: "Fixture α.", pending: " Fixture β\n Fixture γ")
        let result = try await classifier.classify(input)
        XCTAssertEqual(result.kind, .append)
        XCTAssertEqual(result.prefix, " Fixture β")

        let request = try XCTUnwrap(transport.requests.first)
        let body = jsonBody(request)
        XCTAssertEqual(request.url?.absoluteString, "https://api.openai.com/v1/responses")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer " + fakeKey)
        XCTAssertEqual(body["model"] as? String, "gpt-5.6-luna")
        XCTAssertEqual(body["store"] as? Bool, false)
        XCTAssertEqual(body["stream"] as? Bool, false)
        XCTAssertEqual((body["reasoning"] as? [String: String])?["effort"], "low")
        XCTAssertNil(body["tools"])
        XCTAssertNil(body["previous_response_id"])
        let text = try XCTUnwrap(body["text"] as? [String: Any])
        let format = try XCTUnwrap(text["format"] as? [String: Any])
        XCTAssertEqual(format["strict"] as? Bool, true)
        XCTAssertEqual(format["type"] as? String, "json_schema")
        let schema = try XCTUnwrap(format["schema"] as? [String: Any])
        XCTAssertEqual(schema["additionalProperties"] as? Bool, false)
        XCTAssertEqual(schema["required"] as? [String], ["kind", "prefix"])
        let inputText = try XCTUnwrap(body["input"] as? String)
        let sentInput = try JSONDecoder().decode(VoiceBoundaryInput.self, from: Data(inputText.utf8))
        XCTAssertEqual(sentInput.recentContext, input.recentContext)
        XCTAssertEqual(sentInput.pending, input.pending)
        let rawBody = String(decoding: try XCTUnwrap(request.httpBody), as: UTF8.self)
        XCTAssertFalse(rawBody.contains(fakeKey))
        XCTAssertFalse(rawBody.contains("input_audio"))
        XCTAssertFalse(rawBody.contains("input_image"))
    }

    func testRejectsIncompleteRefusedAndAmbiguousOutput() async throws {
        let cases = [
            #"{"status":"incomplete","output":[]}"#,
            #"{"status":"completed","output":[{"type":"message","content":[{"type":"refusal","refusal":"Fixture"}]}]}"#,
            #"{"status":"completed","output":[{"type":"message","content":[{"type":"output_text","text":"{}"},{"type":"output_text","text":"{}"}]}]}"#,
        ]
        for response in cases {
            let classifier = try OpenAIVoiceBoundaryClassifier(apiKey: fakeKey, transport: FakeTransport(json: response))
            do {
                _ = try await classifier.classify(.init(recentContext: "", pending: "Fixture"))
                XCTFail("Expected unusable classifier output to fail")
            } catch {}
        }
    }
}
