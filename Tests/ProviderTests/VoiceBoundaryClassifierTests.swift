import Foundation
import XCTest
@testable import Providers

final class VoiceBoundaryClassifierTests: XCTestCase {
    override func setUp() { TierMemory.reset() }
    override func tearDown() { TierMemory.reset() }

    private func completed(_ response: String) -> String {
        sse("response.completed", "\"response\":\(response)")
    }

    private var waitEvent: String {
        completed(#"{"status":"completed","output":[{"type":"message","content":[{"type":"output_text","text":"{\"kind\":\"wait\",\"prefix\":\"\"}"}]}]}"#)
    }

    private func appendEvent(kind: String = "append", prefix: String) -> String {
        let response = TranscriptionProtocol.json(["kind": kind, "prefix": prefix])
        return completed(TranscriptionProtocol.json([
            "status": "completed",
            "output": [["type": "message", "content": [["type": "output_text", "text": response]]]],
        ]))
    }

    func testOnlyAnEligibleOrdinaryRequestUsesTheStricterWordEdgePrompt() async throws {
        let phrase = "Restore the layout"
        let ordinary = VoiceBoundaryInput(recentContext: "", pending: phrase)
        let minimal = VoiceBoundaryInput(recentContext: "", pending: phrase, allowsDetachedCommaAppend: true)
        let quiet = VoiceBoundaryInput(recentContext: "", pending: phrase, quietRecheck: true, allowsDetachedCommaAppend: true)
        let scoped = VoiceBoundaryInput(recentContext: "", pending: phrase, proposedIgnoreBytes: 2,
                                        allowsDetachedCommaAppend: true)
        let allowed = appendEvent(prefix: phrase)
        let transport = FakeTransport(json: allowed)
        let classifier = try OpenAIVoiceBoundaryClassifier(apiKey: fakeKey, transport: transport)
        let proposal = try await classifier.classify(minimal)
        XCTAssertEqual(proposal.kind, .appendBeforeComma)
        XCTAssertEqual(proposal.prefix, phrase)
        XCTAssertEqual(transport.requests.count, 1)
        let eligiblePrompt = try XCTUnwrap(jsonBody(transport.requests.first)["instructions"] as? String)
        let expectedSupplement = """
        Additional requirement for this ordinary check of a still-growing word. Approve append of ALL pending only when it is a clear, affirmative, independent request and an immediately following detached ASCII comma could only be a delimiter. This includes ordinary complete actions and navigation to a clear single destination. Leading spaces or punctuation from a previous action can belong to the new request. Keep every original byte.
        If a comma could be part of a value, name, dictated or quoted content, number, UI label, list, literal address or URL, path, or unresolved qualification, return wait with empty prefix instead of a whole append. Do not shorten the request to evade the rule. Never append a negation, condition, example, incomplete phrase or ambiguous request. Apply this additional test only to a whole append. A genuine shorter independent first action with later words still uses the ordinary split rule. Other outcomes and all safety and scope rules are unchanged.
        """
        for (input, verifyingScope, expected) in [
            (ordinary, false, false), (minimal, false, true), (quiet, false, false),
            (scoped, false, false), (minimal, true, false),
        ] {
            let response = FakeTransport(json: waitEvent)
            let boundary = try OpenAIVoiceBoundaryClassifier(apiKey: fakeKey, transport: response)
            _ = try await boundary.classify(input, verifyingScope: verifyingScope)
            let body = jsonBody(response.requests.first)
            let text = try XCTUnwrap(body["text"] as? [String: Any])
            let format = try XCTUnwrap(text["format"] as? [String: Any])
            let schema = try XCTUnwrap(format["schema"] as? [String: Any])
            let properties = try XCTUnwrap(schema["properties"] as? [String: [String: Any]])
            let kinds = try XCTUnwrap(properties["kind"]?["enum"] as? [String])
            let prompt = try XCTUnwrap(body["instructions"] as? String)
            XCTAssertFalse(kinds.contains("append_before_comma"))
            let inputText = try XCTUnwrap(body["input"] as? String)
            let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(inputText.utf8)) as? [String: Any])
            XCTAssertNil(fields["allowsDetachedCommaAppend"])
            if expected {
                XCTAssertEqual(prompt, eligiblePrompt)
                XCTAssertEqual(body["model"] as? String, "gpt-6.1-terra")
                XCTAssertEqual(kinds, ["wait", "append", "correction", "cancel", "ignore"])
                XCTAssertEqual(schema["required"] as? [String], ["kind", "prefix"])
                XCTAssertEqual(schema["additionalProperties"] as? Bool, false)
            } else {
                XCTAssertEqual(eligiblePrompt, prompt + "\n\n" + expectedSupplement)
            }
            XCTAssertEqual(response.requests.count, 1)
        }
        let ordinaryResult = try await classifier.classify(ordinary)
        XCTAssertEqual(ordinaryResult.kind, .append)
        XCTAssertEqual(transport.requests.count, 2)
    }

    func testWordEdgeClassifierMapsOnlyACompletedByteExactWholeAppend() async throws {
        let phrase = " Collapse the sidebar"
        for (pending, prefix, expected) in [
            (phrase, phrase, VoiceBoundaryProposal.Kind.appendBeforeComma),
            (phrase + " and magnify the diagram", phrase, .append),
            (phrase, String(phrase.dropFirst()), .append),
            ("Show the re\u{301}sume\u{301}", "Show the résumé", .append),
        ] {
            let partial = sse("response.output_text.delta", #""delta":"{\"kind\":\"append\"}" "#)
            let response = FakeTransport(json: partial + appendEvent(prefix: prefix))
            let classifier = try OpenAIVoiceBoundaryClassifier(apiKey: fakeKey, transport: response)
            let result = try await classifier.classify(.init(recentContext: "", pending: pending, allowsDetachedCommaAppend: true))
            XCTAssertEqual(result.kind, expected)
            XCTAssertTrue(result.prefix.utf8.elementsEqual(prefix.utf8))
            XCTAssertEqual(response.requests.count, 1)
        }

        for raw in [appendEvent(kind: "append_before_comma", prefix: phrase),
                    appendEvent(kind: "fresh_append", prefix: phrase),
                    sse("response.output_text.delta", #""delta":"{\"kind\":\"append\",\"prefix\":\" Collapse the sidebar\"}""#)] {
            let transport = FakeTransport(json: raw)
            let classifier = try OpenAIVoiceBoundaryClassifier(apiKey: fakeKey, transport: transport)
            do {
                _ = try await classifier.classify(.init(recentContext: "", pending: phrase, allowsDetachedCommaAppend: true))
                XCTFail("An internal kind or unfinished stream cannot authorize the comma path")
            } catch { XCTAssertEqual(transport.requests.count, 1) }
        }
    }

    func testAssembledRequestUsesPrivateStructuredHTTPSAndPreservesInput() async throws {
        let transport = FakeTransport(json: completed("""
        {"status":"completed","output":[{"type":"reasoning"},{"type":"message","content":[
          {"type":"output_text","text":"{\\"kind\\":\\"append\\",\\"prefix\\":\\" Fixture β\\"}"}]}]}
        """.split(separator: "\n").joined()))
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
        XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "text/event-stream")
        XCTAssertEqual(body["model"] as? String, "gpt-5.6-luna")
        XCTAssertEqual(body["store"] as? Bool, false)
        XCTAssertEqual(body["stream"] as? Bool, true)
        XCTAssertEqual(body["service_tier"] as? String, "fast")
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
        let transport = FakeTransport(json: waitEvent)
        let classifier = try OpenAIVoiceBoundaryClassifier(apiKey: fakeKey, transport: transport)
        _ = try await classifier.classify(.init(recentContext: "", pending: "Fixture"))

        let prompt = try XCTUnwrap(jsonBody(transport.requests.first)["instructions"] as? String)
        let body = jsonBody(transport.requests.first)
        XCTAssertEqual(body["model"] as? String, "gpt-6.1-terra")
        XCTAssertEqual((body["reasoning"] as? [String: String])?["effort"], "none")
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
            #"pending: "Open a new window go to" -> append "Open a new window""#,
            #"pending: " go to" -> wait """#,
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

    func testIndependentScopeVerificationKeepsCarefulModelWithoutHintingTheBoundary() async throws {
        let transport = FakeTransport(json: waitEvent)
        let classifier = try OpenAIVoiceBoundaryClassifier(apiKey: fakeKey, transport: transport)
        let input = VoiceBoundaryInput(recentContext: "", pending: "Fixture")
        _ = try await classifier.classify(input, verifyingScope: true)

        let body = jsonBody(transport.requests.first)
        XCTAssertEqual(body["model"] as? String, "gpt-5.6-luna")
        XCTAssertEqual((body["reasoning"] as? [String: String])?["effort"], "low")
        let encodedInput = try XCTUnwrap(body["input"] as? String)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(encodedInput.utf8)) as? [String: Any])
        XCTAssertNil(fields["proposedIgnoreBytes"])
        XCTAssertNil(fields["verifyingScope"])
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
            let transport = FakeTransport(json: waitEvent)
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
            let classifier = try OpenAIVoiceBoundaryClassifier(apiKey: fakeKey, transport: FakeTransport(json: completed(response)))
            do {
                _ = try await classifier.classify(.init(recentContext: "", pending: "Fixture"))
                XCTFail("Expected unusable classifier output to fail")
            } catch {}
        }
    }

    func testFragmentedSSEUsesOnlyTheStructuredCompletionAndDoesNotWaitForEOF() async throws {
        let transport = HeldBoundaryStream()
        let classifier = try OpenAIVoiceBoundaryClassifier(apiKey: fakeKey, transport: transport)
        let finished = Recorder<Bool>()
        let task = Task {
            defer { finished.add(true) }
            return try await classifier.classify(.init(recentContext: "", pending: "Fixture β"))
        }
        defer { task.cancel() }
        let delta = sse("response.output_text.delta", #""delta":"{\"kind\":\"append\",\"prefix\":\"Other fixture\"}""#)
        let terminal = completed(#"{"status":"completed","output":[{"type":"message","content":[{"type":"output_text","text":"{\"kind\":\"append\",\"prefix\":\"Fixture β\"}"}]}]}"#)
        let wire = (delta + terminal).replacingOccurrences(of: "\n", with: "\r\n")
        for byte in wire.utf8 { transport.continuation.yield(Data([byte])) }
        await waitUntil { !finished.all.isEmpty }
        if finished.all.isEmpty { task.cancel() }
        let result = try await task.value
        XCTAssertEqual(result.kind, .append)
        XCTAssertEqual(result.prefix, "Fixture β")
    }

    func testRejectsSSEWithoutAValidCompleteResponse() async throws {
        let delta = sse("response.output_text.delta", #""delta":"{\"kind\":\"wait\",\"prefix\":\"\"}""#)
        let cases = [
            delta,
            String(waitEvent.dropLast()),
            delta + sse("response.incomplete") + waitEvent,
            delta + sse("response.failed") + waitEvent,
            delta + sse("error") + waitEvent,
            delta + sse("response.refusal.done") + waitEvent,
            "event: response.completed\ndata: invalid\n\n" + waitEvent,
            String(repeating: ": filler\n", count: 15_000) + waitEvent,
        ]
        for (index, wire) in cases.enumerated() {
            let transport = FakeTransport(chunks: [wire])
            let classifier = try OpenAIVoiceBoundaryClassifier(apiKey: fakeKey, transport: transport)
            do {
                _ = try await classifier.classify(.init(recentContext: "", pending: "Fixture"))
                XCTFail("Expected unusable stream \(index) to fail")
            } catch {}
            XCTAssertEqual(transport.requests.count, 1)
        }
    }

    func testFastTierRejectionFallsBackOnlyOnTheNextScheduledCheck() async throws {
        let rejection = #"{"error":{"param":"service_tier","message":"Unsupported value for service_tier"}}"#
        let transport = SequenceTransport([FakeTransport(json: rejection, status: 400), FakeTransport(chunks: [waitEvent])])
        let classifier = try OpenAIVoiceBoundaryClassifier(apiKey: fakeKey, transport: transport)
        let input = VoiceBoundaryInput(recentContext: "", pending: "Fixture")
        do {
            _ = try await classifier.classify(input)
            XCTFail("An unsupported tier must end this request")
        } catch let error as ProviderError {
            XCTAssertEqual(error, .badRequest(status: 400))
        }
        XCTAssertEqual(transport.requests.count, 1)
        XCTAssertEqual(jsonBody(transport.requests.first)["service_tier"] as? String, "fast")
        let fallback = try await classifier.classify(input)
        XCTAssertEqual(fallback.kind, .wait)
        XCTAssertEqual(transport.requests.count, 2)
        XCTAssertNil(jsonBody(transport.requests.last)["service_tier"])
        _ = try await classifier.classify(input, verifyingScope: true)
        XCTAssertEqual(jsonBody(transport.requests.last)["service_tier"] as? String, "fast")
    }

    func testUnrelatedBadRequestDoesNotChangeFastTier() async throws {
        let rejection = #"{"error":{"param":"input","message":"Unsupported input value"}}"#
        let transport = SequenceTransport([FakeTransport(json: rejection, status: 400), FakeTransport(chunks: [waitEvent])])
        let classifier = try OpenAIVoiceBoundaryClassifier(apiKey: fakeKey, transport: transport)
        let input = VoiceBoundaryInput(recentContext: "", pending: "Fixture")
        do {
            _ = try await classifier.classify(input)
            XCTFail("Expected the first request to fail")
        } catch let error as ProviderError {
            XCTAssertEqual(error, .badRequest(status: 400))
        }
        XCTAssertEqual(transport.requests.count, 1)
        _ = try await classifier.classify(input)
        XCTAssertEqual(transport.requests.count, 2)
        XCTAssertEqual(jsonBody(transport.requests.last)["service_tier"] as? String, "fast")
    }

    func testCancellationWhileStreamingDiscardsPartialOutput() async throws {
        let transport = HeldBoundaryStream()
        let classifier = try OpenAIVoiceBoundaryClassifier(apiKey: fakeKey, transport: transport)
        let task = Task { try await classifier.classify(.init(recentContext: "", pending: "Fixture")) }
        defer { task.cancel() }
        await waitUntil { !transport.opens.all.isEmpty }
        let delta = sse("response.output_text.delta", #""delta":"{\"kind\":\"wait\",\"prefix\":\"\"}""#)
        transport.continuation.yield(Data(delta.utf8))
        task.cancel()
        transport.continuation.yield(Data(waitEvent.utf8))
        do {
            _ = try await task.value
            XCTFail("A cancelled stream must not return a proposal")
        } catch {
            XCTAssertEqual(ProviderError.from(error), .cancelled)
        }
        await waitUntil { !transport.terminations.all.isEmpty }
        XCTAssertEqual(transport.opens.all.count, 1)
    }
}

private final class HeldBoundaryStream: HTTPTransport, Sendable {
    private let body: AsyncThrowingStream<Data, Error>
    let continuation: AsyncThrowingStream<Data, Error>.Continuation
    let opens = Recorder<Bool>()
    let terminations = Recorder<Bool>()

    init() {
        (body, continuation) = AsyncThrowingStream.makeStream()
        continuation.onTermination = { [terminations] _ in terminations.add(true) }
    }

    func open(_ request: URLRequest) async throws -> (HTTPHead, AsyncThrowingStream<Data, Error>) {
        opens.add(true)
        return (HTTPHead(status: 200), body)
    }
}
