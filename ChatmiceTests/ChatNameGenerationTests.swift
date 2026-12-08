import CoreData
import XCTest
@testable import Chatmice

@MainActor
final class ChatNameGenerationTests: XCTestCase {
    func testLightweightSidebarRegenerationUsesFirstUserAndPersistsName() async throws {
        let fixture = try Fixture()
        let chat = fixture.chat()
        fixture.message(chat, body: "Assistant greeting", own: false, sequence: 1)
        fixture.message(chat, body: "Newest user topic", sequence: 3)
        fixture.message(chat, body: "Original user topic", sequence: 2)
        try fixture.context.save()
        let service = ControlledTitleService()
        let model = fixture.model(chat, service: service)
        model.regenerateChatName()
        XCTAssertTrue(model.isRegeneratingChatName)
        try await awaitCondition { service.requests.count == 1 }
        XCTAssertEqual(service.requests[0][1]["content"], "Original user topic")
        service.finish(.success("Suggested name:\n**  Useful title  **\nHope this helps."))
        try await awaitCondition { !model.isRegeneratingChatName }
        XCTAssertNil(model.chatNameGenerationError)
        XCTAssertEqual(chat.name, "Useful title")
        XCTAssertNil(model.messages)
        XCTAssertTrue(model.sortedMessages.isEmpty, "Regeneration must not load the sidebar row's timeline")
        let reader = NSManagedObjectContext(concurrencyType: .mainQueueConcurrencyType)
        reader.persistentStoreCoordinator = fixture.context.persistentStoreCoordinator
        XCTAssertEqual((try reader.existingObject(with: chat.objectID) as? ChatEntity)?.name, "Useful title")
    }

    func testTemporaryChatWithUnsavedHistoryRegeneratesWithoutTimelineFetch() async throws {
        let fixture = try Fixture()
        let chat = fixture.chat()
        let workspace = WorkspaceEntity(context: fixture.context)
        workspace.id = UUID()
        workspace.name = "Temporary Chats"
        workspace.isTemporary = true
        chat.workspace = workspace
        fixture.message(chat, body: "Temporary conversation topic")
        XCTAssertTrue(chat.objectID.isTemporaryID)
        let service = ControlledTitleService()
        let model = fixture.model(chat, service: service)
        model.regenerateChatName()
        try await awaitCondition { service.requests.count == 1 }
        XCTAssertEqual(service.requests[0][1]["content"], "Temporary conversation topic")
        service.finish(.success("Temporary title"))
        try await awaitCondition { !model.isRegeneratingChatName }
        XCTAssertEqual(chat.name, "Temporary title")
        XCTAssertFalse(chat.objectID.isTemporaryID)
        XCTAssertNil(model.messages)
        XCTAssertTrue(model.sortedMessages.isEmpty)
    }

    func testDuplicateRegenerationIsSuppressedUntilCompletion() async throws {
        let fixture = try Fixture()
        let chat = fixture.chat()
        fixture.message(chat, body: "One topic")
        let service = ControlledTitleService()
        let model = fixture.model(chat, service: service)
        model.regenerateChatName()
        model.regenerateChatName()
        try await awaitCondition { service.requests.count == 1 }
        model.regenerateChatName()
        await drainContext(fixture.context)
        XCTAssertEqual(service.requests.count, 1)
        XCTAssertTrue(model.isRegeneratingChatName)
        service.finish(.success("First title"))
        try await awaitCondition { !model.isRegeneratingChatName }
        model.regenerateChatName()
        try await awaitCondition { service.requests.count == 2 }
        service.finish(.success("Second title"))
        try await awaitCondition { !model.isRegeneratingChatName }
        XCTAssertEqual(chat.name, "Second title")
    }

    func testProviderFailureAndCancellationResetStateAndAllowRetry() async throws {
        let fixture = try Fixture()
        let chat = fixture.chat()
        fixture.message(chat, body: "Topic")
        let service = ControlledTitleService()
        let model = fixture.model(chat, service: service)
        for failure: APIError in [.unauthorized, .requestFailed(CancellationError())] {
            let count = service.requests.count
            model.regenerateChatName()
            XCTAssertNil(model.chatNameGenerationError)
            try await awaitCondition { service.requests.count == count + 1 }
            service.finish(.failure(failure))
            try await awaitCondition { !model.isRegeneratingChatName }
            XCTAssertEqual(model.chatNameGenerationError, failure.localizedDescription)
            XCTAssertEqual(chat.name, "Old title")
        }
        model.regenerateChatName()
        try await awaitCondition { service.requests.count == 3 }
        service.finish(.success("Recovered title"))
        try await awaitCondition { !model.isRegeneratingChatName }
        XCTAssertNil(model.chatNameGenerationError)
        XCTAssertEqual(chat.name, "Recovered title")
    }

    func testEmptyChatAndMissingConfigurationExplainWhyNoRequestWasSent() async throws {
        let fixture = try Fixture()
        let chat = fixture.chat()
        let service = ControlledTitleService()
        let model = fixture.model(chat, service: service)
        model.regenerateChatName()
        try await awaitCondition { !model.isRegeneratingChatName }
        XCTAssertEqual(model.chatNameGenerationError, "Send a message in this chat before regenerating its name.")
        XCTAssertTrue(service.requests.isEmpty)
        XCTAssertEqual(chat.name, "Old title")
        let unconfigured = ChatViewModel(chat: chat, viewContext: fixture.context, loadsMessages: false)
        unconfigured.regenerateChatName()
        XCTAssertFalse(unconfigured.isRegeneratingChatName)
        XCTAssertEqual(unconfigured.chatNameGenerationError,
                       "Configure an API service and model before regenerating the chat name.")
    }

    func testBlankProviderTitleDoesNotEraseExistingName() async throws {
        let fixture = try Fixture()
        let chat = fixture.chat()
        fixture.message(chat, body: "Topic")
        let service = ControlledTitleService()
        let model = fixture.model(chat, service: service)
        model.regenerateChatName()
        try await awaitCondition { service.requests.count == 1 }
        service.finish(.success(" \n \t"))
        try await awaitCondition { !model.isRegeneratingChatName }
        XCTAssertEqual(chat.name, "Old title")
        XCTAssertEqual(model.chatNameGenerationError, APIError.invalidResponse.localizedDescription)
    }

    func testSaveFailurePreservesOldNameAndOtherPendingEdits() async throws {
        let fixture = try Fixture()
        let chat = fixture.chat()
        fixture.message(chat, body: "Topic")
        try fixture.context.save()
        chat.draftMessage = "Unrelated unsaved draft"
        fixture.context.rejectsSave = true
        let service = ControlledTitleService()
        let model = fixture.model(chat, service: service)
        model.regenerateChatName()
        try await awaitCondition { service.requests.count == 1 }
        service.finish(.success("Cannot persist this title"))
        try await awaitCondition { !model.isRegeneratingChatName }
        XCTAssertEqual(chat.name, "Old title")
        XCTAssertEqual(chat.draftMessage, "Unrelated unsaved draft")
        XCTAssertEqual(model.chatNameGenerationError, "Isolated title save failure")
        XCTAssertTrue(fixture.context.hasChanges)
    }

    func testAutomaticNamedChatSkipCompletesWithoutRequest() async throws {
        let fixture = try Fixture()
        let chat = fixture.chat()
        fixture.message(chat, body: "Topic")
        let service = ControlledTitleService()
        let manager = MessageManager(apiService: service, viewContext: fixture.context)
        let result: Result<Void, Error> = await withCheckedContinuation { continuation in
            manager.generateChatNameIfNeeded(chat: chat) { continuation.resume(returning: $0) }
        }
        try result.get()
        XCTAssertTrue(service.requests.isEmpty)
        XCTAssertEqual(chat.name, "Old title")
    }

    func testActualProviderHTTPFailureReachesSidebarModel() async throws {
        let fixture = try Fixture()
        let chat = fixture.chat()
        fixture.message(chat, body: "HTTP failure topic")
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [UnauthorizedTitleURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let config = APIServiceConfig(name: "Isolated title HTTP fixture", apiUrl: URL(string: "https://title-fixture.invalid/v1")!,
                                      apiKey: "fixture-key", model: "fixture-model", type: "chatgpt")
        let service = ChatGPTHandler(config: config, session: session)
        let model = fixture.model(chat, service: service)
        model.regenerateChatName()
        try await awaitCondition { !model.isRegeneratingChatName }
        XCTAssertEqual(model.chatNameGenerationError, APIError.unauthorized.localizedDescription)
        XCTAssertEqual(chat.name, "Old title")
    }

    private func awaitCondition(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !condition() {
            guard ContinuousClock.now < deadline else {
                XCTFail("Title generation did not complete within two seconds")
                throw CancellationError()
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private func drainContext(_ context: NSManagedObjectContext) async {
        await withCheckedContinuation { continuation in
            context.perform { continuation.resume() }
        }
    }

    private final class Fixture {
        let context: TitleSaveContext
        init() throws {
            let coordinator = NSPersistentStoreCoordinator(managedObjectModel: PersistenceController.shared.container.managedObjectModel)
            try coordinator.addPersistentStore(ofType: NSInMemoryStoreType, configurationName: nil, at: nil)
            context = TitleSaveContext(concurrencyType: .mainQueueConcurrencyType)
            context.persistentStoreCoordinator = coordinator
        }
        func chat() -> ChatEntity {
            let chat = ChatEntity(context: context)
            chat.id = UUID()
            chat.name = "Old title"
            chat.gptModel = "fixture-model"
            chat.systemMessage = "You are a helpful assistant."
            chat.requestMessages = []
            return chat
        }
        @discardableResult
        func message(_ chat: ChatEntity, body: String, own: Bool = true, sequence: Int64 = 1) -> MessageEntity {
            let message = MessageEntity(context: context)
            message.id = sequence
            message.sequence = sequence
            message.timestamp = Date()
            message.kind = MessageKind.message.rawValue
            message.own = own
            message.body = body
            message.chat = chat
            return message
        }
        func model(_ chat: ChatEntity, service: APIService) -> ChatViewModel {
            ChatViewModel(chat: chat, viewContext: context, loadsMessages: false,
                          messageManager: MessageManager(apiService: service, viewContext: context))
        }
    }
}

private final class TitleSaveContext: NSManagedObjectContext, @unchecked Sendable {
    var rejectsSave = false
    override func save() throws {
        if rejectsSave {
            throw NSError(domain: "ChatNameGenerationTests", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "Isolated title save failure"])
        }
        try super.save()
    }
}

private final class ControlledTitleService: APIService {
    let name = "Controlled title provider"
    let baseURL = URL(string: "https://title-fixture.invalid")!
    private(set) var requests: [[[String: String]]] = []
    private var completion: ((Result<String, APIError>) -> Void)?
    func sendMessage(_ messages: [[String: String]], temperature: Float,
                     completion: @escaping (Result<String, APIError>) -> Void) {
        requests.append(messages)
        self.completion = completion
    }
    func finish(_ result: Result<String, APIError>) {
        let callback = completion
        completion = nil
        callback?(result)
    }
    func sendMessageStream(_ messages: [[String: String]], temperature: Float) async throws
        -> AsyncThrowingStream<String, Error> {
        throw APIError.invalidResponse
    }
}

private final class UnauthorizedTitleURLProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "title-fixture.invalid" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let response = HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"error":{"message":"Unauthorized fixture"}}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
