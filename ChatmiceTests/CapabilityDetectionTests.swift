import XCTest
import AppKit
import AVFoundation

@testable import Chatmice

final class CapabilityDetectionTests: XCTestCase {
    override func tearDown() {
        CapabilityProbeURLProtocol.requestHandler = nil
        super.tearDown()
    }

    func testSemanticProbeResponsesAcrossProtocols() {
        let visionResponses: [(type: String, json: String)] = [
            ("deepseek", #"{"choices":[{"message":{"content":"red"}}]}"#),
            ("claude", #"{"content":[{"type":"text","text":"red"}]}"#),
            ("gemini", #"{"candidates":[{"content":{"parts":[{"text":"red"}]}}]}"#),
            ("openai-responses", #"{"output":[{"content":[{"text":"red"}]}]}"#),
            ("ollama", #"{"message":{"content":"red"}}"#)
        ]
        for response in visionResponses {
            XCTAssertTrue(
                ModelCapabilityProbe.responseProvesVision(
                    data: Data(response.json.utf8),
                    serviceType: response.type
                ),
                response.type
            )
        }

        let audioResponses: [(type: String, json: String)] = [
            ("chatgpt", #"{"choices":[{"message":{"content":"two"}}]}"#),
            ("claude", #"{"content":[{"type":"text","text":"two"}]}"#),
            ("gemini", #"{"candidates":[{"content":{"parts":[{"text":"two"}]}}]}"#),
            ("openai-responses", #"{"output":[{"content":[{"text":"two"}]}]}"#),
            ("ollama", #"{"message":{"content":"two"}}"#)
        ]
        for response in audioResponses {
            XCTAssertTrue(
                ModelCapabilityProbe.responseProvesAudio(
                    data: Data(response.json.utf8),
                    serviceType: response.type
                ),
                response.type
            )
        }

        let genericSuccess = Data(#"{"choices":[{"message":{"content":"OK"}}]}"#.utf8)
        XCTAssertFalse(ModelCapabilityProbe.responseProvesVision(data: genericSuccess, serviceType: "chatgpt"))
        XCTAssertFalse(ModelCapabilityProbe.responseProvesAudio(data: genericSuccess, serviceType: "chatgpt"))
    }

    func testCapabilityResultsPreserveNegativeOverrides() throws {
        let serviceID = UUID()
        let key = "modelCapabilityTests.v3.\(serviceID.uuidString)"
        defer { UserDefaults.standard.removeObject(forKey: key) }
        let results = [
            "failed": ModelCapabilityTestResult(
                connectionSucceeded: true,
                visionSupported: false,
                audioSupported: false,
                reasoningSupported: false,
                testedAt: Date(),
                errorMessage: nil
            ),
            "verified": ModelCapabilityTestResult(
                connectionSucceeded: true,
                visionSupported: true,
                audioSupported: true,
                reasoningSupported: true,
                testedAt: Date(),
                errorMessage: nil
            )
        ]
        UserDefaults.standard.set(try JSONEncoder().encode(results), forKey: key)

        let restored = ModelCapabilityTestStore.results(for: serviceID)
        XCTAssertEqual(restored["failed"]?.visionSupported, false)
        XCTAssertEqual(restored["failed"]?.audioSupported, false)
        XCTAssertEqual(restored["failed"]?.reasoningSupported, false)
        XCTAssertEqual(restored["verified"]?.visionSupported, true)
        XCTAssertEqual(restored["verified"]?.audioSupported, true)
        XCTAssertEqual(restored["verified"]?.reasoningSupported, true)
    }

    func testAudioProbeRunsBeforeOtherOptionalCapabilities() async throws {
        var requestKinds: [String] = []
        CapabilityProbeURLProtocol.requestHandler = { request in
            let data = try requestBodyData(request)
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let messages = body["messages"] as? [[String: Any]]
            let parts = messages?.first?["content"] as? [[String: Any]] ?? []
            let kind: String
            let responseText: String
            if parts.contains(where: { $0["type"] as? String == "input_audio" }) {
                kind = "audio"
                responseText = "two"
            } else if parts.contains(where: { $0["type"] as? String == "image_url" }) {
                kind = "vision"
                responseText = "red"
            } else if body["reasoning_effort"] != nil {
                kind = "reasoning"
                responseText = "OK"
            } else {
                kind = "connection"
                responseText = "OK"
            }
            requestKinds.append(kind)
            let response = HTTPURLResponse(
                url: try XCTUnwrap(request.url),
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!
            let payload = try JSONSerialization.data(
                withJSONObject: ["choices": [["message": ["content": responseText]]]]
            )
            return (response, payload)
        }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CapabilityProbeURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let config = APIServiceConfig(
            name: "Capability Probe",
            apiUrl: URL(string: "https://probe.invalid/v1")!,
            apiKey: "fixture",
            model: "multimodal-model",
            type: "chatgpt"
        )

        let result = await ModelCapabilityProbe.test(
            config: config,
            modelID: "multimodal-model",
            session: session
        )
        XCTAssertEqual(requestKinds, ["connection", "audio", "vision", "reasoning"])
        XCTAssertTrue(result.connectionSucceeded)
        XCTAssertEqual(result.audioSupported, true)
        XCTAssertEqual(result.visionSupported, true)
        XCTAssertEqual(result.reasoningSupported, true)
    }

    func testGeminiMultimodalProbeUsesProductionWireFormatAndValidFixtures() async throws {
        var requestKinds: [String] = []
        CapabilityProbeURLProtocol.requestHandler = { request in
            XCTAssertEqual(request.url?.absoluteString, "https://probe.invalid/v1beta/models/gemini-fixture:generateContent")
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.value(forHTTPHeaderField: "x-goog-api-key"), "fixture")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture")
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Probe-Fixture"), "gemini")
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: requestBodyData(request)) as? [String: Any])
            let contents = try XCTUnwrap(body["contents"] as? [[String: Any]])
            XCTAssertEqual(contents.count, 1)
            XCTAssertEqual(contents.first?["role"] as? String, "user")
            let parts = try XCTUnwrap(contents.first?["parts"] as? [[String: Any]])
            let responseParts: [[String: Any]]
            if let inlinePart = parts.first(where: { $0["inlineData"] != nil }) {
                let inline = try XCTUnwrap(inlinePart["inlineData"] as? [String: Any])
                let mimeType = try XCTUnwrap(inline["mimeType"] as? String)
                let base64 = try XCTUnwrap(inline["data"] as? String)
                let fixture = try XCTUnwrap(Data(base64Encoded: base64))
                let productionPart = GeminiPartRequest(inlineData: GeminiInlineData(mimeType: mimeType, data: base64))
                let productionJSON = try JSONSerialization.jsonObject(with: JSONEncoder().encode(productionPart)) as? NSDictionary
                XCTAssertEqual(inlinePart as NSDictionary, productionJSON)
                XCTAssertNil(inlinePart["inline_data"])
                XCTAssertNil(inline["mime_type"])
                XCTAssertEqual(parts.count, 2)
                let prompt = try XCTUnwrap(parts.last?["text"] as? String)
                if mimeType == "audio/wav" {
                    requestKinds.append("audio")
                    XCTAssertTrue(prompt.contains("beeps"))
                    XCTAssertFalse(prompt.contains("two"))
                    try assertTwoBeepWAV(fixture)
                    responseParts = [
                        ["thought": true, "text": "I hear two distinct tones separated by silence."],
                        ["text": "**two**"]
                    ]
                } else {
                    requestKinds.append("vision")
                    XCTAssertEqual(mimeType, "image/png")
                    XCTAssertTrue(prompt.contains("color"))
                    XCTAssertFalse(prompt.contains("red"))
                    try assertCompleteRedPNG(fixture)
                    responseParts = [
                        ["thought": true, "text": "The image is a solid red square."],
                        ["text": "r"], ["text": "ed"]
                    ]
                }
            } else {
                requestKinds.append(body["generationConfig"] == nil ? "connection" : "reasoning")
                responseParts = [["text": "OK"]]
            }
            let response = try XCTUnwrap(HTTPURLResponse(url: try XCTUnwrap(request.url), statusCode: 200, httpVersion: nil, headerFields: nil))
            return (response, try JSONSerialization.data(withJSONObject: ["candidates": [["content": ["parts": responseParts]]]]))
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CapabilityProbeURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let config = APIServiceConfig(
            name: "Gemini Probe", apiUrl: URL(string: "https://probe.invalid/v1beta")!,
            apiKey: "fixture", model: "not-the-selected-model", type: "gemini",
            customHeaders: ["X-Probe-Fixture": "gemini"]
        )
        let result = await ModelCapabilityProbe.test(config: config, modelID: "gemini-fixture", session: session)
        XCTAssertEqual(requestKinds, ["connection", "audio", "vision", "reasoning"])
        XCTAssertTrue(result.connectionSucceeded)
        XCTAssertEqual(result.audioSupported, true)
        XCTAssertEqual(result.visionSupported, true)
        XCTAssertEqual(result.reasoningSupported, true)
        XCTAssertNil(result.errorMessage)
    }

    func testGeminiSemanticProofIgnoresThoughtsButRejectsWrongAnswers() {
        let wrongVision = Data(#"{"candidates":[{"content":{"parts":[{"thought":true,"text":"red"},{"text":"blue"}]}}]}"#.utf8)
        let wrongAudio = Data(#"{"candidates":[{"content":{"parts":[{"thought":true,"text":"two"},{"text":"one"}]}}]}"#.utf8)
        let thoughtsOnly = Data(#"{"candidates":[{"content":{"parts":[{"thought":true,"text":"red"},{"thought":true,"text":"two"}]}}]}"#.utf8)
        let genericSuccess = Data(#"{"candidates":[{"content":{"parts":[{"text":"OK"}]}}]}"#.utf8)
        XCTAssertFalse(ModelCapabilityProbe.responseProvesVision(data: wrongVision, serviceType: "gemini"))
        XCTAssertFalse(ModelCapabilityProbe.responseProvesAudio(data: wrongAudio, serviceType: "gemini"))
        XCTAssertFalse(ModelCapabilityProbe.responseProvesVision(data: thoughtsOnly, serviceType: "gemini"))
        XCTAssertFalse(ModelCapabilityProbe.responseProvesAudio(data: thoughtsOnly, serviceType: "gemini"))
        XCTAssertFalse(ModelCapabilityProbe.responseProvesVision(data: genericSuccess, serviceType: "gemini"))
        XCTAssertFalse(ModelCapabilityProbe.responseProvesAudio(data: genericSuccess, serviceType: "gemini"))
    }
}

private func assertTwoBeepWAV(_ data: Data) throws {
    XCTAssertGreaterThanOrEqual(data.count, 44)
    let header = try XCTUnwrap(data.count >= 44 ? [UInt8](data.prefix(44)) : nil)
    XCTAssertEqual(String(decoding: header[0..<4], as: UTF8.self), "RIFF")
    XCTAssertEqual(String(decoding: header[8..<16], as: UTF8.self), "WAVEfmt ")
    XCTAssertEqual(Array(header[16..<24]), [16, 0, 0, 0, 1, 0, 1, 0])
    XCTAssertEqual(Array(header[24..<36]), [64, 31, 0, 0, 128, 62, 0, 0, 2, 0, 16, 0])
    XCTAssertEqual(String(decoding: header[36..<40], as: UTF8.self), "data")
    XCTAssertEqual(Array(header[40..<44]), [128, 37, 0, 0])
    XCTAssertEqual(Array(header[4..<8]), [164, 37, 0, 0])
    XCTAssertEqual(data.count, 44 + 9_600)
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("wav")
    try data.write(to: url)
    defer { try? FileManager.default.removeItem(at: url) }
    let file = try AVAudioFile(forReading: url)
    XCTAssertEqual(file.processingFormat.sampleRate, 8_000)
    XCTAssertEqual(file.processingFormat.channelCount, 1)
    XCTAssertEqual(file.length, 4_800)
    let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
    try file.read(into: buffer)
    let samples = try XCTUnwrap(buffer.floatChannelData?.pointee)
    XCTAssertEqual(buffer.frameLength, 4_800)
    for range in [0..<400, 1_600..<2_800, 4_000..<4_800] {
        XCTAssertTrue(range.allSatisfy { samples[$0] == 0 })
    }
    for range in [400..<1_600, 2_800..<4_000] {
        let meanSquare = range.reduce(Float.zero) { $0 + samples[$1] * samples[$1] } / Float(range.count)
        XCTAssertGreaterThan(meanSquare, 0.05)
    }
}

private func assertCompleteRedPNG(_ data: Data) throws {
    let bytes = [UInt8](data)
    XCTAssertEqual(Array(bytes.prefix(8)), [137, 80, 78, 71, 13, 10, 26, 10])
    func uint32(at offset: Int) -> UInt32 {
        bytes[offset..<offset + 4].reduce(UInt32.zero) { ($0 << 8) | UInt32($1) }
    }
    var offset = 8
    var chunkTypes: [String] = []
    while offset < bytes.count {
        let headerEnd = try XCTUnwrap(offset + 12 <= bytes.count ? offset + 8 : nil, "Truncated PNG chunk header")
        let length = Int(uint32(at: offset))
        let chunkEnd = try XCTUnwrap(headerEnd + length + 4 <= bytes.count ? headerEnd + length : nil, "Truncated PNG chunk payload")
        var crc: UInt32 = 0xffff_ffff
        for byte in bytes[offset + 4..<chunkEnd] {
            crc ^= UInt32(byte)
            for _ in 0..<8 { crc = (crc >> 1) ^ (crc & 1 == 0 ? 0 : 0xedb8_8320) }
        }
        XCTAssertEqual(crc ^ 0xffff_ffff, uint32(at: chunkEnd), "Invalid PNG chunk CRC")
        chunkTypes.append(String(decoding: bytes[offset + 4..<headerEnd], as: UTF8.self))
        offset = chunkEnd + 4
    }
    XCTAssertEqual(chunkTypes, ["IHDR", "IDAT", "IEND"])
    XCTAssertEqual(offset, bytes.count)
    let bitmap = try XCTUnwrap(NSBitmapImageRep(data: data))
    XCTAssertEqual(bitmap.pixelsWide, 64)
    XCTAssertEqual(bitmap.pixelsHigh, 64)
    XCTAssertEqual(bitmap.bitsPerSample, 8)
    var pixel = [Int](repeating: 0, count: bitmap.samplesPerPixel)
    for y in 0..<bitmap.pixelsHigh {
        for x in 0..<bitmap.pixelsWide {
            pixel.withUnsafeMutableBufferPointer {
                bitmap.getPixel($0.baseAddress!, atX: x, y: y)
            }
            XCTAssertEqual(Array(pixel.prefix(3)), [255, 0, 0])
        }
    }
}

private func requestBodyData(_ request: URLRequest) throws -> Data {
    if let body = request.httpBody { return body }
    let stream = try XCTUnwrap(request.httpBodyStream)
    stream.open()
    defer { stream.close() }
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 4_096)
    while stream.hasBytesAvailable {
        let count = stream.read(&buffer, maxLength: buffer.count)
        if count < 0 { throw try XCTUnwrap(stream.streamError) }
        if count == 0 { break }
        data.append(buffer, count: count)
    }
    return data
}
private final class CapabilityProbeURLProtocol: URLProtocol {

    static var requestHandler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        do {
            let handler = try XCTUnwrap(Self.requestHandler)
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}
