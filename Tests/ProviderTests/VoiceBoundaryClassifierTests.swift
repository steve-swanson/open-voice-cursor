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
        let input = VoiceBoundaryInput(recentContext: "Fixture α.", pending: " Fixture β\n Fixture γ",
                                       pauseOffsets: [11], quietRecheck: true)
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
        XCTAssertEqual(sentInput.pauseOffsets, input.pauseOffsets)
        XCTAssertEqual(sentInput.quietRecheck, true)
        let rawBody = String(decoding: try XCTUnwrap(request.httpBody), as: UTF8.self)
        XCTAssertFalse(rawBody.contains(fakeKey))
        XCTAssertFalse(rawBody.contains("input_audio"))
        XCTAssertFalse(rawBody.contains("input_image"))
    }

    func testAssembledRequestDefinesOneActionWithVerbatimBoundaryExamples() async throws {
        let transport = FakeTransport(json: #"""
        {"status":"completed","output":[{"type":"message","content":[
          {"type":"output_text","text":"{\"kind\":\"wait\",\"prefix\":\"\"}"}]}]}
        """#)
        let classifier = try OpenAIVoiceBoundaryClassifier(apiKey: fakeKey, transport: transport)
        _ = try await classifier.classify(.init(recentContext: "", pending: "Fixture"))

        let prompt = try XCTUnwrap(jsonBody(transport.requests.first)["instructions"] as? String)
        let guidance = prompt.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        for rule in [
            "The unit is ONE action.",
            "even if a later one uses the outcome of a previous one",
            "even without a pause or punctuation",
            "Once a clear first step is present and the second has begun, do not wait for its missing object or destination.",
            "A connector alone never establishes a new action.",
            "If a trailing connector could continue the current unit, wait without dropping it.",
            "Keep the whole argument of a single action intact, including quoted dictation or a destination.",
            "A conjunction can be part of a multi-word UI name, even across a pause.",
            "Split only if the following words clearly begin an independent action.",
            "The selected words must express a separate request to act.",
            "Context can resolve an elliptical request for an additional change to the same target.",
            "A reason, predicted result, or wording attached to either conveys no new request by itself.",
            "A correction, exception, modifier, or condition affecting the earlier action is part of that action",
            "A reason, purpose, or descriptive detail belongs to the action it explains, even if it contains verbs.",
            "If it is still unfolding at the stream edge, including after a dangling connector, wait.",
            "If the earlier action did not request content and pending is one clearly finished explanation, return ignore with the entire pending text only when quietRecheck is false.",
            "If a distinct command follows outside the explanation's scope, return ignore with the exact explanatory prefix, leaving the new command and its connector in pending.",
            "If late words could change the earlier target, scope, or conditions, keep them and wait unless they express an explicit, complete correction.",
            "Never ignore such words to release a later command.",
            "Include a leading conjunction already at the start of pending. Exclude a connector to the next step.",
            "Silence and punctuation alone cannot establish a boundary, authorize an action, or abandon a fragment.",
            "return ignore with only the exact abandoned prefix before the fresh command.",
            "must not fill a missing argument, continue dictation or quoted speech",
            "Scope takes precedence over splitting actions and recovering abandoned speech.",
            "Never ignore an introduction that may govern the remaining words.",
            "Never split a payload into actions.",
            "A reason followed by an apparent command can be a single payload.",
            "If any suffix could still be payload, do not append a shorter prefix or release the suffix as a command.",
            "If an earlier action already went out and pending could be its payload, wait",
            "A quietRecheck still only permits ignore or wait.",
        ] {
            XCTAssertTrue(guidance.contains(rule), rule)
        }

        for example in [
            #"pending: "Launch a text editor and start a document" -> append "Launch a text editor""#,
            #"pending: " and select all the text then copy it and switch to the" -> append " and select all the text""#,
            #"pending: "Change the window size and then open the" -> append "Change the window size""#,
            #"pending: "Create a folder then navigate to" -> append "Create a folder""#,
            #"pending: "Choose the preset called Sort and Filter" with a pause before " Sort" -> append "Choose the preset called Sort and Filter""#,
            #"pending: "Open Privacy and Security and then search for" -> append "Open Privacy and Security""#,
            #"pending: "Open Privacy and" -> wait """#,
            #"pending: "Delete the old files but" -> wait """#,
            #"pending: "Move the window to the" -> wait """#,
            #"pending: "Please enter the words peace and quiet in the form" -> append "Please enter the words peace and quiet in the form""#,
            #"pending: "I was just saying to open a file" -> ignore "I was just saying to open a file""#,
            #"pending: "Switch to the folder unless" -> wait """#,
            #"pending: "Launch the app, actually, cancel that" -> ignore "Launch the app, actually, cancel that""#,
            #"pending: "Move the window to the. Open Safari." -> ignore "Move the window to the.""#,
            #"pending: "Move the window to the Open Safari." -> ignore "Move the window to the""#,
            #"pending: "Move the window to the right" with a pause before " right" -> append "Move the window to the right""#,
            #"pending: "Type into the search bar erase the contents" -> append "Type into the search bar erase the contents""#,
            #"pending: "Enter in the search box delete a file" -> append "Enter in the search box delete a file""#,
            #"pending: "Paste the words open a window and then close it" -> append "Paste the words open a window and then close it""#,
            #"pending: "If the folder is empty delete the draft" -> wait """#,
            #"pending: "Collapse the sidebar to make room for the preview and" -> wait """#,
            #"pending: "Collapse the sidebar to make room for the preview then open the calendar" -> append "Collapse the sidebar to make room for the preview""#,
            #"pending: "Dim the display so it looks softer and" -> wait """#,
            #"recentContext: "Dim the display so it looks softer", pending: " and less harsh at night. Open the calendar." -> ignore " and less harsh at night.""#,
            #"pending: "Write this down so I can remember it and then close the window" -> wait """#,
            #"recentContext: "Write this down", pending: " so I can remember it and then close the window" -> wait """#,
            #"quietRecheck: false, recentContext: "Collapse the sidebar", pending: " so I can compare both drafts." -> ignore " so I can compare both drafts.""#,
            #"recentContext: "Collapse the sidebar", pending: " so I can compare both drafts and" -> wait """#,
            #"recentContext: "Make the text bigger", pending: " and bold" -> append " and bold""#,
            #"recentContext: "Open the report", pending: " from last week then share it." -> wait """#,
            #"recentContext: "Collapse the sidebar", pending: " so I can compare both drafts then open the calendar" -> ignore " so I can compare both drafts""#,
            #"recentContext: "Collapse the sidebar", proposedIgnoreBytes: 29, pending: " so I can compare both drafts then open the calendar" -> fresh_append " so I can compare both drafts then open the calendar""#,
        ] {
            XCTAssertTrue(prompt.contains(example), example)
        }
    }

    func testScopeRequestsPreserveProvenanceAndRequireExplicitFreshAction() async throws {
        let cases: [(VoiceBoundaryInput, [String])] = [
            (.init(recentContext: "", pending: "Type into the search bar erase the contents",
                   pauseOffsets: [24], proposedIgnoreBytes: 24),
             ["wait", "fresh_append", "fresh_correction", "fresh_cancel"]),
            (.init(recentContext: "", pending: "It rained. The path is wet.",
                   proposedIgnoreBytes: "It rained.".utf8.count, allowsIgnoreExtension: true),
             ["wait", "ignore", "fresh_append", "fresh_correction", "fresh_cancel"]),
            (.init(recentContext: "", pending: " delete a file", ignoredContext: "Enter in the search box"),
             ["wait", "ignore", "fresh_append", "fresh_correction", "fresh_cancel"]),
            (.init(recentContext: "", pending: "Open Safari."),
             ["wait", "append", "correction", "cancel", "ignore"]),
        ]
        for (input, kinds) in cases {
            let transport = FakeTransport(json: #"""
            {"status":"completed","output":[{"type":"message","content":[
              {"type":"output_text","text":"{\"kind\":\"wait\",\"prefix\":\"\"}"}]}]}
            """#)
            let classifier = try OpenAIVoiceBoundaryClassifier(apiKey: fakeKey, transport: transport)
            _ = try await classifier.classify(input)
            let body = jsonBody(transport.requests.first)
            let inputText = try XCTUnwrap(body["input"] as? String)
            let sent = try JSONDecoder().decode(VoiceBoundaryInput.self, from: Data(inputText.utf8))
            XCTAssertEqual(sent.pending, input.pending)
            XCTAssertEqual(sent.pauseOffsets, input.pauseOffsets)
            XCTAssertEqual(sent.ignoredContext, input.ignoredContext)
            XCTAssertEqual(sent.proposedIgnoreBytes, input.proposedIgnoreBytes)
            XCTAssertEqual(sent.allowsIgnoreExtension, input.allowsIgnoreExtension)
            let text = try XCTUnwrap(body["text"] as? [String: Any])
            let format = try XCTUnwrap(text["format"] as? [String: Any])
            let schema = try XCTUnwrap(format["schema"] as? [String: Any])
            let properties = try XCTUnwrap(schema["properties"] as? [String: Any])
            let kind = try XCTUnwrap(properties["kind"] as? [String: Any])
            XCTAssertEqual(kind["enum"] as? [String], kinds)
        }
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
