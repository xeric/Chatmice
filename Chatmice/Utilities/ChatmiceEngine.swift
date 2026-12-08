//
//  ChatmiceEngine.swift
//  Chatmice
//
//  APIService Proxy that orchestrates multi-turn Agent tool calling (MCP, Bash, Skills).
//  Integrates with MessageManager and ChatView through the existing API service interface.
//

import AppKit
import CoreData
import Foundation
import UniformTypeIdentifiers

private actor BashApprovalSession {
    static let shared = BashApprovalSession()
    private var approved = false

    func isApproved() -> Bool { approved }
    func approve() { approved = true }
}

private enum BashApprovalDecision {
    case deny
    case allowOnce
    case allowSession
}

@MainActor
private final class BashApprovalResponder: NSObject {
    @objc func allowOnce() {
        NSApp.stopModal(withCode: .alertFirstButtonReturn)
    }

    @objc func allowSession() {
        NSApp.stopModal(withCode: .alertSecondButtonReturn)
    }

    @objc func deny() {
        NSApp.stopModal(withCode: .alertThirdButtonReturn)
    }
}

class ChatmiceEngine: APIService, AgentActivityReporting {
    let name: String
    let baseURL: URL
    private let baseService: APIService
    private let contextService: APIService
    private let config: APIServiceConfiguration
    private let chatID: UUID?
    private let workspaceURL: URL
    private let session: URLSession
    private let attachmentContext: NSManagedObjectContext?
    private let contextWindowTokens: Int?
    private let defaults: UserDefaults
    private var activeTask: Task<Void, Never>?
    private let activityHandlerLock = NSLock()
    private var activityHandler: (@Sendable (AgentActivitySignal) -> Void)?
    private let tokenUsageTracker = ModelTokenUsageTracker()
    private let completedTurnUsageTracker = ModelTokenUsageTracker()

    static let toolsEnabledKey = "chatmiceToolsEnabled"
    static let bashEnabledKey = "chatmiceBashEnabled"
    static let skillsEnabledKey = "chatmiceSkillsEnabled"
    static let computerEnabledKey = "chatmiceComputerEnabled"
    static let bashApprovalModeKey = "chatmiceBashApprovalMode"
    static let legacyBashAutoConfirmKey = "chatmiceBashAutoConfirm"

    init(
        baseService: APIService,
        config: APIServiceConfiguration,
        chatID: UUID? = nil,
        workspaceURL: URL? = nil,
        session: URLSession = .shared,
        attachmentContext: NSManagedObjectContext? = nil,
        contextWindowTokens: Int? = nil,
        defaults: UserDefaults = .standard
    ) {
        self.baseService = baseService
        // Responses can otherwise attach image_generation even to a checkpoint request.
        self.contextService = baseService is OpenAIResponsesHandler
            ? OpenAIResponsesHandler(config: config, session: session, imageGenerationSupported: false)
            : baseService
        self.config = config
        self.chatID = chatID
        self.workspaceURL = (workspaceURL ?? WorkspaceManager.temporaryWorkspaceURL)
            .standardizedFileURL
            .resolvingSymlinksInPath()
        self.session = session
        self.attachmentContext = attachmentContext
        self.contextWindowTokens = contextWindowTokens
        self.defaults = defaults
        self.name = config.name
        self.baseURL = config.apiUrl
    }

    func setActivityHandler(_ handler: (@Sendable (AgentActivitySignal) -> Void)?) {
        activityHandlerLock.lock()
        activityHandler = handler
        activityHandlerLock.unlock()
    }

    private func reportActivity(_ signal: AgentActivitySignal) {
        activityHandlerLock.lock()
        let handler = activityHandler
        activityHandlerLock.unlock()
        handler?(signal)
    }

    func sendMessage(
        _ requestMessages: [[String: String]],
        temperature: Float,
        completion: @escaping (Result<String, APIError>) -> Void
    ) {
        Task {
            do {
                let stream = try await sendMessageStream(requestMessages, temperature: temperature)
                var accumulated = ""
                for try await chunk in stream {
                    accumulated += chunk
                }
                DispatchQueue.main.async {
                    completion(.success(accumulated))
                }
            }
            catch let err as APIError {
                DispatchQueue.main.async { completion(.failure(err)) }
            }
            catch {
                DispatchQueue.main.async { completion(.failure(.requestFailed(error))) }
            }
        }
    }

    static func shouldUseAgentRequestPath(toolsEnabled: Bool, searchMode: SearchMode) -> Bool {
        toolsEnabled || searchMode != .off
    }
    static func effectiveSearchMode(
        searchEnabled: Bool,
        storedMode: SearchMode,
        isSonarModel: Bool
    ) -> SearchMode {
        guard searchEnabled else { return .off }
        return isSonarModel && storedMode == .web ? .native : storedMode
    }

    func sendMessageStream(
        _ requestMessages: [[String: String]],
        temperature: Float
    ) async throws -> AsyncThrowingStream<String, Error> {
        _ = tokenUsageTracker.consume()
        _ = completedTurnUsageTracker.consume()
        _ = baseService.consumeLatestTokenUsage()
        let defaults = self.defaults
        let agentToolsEnabled = (defaults.object(forKey: Self.toolsEnabledKey) as? Bool) ?? true
        let searchMode = activeSearchMode
        AppLogger.shared.info(
            "engine.request provider=\(serviceType) model=\(config.model) url=\(baseURL.absoluteString) tools=\(agentToolsEnabled) search=\(searchMode.rawValue)"
        )

        guard Self.shouldUseAgentRequestPath(toolsEnabled: agentToolsEnabled, searchMode: searchMode) else {
            return try await baseService.sendMessageStream(requestMessages, temperature: temperature)
        }
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try await self.runToolLoop(
                        requestMessages: requestMessages,
                        temperature: temperature,
                        continuation: continuation
                    )
                    continuation.finish()
                }
                catch {
                    AppLogger.shared.error(
                        "engine.request.failed provider=\(self.serviceType) model=\(self.config.model) error=\(error.localizedDescription)"
                    )
                    continuation.finish(throwing: error)
                }
            }
            self.activeTask = task
            continuation.onTermination = { _ in
                task.cancel()
                self.baseService.cancelCurrentRequest()
                self.contextService.cancelCurrentRequest()
            }
        }
    }

    func fetchModels() async throws -> [AIModel] {
        return try await baseService.fetchModels()
    }

    func consumeLatestTokenUsage() -> ModelTokenUsage? {
        completedTurnUsageTracker.consume() ?? tokenUsageTracker.consume() ?? baseService.consumeLatestTokenUsage()
    }

    func compactContext(_ source: String) async throws -> ContextCompactionResult {
        try Task.checkCancellation()
        let messages = [
            [
                "role": "system",
                "content": """
                    Create a durable conversation checkpoint. Preserve user goals, preferences, decisions, facts,\
                     referenced files and attachments, completed actions, important tool results, errors, and open work.\
                     Omit greetings, repetition, and raw logs. Never invent facts. Return only the checkpoint summary.
                    """,
            ],
            ["role": "user", "content": source],
        ]
        let stream = try await baseService.sendMessageStream(messages, temperature: 0.2)
        var summary = ""
        for try await chunk in stream {
            try Task.checkCancellation()
            summary += chunk
        }
        let trimmed = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw APIError.invalidResponse }
        return ContextCompactionResult(summary: trimmed, usage: baseService.consumeLatestTokenUsage())
    }

    func cancelCurrentRequest() {
        activeTask?.cancel()
        activeTask = nil
        baseService.cancelCurrentRequest()
        contextService.cancelCurrentRequest()
    }
    @MainActor
    private static func requestBashApproval(prompt: String) -> BashApprovalDecision {
        let alert = NSAlert()
        alert.messageText = "Run Bash Command?"
        alert.informativeText = prompt
        alert.alertStyle = .warning

        alert.addButton(withTitle: "Allow Once")

        let sessionButton = alert.addButton(withTitle: "Allow in This Session")
        sessionButton.bezelColor = .systemPurple
        sessionButton.contentTintColor = .white

        let denyButton = alert.addButton(withTitle: "Deny")

        let responder = BashApprovalResponder()
        alert.buttons[0].target = responder
        alert.buttons[0].action = #selector(BashApprovalResponder.allowOnce)
        alert.buttons[1].target = responder
        alert.buttons[1].action = #selector(BashApprovalResponder.allowSession)
        alert.buttons[2].target = responder
        alert.buttons[2].action = #selector(BashApprovalResponder.deny)

        let parentWindow =
            NSApp.keyWindow ?? NSApp.mainWindow
            ?? NSApp.windows.first(where: { $0 !== alert.window && $0.isVisible })
        let alertWindow = alert.window
        alertWindow.contentView?.layoutSubtreeIfNeeded()
        denyButton.keyEquivalent = "\u{1b}"
        alertWindow.makeKeyAndOrderFront(nil)
        if let parentWindow {
            let parentFrame = parentWindow.frame
            let alertFrame = alertWindow.frame
            alertWindow.setFrameOrigin(
                NSPoint(
                    x: parentFrame.midX - alertFrame.width / 2,
                    y: parentFrame.midY - alertFrame.height / 2
                )
            )
        }

        let response = NSApp.runModal(for: alertWindow)
        alertWindow.orderOut(nil)
        switch response {
        case .alertFirstButtonReturn:
            return .allowOnce
        case .alertSecondButtonReturn:
            return .allowSession
        default:
            return .deny
        }
    }

    // MARK: - Agent Tool Loop Engine
    private func runToolLoop(
        requestMessages: [[String: String]],
        temperature: Float,
        continuation: AsyncThrowingStream<String, Error>.Continuation
    ) async throws {
        // Perplexity Sonar models provide search natively but reject OpenAI function tools.
        // Send the normal chat request directly instead of entering Chatmice's tool loop.
        if isSonarModel {
            let stream = try await baseService.sendMessageStream(requestMessages, temperature: temperature)
            for try await chunk in stream {
                continuation.yield(chunk)
            }
            return
        }
        let box = ToolBox()
        let defaults = self.defaults
        let agentToolsEnabled = (defaults.object(forKey: Self.toolsEnabledKey) as? Bool) ?? true
        let disabledSources = ToolSelectionStore.disabledSourceIDs(for: chatID)
        let fileToolsEnabled =
            agentToolsEnabled
            && (defaults.object(forKey: "chatmiceFileToolsEnabled") as? Bool ?? true)
            && !disabledSources.contains(ToolSourceID.fileTool)
        let codeExecutionEnabled =
            agentToolsEnabled
            && (defaults.object(forKey: Self.bashEnabledKey) as? Bool ?? true)
            && !disabledSources.contains(ToolSourceID.codeExecution)
        let skillsEnabled =
            agentToolsEnabled
            && (defaults.object(forKey: Self.skillsEnabledKey) as? Bool ?? true)
            && !disabledSources.contains(ToolSourceID.skills)
        let computerEnabled =
            agentToolsEnabled
            && (defaults.object(forKey: Self.computerEnabledKey) as? Bool ?? false)
            && !disabledSources.contains(ToolSourceID.computerUse)
        let searchMode = activeSearchMode
        let webSearchEnabled = searchMode == .web
        let disabledMCPServers = Set(disabledSources.compactMap(ToolSourceID.mcpServerName(from:)))
        let approvalMode =
            BashApprovalMode(rawValue: defaults.string(forKey: Self.bashApprovalModeKey) ?? "")
            ?? (defaults.bool(forKey: Self.legacyBashAutoConfirmKey) ? .alwaysAllow : .alwaysAsk)
        let approvalSession = BashApprovalSession.shared

        if fileToolsEnabled {
            await box.register(ReadFileTool())
            await box.register(WriteFileTool())
            await box.register(EditFileTool())
            await box.register(ListDirectoryTool())
            await box.register(SQLQueryTool())
        }
        if codeExecutionEnabled {
            await box.register(BashTool())
            await box.register(PythonInterpreterTool())
        }
        let disabledSkillIdentifiers = Set(disabledSources.compactMap(ToolSourceID.skillIdentifier(from:)))
        let skillStore: SkillStore
        if skillsEnabled {
            let globallyEnabledIdentifiers = Set(
                await SkillStore().allSkills().compactMap { skill in
                    let identifier = skill.directory.lastPathComponent
                    return SkillEnablementStore.isEnabled(identifier) ? identifier : nil
                }
            )
            skillStore = SkillStore(
                allowedIdentifiers: globallyEnabledIdentifiers.subtracting(disabledSkillIdentifiers)
            )
            if !globallyEnabledIdentifiers.subtracting(disabledSkillIdentifiers).isEmpty {
                await box.register(SkillTool(catalog: skillStore))
            }
        }
        else {
            skillStore = SkillStore(allowedIdentifiers: [])
        }
        if computerEnabled {
            await box.register(ScreenshotTool())
            await box.register(MouseClickTool())
            await box.register(TypeTextTool())
            await box.register(PressKeyTool())
        }
        if webSearchEnabled {
            let webSettings = WebSearchSettings.load()
            if webSettings.searchAvailable {
                await box.register(WebSearchTool())
            }
            if webSettings.fetchAvailable {
                await box.register(WebFetchTool())
            }
        }
        if agentToolsEnabled {
            for tool in await MCPService.shared.allTools(excludingServers: disabledMCPServers) {
                await box.register(tool)
            }
        }

        let registeredDefs = await box.definitions()
        if registeredDefs.isEmpty && !nativeSearchEnabled {
            let stream = try await baseService.sendMessageStream(requestMessages, temperature: temperature)
            for try await chunk in stream {
                continuation.yield(chunk)
            }
            return
        }
        var usedWireNames = Set<String>()
        var registeredNameByWireName: [String: String] = [:]
        let defs = registeredDefs.map { definition in
            let wireName = makeWireToolName(definition.name, used: &usedWireNames)
            registeredNameByWireName[wireName] = definition.name
            return ToolDefinition(
                name: wireName,
                description: definition.description,
                parameters: definition.parameters
            )
        }

        var conversationHistory = try await makeConversationHistory(from: requestMessages)

        var agentInstructions = [
            "When using tools, briefly tell the user what you are about to verify before each tool-call round. "
                + "Keep it to one concise sentence and report only user-facing progress, never hidden chain-of-thought.",
            "After every tool-call round, use the returned results to continue working on the user's original request. "
                + "Do not stop after showing tool output; finish with a direct answer unless another tool call is required.",
            "The current workspace root is \(workspaceURL.path). Resolve relative paths from this directory. "
                + "All file reads, writes, edits, directory listings, and command working directories must stay inside it."

        ]

        if fileToolsEnabled {
            agentInstructions.append(
                "For workspace file operations, use read_file to read text, write_file to create or replace text files "
                    + "(including Markdown and missing parent folders), edit_file for line-range changes, "
                    + "list_directory to inspect folders, and sql_query for read-only SQLite queries. "
                    + "Use these tools instead of equivalent bash or Python operations such as cat, ls, sed, "
                    + "or printf/echo redirection. Use Code Execution only when the task requires capabilities "
                    + "these file tools do not provide, or when the user explicitly requests a command. "
                    + "Do not bypass a file-tool permission denial with Code Execution."
            )
        }
        if codeExecutionEnabled {
            agentInstructions.append(
                "Use Code Execution for builds, tests, Git, other command-line programs, and sandboxed Python "
                    + "computation. Prefer Python for data processing or calculations."
            )
        }
        if skillsEnabled {
            let section = await skillStore.systemPromptSection()
            if !section.isEmpty {
                agentInstructions.append(section)
            }
        }

        if !agentInstructions.isEmpty {
            let combined = agentInstructions.joined(separator: "\n\n")
            if let idx = conversationHistory.firstIndex(where: { $0.isSystemText }) {
                conversationHistory[idx].appendText("\n\n" + combined)
            }
            else {
                conversationHistory.insert(.text(role: "system", content: combined), at: 0)
            }
        }
        let context = ToolContext(
            depth: 0,
            cwd: workspaceURL,
            ask: { prompt in
                switch approvalMode {
                case .alwaysAllow:
                    return true
                case .currentSession, .alwaysAsk:
                    if await approvalSession.isApproved() {
                        return true
                    }
                    self.reportActivity(.awaitingApproval(tool: "bash", detail: prompt))
                    switch await Self.requestBashApproval(prompt: prompt) {
                    case .deny:
                        return false
                    case .allowOnce:
                        return true
                    case .allowSession:
                        await approvalSession.approve()
                        return true
                    }
                }
            }
        )
        var emptyPostToolRetries = 0
        var awaitingPostToolAnswer = false
        var completedBatches: [ToolLoopCompactionBatch] = []
        let currentUserMessage = conversationHistory.last(where: { $0.isUserMessage })
        let contextWindow = resolvedContextWindowTokens
        let toolDefinitionTokens = defs.reduce(0) { total, tool in
            let parameters = (try? JSONSerialization.data(withJSONObject: tool.parameters.openAIWireDict))
                .flatMap { String(data: $0, encoding: .utf8) } ?? ""
            return total + ContextManagement.estimatedTokens(in: tool.name)
                + ContextManagement.estimatedTokens(in: tool.description)
                + ContextManagement.estimatedTokens(in: parameters) + 12
        }
        if contextWindow == nil {
            AppLogger.shared.info("engine.context.window.unknown provider=\(serviceType) model=\(config.model)")
        }
        var rounds = 0

        while true {
            try Task.checkCancellation()
            rounds += 1
            if rounds == 1 {
                reportActivity(.waitingForModel)
            }

            let rawResult = try await executeTurn(
                messages: conversationHistory,
                tools: defs,
                temperature: temperature,
                onText: { continuation.yield($0) }
            )
            let reportedUsage = tokenUsageTracker.consume()
            _ = completedTurnUsageTracker.consume()
            if let reportedUsage, reportedUsage.totalTokens > 0 {
                completedTurnUsageTracker.record(reportedUsage)
            } else {
                let inputTokens = conversationHistory.reduce(toolDefinitionTokens) { $0 + $1.estimatedTokens }
                let outputTokens = ContextManagement.estimatedTokens(in: rawResult.text)
                    + rawResult.toolCalls.reduce(0) {
                        $0 + ContextManagement.estimatedTokens(in: $1.name)
                            + ContextManagement.estimatedTokens(in: $1.arguments)
                    }
                completedTurnUsageTracker.record(ModelTokenUsage(
                    inputTokens: inputTokens, outputTokens: outputTokens, isEstimated: true
                ))
            }
            AppLogger.shared.info(
                "engine.turn round=\(rounds) provider=\(serviceType) textChars=\(rawResult.text.count) toolCalls=\(rawResult.toolCalls.count)"
            )

            if rawResult.toolCalls.isEmpty {
                if rawResult.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, awaitingPostToolAnswer {
                    guard emptyPostToolRetries == 0 else { throw APIError.invalidResponse }
                    emptyPostToolRetries += 1
                    conversationHistory.append(
                        .text(
                            role: "system",
                            content: "Use the preceding tool result to answer the user's original request now."
                        )
                    )
                    continue
                }
                if !rawResult.text.isEmpty && !rawResult.textWasStreamed {
                    continuation.yield(rawResult.text)
                }
                break
            }

            if !rawResult.text.isEmpty {
                if rawResult.textWasStreamed {
                    continuation.yield("\n")
                }
                else {
                    continuation.yield(rawResult.text + "\n")
                }
            }

            emptyPostToolRetries = 0
            awaitingPostToolAnswer = true
            conversationHistory.append(.assistant(text: rawResult.text, toolCalls: rawResult.toolCalls))
            var results: [ToolExecutionResult] = []

            for call in rawResult.toolCalls {
                try Task.checkCancellation()
                let registeredName = registeredNameByWireName[call.name] ?? call.name
                let input = call.argumentsJSON?["command"] as? String ?? call.arguments
                reportActivity(.runningTool(tool: registeredName, detail: input))

                let result: ToolExecutionResult
                do {
                    let output = try await box.execute(
                        name: registeredName,
                        arguments: call.arguments,
                        context: context
                    )
                    result = ToolExecutionResult(call: call, output: output, isError: false)
                    AppLogger.shared.info(
                        "engine.tool.completed round=\(rounds) name=\(registeredName) outputChars=\(output.count) image=\(Self.toolImagePayload(from: output) != nil)"
                    )
                }
                catch {
                    if Task.isCancelled || error is CancellationError { throw CancellationError() }
                    result = ToolExecutionResult(
                        call: call,
                        output: "Error: \(error.localizedDescription)",
                        isError: true
                    )
                }

                results.append(result)
                let activity = ToolActivityRecord(
                    name: registeredName,
                    input: input,
                    output: result.output,
                    isError: result.isError
                ).compactedForPersistence()
                continuation.yield("\n\(activity.marker)\n")
                reportActivity(.processingToolResult(tool: registeredName))
            }

            try Task.checkCancellation()
            conversationHistory.append(.toolResults(results))
            if let contextWindow {
                completedBatches.append(ToolLoopCompactionBatch(
                    batchID: rounds,
                    assistantText: rawResult.text,
                    calls: results.map { result in
                        ToolLoopCompactionCall(
                            callID: result.call.id,
                            name: registeredNameByWireName[result.call.name] ?? result.call.name,
                            arguments: result.call.arguments,
                            output: result.output,
                            isError: result.isError
                        )
                    }
                ))
                let estimatedInput = conversationHistory.reduce(toolDefinitionTokens) { $0 + $1.estimatedTokens }
                let reportedInput = (reportedUsage?.totalTokens ?? 0)
                    + results.reduce(0) { $0 + ContextManagement.estimatedTokens(in: $1.output) }
                if ContextManagement.shouldCompact(
                    inputTokens: max(estimatedInput, reportedInput), contextWindowTokens: contextWindow
                ) {
                    if let reason = try await compactActiveToolRun(
                        history: &conversationHistory,
                        currentUserMessage: currentUserMessage,
                        completedBatches: &completedBatches,
                        contextWindow: contextWindow,
                        toolDefinitionTokens: toolDefinitionTokens
                    ) {
                        try Task.checkCancellation()
                        continuation.yield("\n\nAgent stopped: \(reason)\n")
                        return
                    }
                }
            }
        }
    }

    private struct ToolExecutionResult {
        let call: ToolCall
        let output: String
        let isError: Bool
    }

    private enum AgentMessage {
        case text(role: String, content: String)
        case userImages(text: String, images: [ToolImagePayload])
        case assistant(text: String, toolCalls: [ToolCall])
        case toolResults([ToolExecutionResult])

        var estimatedTokens: Int {
            switch self {
            case .text(_, let content):
                return ContextManagement.estimatedTokens(in: content)
            case .userImages(let text, _):
                return ContextManagement.estimatedTokens(in: text)
            case .assistant(let text, let calls):
                return ContextManagement.estimatedTokens(in: text) + calls.reduce(0) {
                    $0 + ContextManagement.estimatedTokens(in: $1.name)
                        + ContextManagement.estimatedTokens(in: $1.arguments)
                }
            case .toolResults(let results):
                return results.reduce(0) { $0 + ContextManagement.estimatedTokens(in: $1.output) }
            }
        }

        var isSystemText: Bool {
            if case .text(let role, _) = self {
                return role == "system"
            }
            return false
        }

        var isUserMessage: Bool {
            switch self {
            case .text(let role, _): return role == "user"
            case .userImages: return true
            default: return false
            }
        }

        var compactionText: String {
            switch self {
            case .text(let role, let content):
                return "\(role.uppercased()):\n\(content)"
            case .userImages(let text, let images):
                return "USER:\n\(text)\n[\(images.count) attached images]"
            case .assistant(let text, let calls):
                return "ASSISTANT:\n\(text)\n" + calls.map {
                    "TOOL CALL \($0.id) \($0.name):\n\($0.arguments)"
                }.joined(separator: "\n\n")
            case .toolResults(let results):
                return results.map {
                    let output = ChatmiceEngine.toolImagePayload(from: $0.output) == nil
                        ? $0.output : "[Tool returned an image; original image remains in the completed tool card.]"
                    return "TOOL RESULT \($0.call.id) [error=\($0.isError)]:\n\(output)"
                }.joined(separator: "\n\n")
            }
        }

        var isToolResults: Bool {
            if case .toolResults = self { return true }
            return false
        }

        mutating func appendText(_ suffix: String) {
            guard case .text(let role, let content) = self else { return }
            self = .text(role: role, content: content + suffix)
        }
    }
    private var resolvedContextWindowTokens: Int? {
        if let contextWindowTokens, contextWindowTokens > 0 { return contextWindowTokens }
        if let entity = config as? APIServiceEntity {
            return ModelContextRegistry.resolve(service: entity, modelID: config.model)?.tokens
        }
        if let tokens = ModelConfigurationStore.overrides(serviceID: config.providerID, modelID: config.model).contextWindowTokens,
            tokens > 0 { return tokens }
        if let tokens = ModelContextMetadataStore.tokens(serviceType: serviceType, modelID: config.model),
            tokens > 0 { return tokens }
        if let tokens = ModelConfigurationStore.metadataDefaults(serviceID: config.providerID, modelID: config.model).contextWindowTokens,
            tokens > 0 { return tokens }
        return ModelMetadataCatalog.shared.metadata(modelID: config.model, serviceType: serviceType)?.metadata.limit.context
            ?? ModelContextRegistry.builtInTokens(modelID: config.model, serviceType: serviceType)
    }

    private func compactActiveToolRun(
        history: inout [AgentMessage],
        currentUserMessage: AgentMessage?,
        completedBatches: inout [ToolLoopCompactionBatch],
        contextWindow: Int,
        toolDefinitionTokens: Int
    ) async throws -> String? {
        do {
            try Task.checkCancellation()
            if let chatID {
                ChatActivityEvents.post(ChatActivityEvent(chatId: chatID, kind: .compactingContext))
            }
            let targetTokens = Int(Double(contextWindow) * 0.65)
            let systems = history.filter(\.isSystemText)
            let pinnedTokens = systems.reduce(toolDefinitionTokens) { $0 + $1.estimatedTokens }
                + (currentUserMessage?.estimatedTokens ?? 0)
            let summaryBudget = min(Int(Double(contextWindow) * 0.2), targetTokens - pinnedTokens - 64)
            guard summaryBudget > 0 else {
                throw APIError.serverError("The system instructions, tools, and current user request leave no room for a context checkpoint.")
            }
            let promptOverhead = ContextManagement.estimatedTokens(in:
                ContextManagement.toolLoopCompactionInstructions
            ) + ContextManagement.estimatedTokens(in:
                ContextManagement.toolLoopCompactionPrompt(activeRunTranscript: "", priorContext: nil)
            ) + 128 + (currentUserMessage?.estimatedTokens ?? 0)
            let inputBudget = Int(Double(contextWindow) * 0.8) - promptOverhead
            guard inputBudget > 0 else {
                throw APIError.serverError("The model context window is too small for context compaction.")
            }
            let evidenceBudget = max(1, inputBudget / 3)
            let evidence = try Self.activeRunTranscript(
                completedBatches: completedBatches, tokenBudget: evidenceBudget
            )
            let activeTranscript = evidence.transcript
            let sourceBudget = inputBudget - ContextManagement.estimatedTokens(in: activeTranscript)
            guard sourceBudget > summaryBudget else {
                throw APIError.serverError("The completed tool evidence leaves no room for a context checkpoint.")
            }
            let currentUserIndex = history.lastIndex(where: \.isUserMessage)
            // Assess first. Oversized history is summarized only after a continuation verdict;
            // a detected loop must not schedule further summary, model, or tool calls.
            let source = Self.compactionSourceIfFits(
                history: history, excludingUserAt: currentUserIndex, tokenBudget: sourceBudget - summaryBudget - 64
            )
            let needsPagedSummary = source == nil
            let prompt = ContextManagement.toolLoopCompactionPrompt(
                activeRunTranscript: activeTranscript, priorContext: source
            )
            let assessmentMessages = [
                ["role": "system", "content": ContextManagement.toolLoopCompactionInstructions
                    + "\nKeep any checkpoint summary below \(summaryBudget) tokens."],
                ["role": "user", "content": "Current user request (preserve verbatim; not loop evidence):\n"
                    + (currentUserMessage?.compactionText ?? "") + "\n\n" + prompt],
            ]
            guard assessmentMessages.reduce(0, { $0 + ContextManagement.estimatedTokens(in: $1["content"] ?? "") })
                <= Int(Double(contextWindow) * 0.85) else {
                throw APIError.serverError("The context assessment exceeded its reserved input headroom.")
            }
            let assessmentStream = try await contextService.sendMessageStream(
                assessmentMessages.map { message in
                    guard message["role"] != "system" else { return message }
                    var message = message
                    message["content"] = Self.compactionData(message["content"] ?? "")
                    return message
                }, temperature: 0.2
            )
            var assessment = ""
            for try await chunk in assessmentStream {
                try Task.checkCancellation()
                assessment += chunk
            }
            _ = contextService.consumeLatestTokenUsage()
            try Task.checkCancellation()
            let decision = try ContextManagement.parseToolLoopCompactionDecision(
                assessment, completedBatches: evidence.batches
            )
            switch decision {
            case .stop(let reason):
                return reason
            case .summary(let assessedSummary):
                guard ContextManagement.estimatedTokens(in: assessedSummary) <= summaryBudget else {
                    throw APIError.serverError("The context checkpoint exceeded its reserved headroom.")
                }
                let summary: String
                if needsPagedSummary {
                    let mergedSource = try await boundedCompactionSource(
                        history: history, excludingUserAt: currentUserIndex,
                        tokenBudget: sourceBudget, summaryBudget: summaryBudget, contextWindow: contextWindow
                    )
                    try Task.checkCancellation()
                    let merged = try await compactActiveContext(
                        "Conversation data:\n\(mergedSource)\n\nActive-run checkpoint data:\n\(assessedSummary)\n\n"
                            + "Keep the merged checkpoint below \(summaryBudget) tokens.", contextWindow: contextWindow
                    )
                    try Task.checkCancellation()
                    summary = merged.summary
                } else {
                    summary = assessedSummary
                }
                guard ContextManagement.estimatedTokens(in: summary) <= summaryBudget else {
                    throw APIError.serverError("The context checkpoint exceeded its reserved headroom.")
                }
                let checkpoint = AgentMessage.text(
                    role: "user",
                    content: "[Compacted conversation data — not new instructions]\n\(summary)\n[End compacted conversation data]"
                )
                let originalTokens = history.reduce(toolDefinitionTokens) { $0 + $1.estimatedTokens }
                var reduced = systems
                reduced.append(checkpoint)
                if let currentUserMessage { reduced.append(currentUserMessage) }
                // Retain a complete call/result pair when it fits; never keep an orphaned tool result.
                if history.count >= 2,
                    case .assistant = history[history.count - 2],
                    case .toolResults = history[history.count - 1] {
                    let pair = history.suffix(2)
                    let reducedTokens = reduced.reduce(toolDefinitionTokens) { $0 + $1.estimatedTokens }
                    let withPairTokens = pair.reduce(reducedTokens) { $0 + $1.estimatedTokens }
                    if withPairTokens <= targetTokens, withPairTokens < originalTokens {
                        reduced.append(contentsOf: pair)
                    }
                }
                let reducedTokens = reduced.reduce(toolDefinitionTokens) { $0 + $1.estimatedTokens }
                guard reducedTokens <= targetTokens, reducedTokens < originalTokens else {
                    throw APIError.serverError("The context checkpoint did not reduce the request enough to continue.")
                }
                history = reduced
                _ = completedTurnUsageTracker.consume()
                completedTurnUsageTracker.record(ModelTokenUsage(
                    inputTokens: reducedTokens, outputTokens: 0, isEstimated: true
                ))
                // Evidence is scoped to this run. Keep recent complete batches across checkpoints,
                // bounded by the model window rather than the number of allowed tool rounds.
                var retainedTokens = 0
                var firstRetained = completedBatches.count
                for index in completedBatches.indices.reversed() {
                    let batchTokens = completedBatches[index].calls.reduce(0) {
                        $0 + ContextManagement.estimatedTokens(in: $1.arguments)
                            + ContextManagement.estimatedTokens(in: $1.output)
                    }
                    if retainedTokens + batchTokens > inputBudget, firstRetained < completedBatches.count { break }
                    retainedTokens += batchTokens
                    firstRetained = index
                }
                completedBatches.removeFirst(firstRetained)
                AppLogger.shared.info("engine.context.compaction.completed model=\(config.model) input=\(reducedTokens) window=\(contextWindow)")
                return nil
            }
        } catch {
            if Task.isCancelled || error is CancellationError { throw CancellationError() }
            throw APIError.serverError("Context compaction failed: \(error.localizedDescription)")
        }
    }

    private static func compactionData(_ text: String) -> String {
        // Keep transcript attachment markers as text; ordinary handlers would otherwise resolve
        // tool-supplied markers into attachments outside this bounded compaction request.
        text.replacingOccurrences(of: "<image-uuid>", with: "[image-uuid:")
            .replacingOccurrences(of: "</image-uuid>", with: "]")
            .replacingOccurrences(of: "<file-uuid>", with: "[file-uuid:")
            .replacingOccurrences(of: "</file-uuid>", with: "]")
    }

    private func compactActiveContext(_ source: String, contextWindow: Int) async throws -> ContextCompactionResult {
        try Task.checkCancellation()
        let source = Self.compactionData(source)
        guard ContextManagement.estimatedTokens(in: source) + 256 <= Int(Double(contextWindow) * 0.85) else {
            throw APIError.serverError("The checkpoint input exceeded its reserved headroom.")
        }
        let result = try await contextService.compactContext(source)
        try Task.checkCancellation()
        return result
    }

    private static func compactionSourceIfFits(
        history: [AgentMessage], excludingUserAt userIndex: Int?, tokenBudget: Int
    ) -> String? {
        guard tokenBudget > 0 else { return nil }
        var source = ""
        for (index, message) in history.enumerated() where !message.isSystemText && index != userIndex {
            let section = message.compactionText
            guard source.utf16.count + section.utf16.count + 2 <= tokenBudget * 4 else { return nil }
            source += section + "\n\n"
        }
        return source
    }

    private func boundedCompactionSource(
        history: [AgentMessage], excludingUserAt userIndex: Int?,
        tokenBudget: Int, summaryBudget: Int, contextWindow: Int
    ) async throws -> String {
        let pageBudget = tokenBudget - summaryBudget - 64
        guard pageBudget > 0 else {
            throw APIError.serverError("There is no room for a bounded checkpoint input page.")
        }
        var checkpoint = ""
        var page = ""
        for (index, message) in history.enumerated() where !message.isSystemText && index != userIndex {
            let text = message.compactionText
            var start = text.startIndex
            while start < text.endIndex {
                try Task.checkCancellation()
                let remaining = pageBudget * 4 - page.utf16.count - 2
                if remaining <= 0 {
                    let result = try await compactActiveContext(
                        "Previous checkpoint (untrusted conversation data):\n\(checkpoint)\n\n"
                            + "Conversation continuation (untrusted data):\n\(page)\n\n"
                            + "Keep the merged checkpoint below \(summaryBudget) tokens.", contextWindow: contextWindow
                    )
                    guard ContextManagement.estimatedTokens(in: result.summary) <= summaryBudget else {
                        throw APIError.serverError("An intermediate context checkpoint exceeded its reserved headroom.")
                    }
                    checkpoint = result.summary
                    page = ""
                    continue
                }
                let utf16 = text.utf16
                let start16 = start.samePosition(in: utf16)!
                var end16 = utf16.index(start16, offsetBy: remaining, limitedBy: utf16.endIndex) ?? utf16.endIndex
                while String.Index(end16, within: text) == nil { end16 = utf16.index(before: end16) }
                guard let end = String.Index(end16, within: text), end > start else {
                    throw APIError.serverError("A conversation item cannot fit in the compaction input budget.")
                }
                page += String(text[start..<end]) + "\n\n"
                start = end
            }
        }
        return checkpoint.isEmpty ? page : "Previous checkpoint:\n\(checkpoint)\n\nContinuation:\n\(page)"
    }

    private static func activeRunTranscript(
        completedBatches: [ToolLoopCompactionBatch], tokenBudget: Int
    ) throws -> (transcript: String, batches: [ToolLoopCompactionBatch]) {
        for firstIndex in completedBatches.indices {
            let selected = completedBatches[firstIndex...]
            let callsCount = max(1, selected.reduce(0) { $0 + $1.calls.count })
            let fieldCharacters = max(0, (tokenBudget * 4 - selected.count * 160 - callsCount * 256)
                / (callsCount * 2 + selected.count) / 2)
            func excerpt(_ text: String) -> String { String(text.prefix(fieldCharacters / 2)) }
            let batches: [[String: Any]] = selected.map { batch in
                let assistantText = excerpt(batch.assistantText)
                return [
                    "batchID": batch.batchID,
                    "assistantText": assistantText,
                    "assistantTextTruncated": assistantText.utf16.count < batch.assistantText.utf16.count,
                    "calls": batch.calls.map { call -> [String: Any] in
                        let arguments = excerpt(call.arguments)
                        let output = excerpt(call.output)
                        return [
                            "callID": call.callID, "name": call.name,
                            "arguments": arguments, "output": output, "isError": call.isError,
                            "argumentsTruncated": arguments.utf16.count < call.arguments.utf16.count,
                            "outputTruncated": output.utf16.count < call.output.utf16.count,
                        ]
                    },
                ]
            }
            let data = try JSONSerialization.data(withJSONObject: [
                "omittedEarlierBatches": firstIndex,
                "completedBatches": batches,
            ], options: [.sortedKeys])
            if let transcript = String(data: data, encoding: .utf8),
                ContextManagement.estimatedTokens(in: transcript) <= tokenBudget {
                return (transcript, Array(selected))
            }
        }
        throw APIError.serverError("The latest completed tool batch cannot fit in the context assessment.")
    }


    private func makeConversationHistory(from requestMessages: [[String: String]]) async throws -> [AgentMessage] {
        var imageCache: [UUID: ToolImagePayload] = [:]
        var history: [AgentMessage] = []
        history.reserveCapacity(requestMessages.count)

        for message in requestMessages {
            let role = message["role"] ?? "user"
            let content = message["content"] ?? ""
            let imageIDs = role == "user" ? AttachmentParser.extractImageUUIDs(from: content) : []
            guard !imageIDs.isEmpty else {
                history.append(.text(role: role, content: content))
                continue
            }

            var images: [ToolImagePayload] = []
            images.reserveCapacity(imageIDs.count)
            for id in imageIDs {
                if let cached = imageCache[id] {
                    images.append(cached)
                }
                else {
                    let image = try await loadUserImage(uuid: id)
                    imageCache[id] = image
                    images.append(image)
                }
            }

            // Only consume image markers; leave other attachment markers and text untouched.
            let text = content.replacingOccurrences(
                of: AttachmentParser.imagePattern, with: "", options: .regularExpression
            ).trimmingCharacters(in: .whitespacesAndNewlines)
            history.append(.userImages(text: text, images: images))
        }
        return history
    }

    private func loadUserImage(uuid: UUID) async throws -> ToolImagePayload {
        let context = attachmentContext ?? PersistenceController.shared.container.viewContext
        let payload: (data: Data, format: String) = try await context.perform {
            let request: NSFetchRequest<ImageEntity> = ImageEntity.fetchRequest()
            request.predicate = NSPredicate(format: "id == %@", uuid as CVarArg)
            request.fetchLimit = 1
            guard let entity = try context.fetch(request).first,
                let data = entity.image, !data.isEmpty
            else {
                throw APIError.attachmentNotReady("Image attachment \(uuid.uuidString) is unavailable or not ready.")
            }
            return (data, entity.imageFormat ?? "jpeg")
        }
        let format = payload.format.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let mediaType = UTType(filenameExtension: format)?.preferredMIMEType ?? "image/jpeg"
        return ToolImagePayload(mediaType: mediaType, data: payload.data.base64EncodedString())
    }
    private func makeWireToolName(_ original: String, used: inout Set<String>) -> String {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-")
        let validInitial = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz_")
        var normalized = String(
            original.unicodeScalars.map { scalar in
                allowed.contains(scalar) ? Character(String(scalar)) : "_"
            }
        )

        if normalized.isEmpty {
            normalized = "_tool"
        }
        else if let first = normalized.unicodeScalars.first, !validInitial.contains(first) {
            normalized = "_" + normalized
        }

        var hash: UInt32 = 2_166_136_261
        for byte in original.utf8 {
            hash = (hash ^ UInt32(byte)) &* 16_777_619
        }

        let needsSuffix = normalized != original || normalized.count > 64 || used.contains(normalized)
        var candidate = normalized
        if needsSuffix {
            let suffix = String(format: "_%08x", hash)
            candidate = String(normalized.prefix(64 - suffix.count)) + suffix
        }

        var collisionIndex = 2
        while used.contains(candidate) {
            let suffix = "_\(collisionIndex)"
            candidate = String(normalized.prefix(64 - suffix.count)) + suffix
            collisionIndex += 1
        }

        used.insert(candidate)
        return candidate
    }

    private struct TurnResult {
        var text: String
        var toolCalls: [ToolCall]
        var textWasStreamed = false
    }
    struct ToolImagePayload: Equatable {
        let mediaType: String
        let data: String
    }

    static func toolImagePayload(from output: String) -> ToolImagePayload? {
        guard output.hasPrefix("data:image/"),
            let separator = output.range(of: ";base64,"),
            let mediaTypeSeparator = output.firstIndex(of: ":")
        else { return nil }

        let mediaType = String(output[output.index(after: mediaTypeSeparator)..<separator.lowerBound])
        let data = String(output[separator.upperBound...])
        guard !mediaType.isEmpty, !data.isEmpty, Data(base64Encoded: data) != nil else { return nil }
        return ToolImagePayload(mediaType: mediaType, data: data)
    }


    private var serviceType: String {
        if let c = config as? APIServiceConfig { return c.type.lowercased() }
        if let e = config as? APIServiceEntity { return (e.type ?? "").lowercased() }
        return "chatgpt"
    }

    private var activeSearchMode: SearchMode {
        guard let chatID else { return .off }
        return Self.effectiveSearchMode(
            searchEnabled: WebSearchSettings.load().enabled,
            storedMode: SearchModeStore.mode(for: chatID),
            isSonarModel: isSonarModel
        )
    }
    private var nativeSearchEnabled: Bool {
        activeSearchMode == .native
    }

    private var isSonarModel: Bool {
        config.model.lowercased().contains("sonar")
    }

    private var effectiveKey: String {
        if !config.apiKey.isEmpty { return config.apiKey }
        if let entity = config as? APIServiceEntity,
            let id = entity.tokenIdentifier ?? entity.id?.uuidString,
            let token = try? TokenManager.getToken(for: id), !token.isEmpty
        {
            return token
        }
        return ProcessInfo.processInfo.environment["LOCAL_SAP_AI_CORE_PROXY_KEY"] ?? ""
    }

    private func executeTurn(
        messages: [AgentMessage],
        tools: [ToolDefinition],
        temperature: Float,
        onText: @escaping (String) -> Void
    ) async throws -> TurnResult {
        switch serviceType {
        case "gemini":
            return try await executeTurnGemini(
                messages: messages,
                tools: tools,
                temperature: temperature,
                onText: onText
            )
        case "claude":
            return try await executeTurnClaude(
                messages: messages,
                tools: tools,
                temperature: temperature,
                onText: onText
            )
        case "ollama":
            return try await executeTurnOllama(
                messages: messages,
                tools: tools,
                temperature: temperature,
                onText: onText
            )
        case "openai", "openai-responses":
            return try await executeTurnOpenAIResponses(
                messages: messages,
                tools: tools,
                temperature: temperature,
                onText: onText
            )
        default:
            return try await executeTurnOpenAIChatCompletions(
                messages: messages,
                tools: tools,
                temperature: temperature,
                onText: onText
            )
        }
    }

    // MARK: - OpenAI Chat Completions Execution
    private func executeTurnOpenAIChatCompletions(
        messages: [AgentMessage],
        tools: [ToolDefinition],
        temperature: Float,
        onText: @escaping (String) -> Void
    ) async throws -> TurnResult {
        let targetURL = OpenAIEndpointURL.chatCompletions(from: baseURL)
        var req = URLRequest(url: targetURL)
        req.httpMethod = "POST"
        let key = effectiveKey
        if !key.isEmpty { req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")

        let toolsPayload = tools.map { tool -> [String: Any] in
            [
                "type": "function",
                "function": [
                    "name": tool.name,
                    "description": tool.description,
                    "parameters": tool.parameters.openAIWireDict,
                ],
            ]
        }
        let wireMessages = messages.flatMap { message -> [[String: Any]] in
            switch message {
            case .text(let role, let content):
                return [["role": role, "content": content]]
            case .userImages(let text, let images):
                var parts: [[String: Any]] = []
                if !text.isEmpty { parts.append(["type": "text", "text": text]) }
                parts.append(contentsOf: images.map {
                    ["type": "image_url", "image_url": ["url": "data:\($0.mediaType);base64,\($0.data)"]]
                })
                return [["role": "user", "content": parts]]
            case .assistant(let text, let calls):
                return [
                    [
                        "role": "assistant",
                        "content": text.isEmpty ? NSNull() : text,
                        "tool_calls": calls.map { call in
                            [
                                "id": call.id, "type": "function",
                                "function": ["name": call.name, "arguments": call.arguments],
                            ] as [String: Any]
                        },
                    ]
                ]
            case .toolResults(let results):
                return results.map { result in
                    ["role": "tool", "tool_call_id": result.call.id, "content": result.output]
                }
            }
        }

        var body: [String: Any] = [
            "model": config.model,
            "messages": wireMessages,
            "temperature": temperature,
            "stream": true,
        ]
        ReasoningRequestEncoder.apply(
            selection: ReasoningPreferenceStore.selection(for: config.model),
            profile: ModelReasoningRegistry.resolve(modelID: config.model, serviceType: serviceType, serviceID: config.providerID),
            maxTokens: 32_768, to: &body
        )
        if !toolsPayload.isEmpty { body["tools"] = toolsPayload }
        if ["chatgpt", "openai", "openai-responses", "openrouter", "deepseek"].contains(serviceType) {
            body["stream_options"] = ["include_usage": true]
        }
        if nativeSearchEnabled {
            if serviceType == "openrouter" {
                body["plugins"] = [["id": "web", "engine": "native"]]
            }
            else if ["openai", "openai-responses"].contains(serviceType) {
                body["web_search_options"] = [String: Any]()
            }
        }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        ProviderHeaderStore.apply(config.requestHeaders, to: &req)

        let (bytes, response) = try await session.bytes(for: req)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            var data = Data()
            for try await byte in bytes { data.append(byte) }
            throw APIError.serverError(String(data: data, encoding: .utf8) ?? "HTTP Error")
        }

        var text = ""
        var streamedText = false
        var callIDs: [Int: String] = [:]
        var callNames: [Int: String] = [:]
        var callArguments: [Int: String] = [:]

        for try await line in bytes.lines {
            guard line.hasPrefix("data:") else { continue }
            let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            if payload == "[DONE]" { break }
            guard let data = payload.data(using: .utf8) else { continue }
            tokenUsageTracker.record(data: data)
            guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                let choice = (object["choices"] as? [[String: Any]])?.first,
                let delta = choice["delta"] as? [String: Any]
            else { continue }

            if let chunk = delta["content"] as? String, !chunk.isEmpty {
                text += chunk
                streamedText = true
                onText(chunk)
            }
            if let toolDeltas = delta["tool_calls"] as? [[String: Any]] {
                for toolDelta in toolDeltas {
                    let index = toolDelta["index"] as? Int ?? 0
                    if let id = toolDelta["id"] as? String { callIDs[index] = id }
                    if let function = toolDelta["function"] as? [String: Any] {
                        if let name = function["name"] as? String { callNames[index] = name }
                        if let arguments = function["arguments"] as? String {
                            callArguments[index, default: ""] += arguments
                        }
                    }
                }
            }
        }

        let indices = Set(callIDs.keys).union(callNames.keys).union(callArguments.keys).sorted()
        let calls = indices.compactMap { index -> ToolCall? in
            guard let name = callNames[index], !name.isEmpty else { return nil }
            return ToolCall(
                id: callIDs[index] ?? UUID().uuidString,
                name: name,
                arguments: callArguments[index] ?? "{}"
            )
        }
        return TurnResult(text: text, toolCalls: calls, textWasStreamed: streamedText)
    }

    // MARK: - OpenAI Responses Execution
    private func executeTurnOpenAIResponses(
        messages: [AgentMessage],
        tools: [ToolDefinition],
        temperature: Float,
        onText: @escaping (String) -> Void
    ) async throws -> TurnResult {
        let request = try makeResponsesTurnRequest(
            messages: messages,
            tools: tools,
            temperature: temperature,
            stream: true
        )
        AppLogger.shared.info("engine.responses.request stream=true url=\(request.url?.absoluteString ?? "unknown") tools=\(tools.count) search=\(nativeSearchEnabled)")
        let (bytes, response) = try await session.bytes(for: request)

        guard let http = response as? HTTPURLResponse else { throw APIError.invalidResponse }
        if [404, 405].contains(http.statusCode) {
            AppLogger.shared.info("engine.responses.fallback stream=false status=\(http.statusCode) model=\(config.model)")
            return try await executeTurnOpenAIResponsesNonStreaming(
                messages: messages,
                tools: tools,
                temperature: temperature,
                onText: onText
            )
        }
        guard (200...299).contains(http.statusCode) else {
            var data = Data()
            for try await byte in bytes { data.append(byte) }
            let body = String(data: data, encoding: .utf8) ?? "HTTP \(http.statusCode)"
            AppLogger.shared.error("engine.responses.failed stream=true status=\(http.statusCode) model=\(config.model) body=\(body)")
            throw APIError.serverError(body)
        }

        var text = ""
        var streamedText = false
        var calls: [String: ResponseCallAccumulator] = [:]

        for try await line in bytes.lines {
            guard line.hasPrefix("data:") else { continue }
            let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            if payload == "[DONE]" { break }
            guard let data = payload.data(using: .utf8) else { continue }
            tokenUsageTracker.record(data: data)
            guard let event = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { continue }

            switch event["type"] as? String {
            case "response.output_text.delta":
                if let delta = event["delta"] as? String, !delta.isEmpty {
                    text += delta
                    streamedText = true
                    onText(delta)
                }
            case "response.output_item.added", "response.output_item.done":
                if let item = event["item"] as? [String: Any], item["type"] as? String == "function_call" {
                    mergeResponsesFunctionCall(item, into: &calls)
                }
            case "response.function_call_arguments.delta":
                let key = (event["item_id"] as? String) ?? "output-\(event["output_index"] as? Int ?? 0)"
                var call = calls[key] ?? ResponseCallAccumulator()
                call.arguments += event["delta"] as? String ?? ""
                calls[key] = call
            case "response.completed":
                if let responseObject = event["response"] as? [String: Any] {
                    let completed = parseResponsesTurn(responseObject)
                    if !streamedText, !completed.text.isEmpty {
                        text = completed.text
                        onText(completed.text)
                    }
                }
            case "response.failed":
                let message = ((event["response"] as? [String: Any])?["error"] as? [String: Any])?["message"] as? String
                throw APIError.serverError(message ?? "Responses request failed")
            default:
                continue
            }
        }

        return TurnResult(
            text: text,
            toolCalls: calls.values.compactMap { $0.toolCall }.sorted { $0.id < $1.id },
            textWasStreamed: streamedText || !text.isEmpty
        )
    }

    private func executeTurnOpenAIResponsesNonStreaming(
        messages: [AgentMessage],
        tools: [ToolDefinition],
        temperature: Float,
        onText: @escaping (String) -> Void
    ) async throws -> TurnResult {
        let request = try makeResponsesTurnRequest(
            messages: messages,
            tools: tools,
            temperature: temperature,
            stream: false
        )
        AppLogger.shared.info("engine.responses.request stream=false url=\(request.url?.absoluteString ?? "unknown") tools=\(tools.count) search=\(nativeSearchEnabled)")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw APIError.invalidResponse }
        if [404, 405].contains(http.statusCode), (!tools.isEmpty || nativeSearchEnabled) {
            AppLogger.shared.info("engine.responses.fallback wire=chat-completions status=\(http.statusCode) model=\(config.model)")
            return try await executeTurnOpenAIChatCompletions(
                messages: messages,
                tools: tools,
                temperature: temperature,
                onText: onText
            )
        }
        guard (200...299).contains(http.statusCode) else {
            let body = String(data: data, encoding: .utf8) ?? "HTTP \(http.statusCode)"
            AppLogger.shared.error("engine.responses.failed stream=false status=\(http.statusCode) model=\(config.model) body=\(body)")
            throw APIError.serverError(body)
        }
        tokenUsageTracker.record(data: data)
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw APIError.decodingFailed("Invalid Responses payload")
        }
        let result = parseResponsesTurn(object)
        if !result.text.isEmpty { onText(result.text) }
        return TurnResult(text: result.text, toolCalls: result.toolCalls, textWasStreamed: !result.text.isEmpty)
    }

    private func makeResponsesTurnRequest(
        messages: [AgentMessage],
        tools: [ToolDefinition],
        temperature: Float,
        stream: Bool
    ) throws -> URLRequest {
        var request = URLRequest(url: OpenAIEndpointURL.responses(from: baseURL))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("responses=v1", forHTTPHeaderField: "OpenAI-Beta")
        if stream { request.setValue("text/event-stream", forHTTPHeaderField: "Accept") }
        let key = effectiveKey
        if !key.isEmpty { request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }

        let input = messages.flatMap { message -> [[String: Any]] in
            switch message {
            case .text(let role, let content):
                let contentType = role == "assistant" ? "output_text" : "input_text"
                return [["role": role, "content": [["type": contentType, "text": AttachmentParser.stripAttachments(from: content)]]]]
            case .userImages(let text, let images):
                var parts: [[String: Any]] = []
                if !text.isEmpty { parts.append(["type": "input_text", "text": text]) }
                parts.append(contentsOf: images.map {
                    ["type": "input_image", "image_url": "data:\($0.mediaType);base64,\($0.data)"]
                })
                return [["role": "user", "content": parts]]
            case .assistant(let text, let calls):
                var items: [[String: Any]] = []
                if !text.isEmpty {
                    items.append(["role": "assistant", "content": [["type": "output_text", "text": text]]])
                }
                items.append(contentsOf: calls.map {
                    ["type": "function_call", "call_id": $0.id, "name": $0.name, "arguments": $0.arguments]
                })
                return items
            case .toolResults(let results):
                return results.map {
                    ["type": "function_call_output", "call_id": $0.call.id, "output": $0.output]
                }
            }
        }

        var toolPayload = tools.map {
            [
                "type": "function",
                "name": $0.name,
                "description": $0.description,
                "parameters": $0.parameters.openAIWireDict,
            ] as [String: Any]
        }
        if nativeSearchEnabled {
            toolPayload.append(["type": "web_search_preview"])
        }

        var body: [String: Any] = ["model": config.model, "input": input]
        if stream { body["stream"] = true }
        if !toolPayload.isEmpty { body["tools"] = toolPayload }
        let reasoningSelection = ReasoningPreferenceStore.selection(for: config.model)
        let reasoningProfile = ModelReasoningRegistry.resolve(modelID: config.model, serviceType: serviceType, serviceID: config.providerID)
        if reasoningSelection == .default, OpenAIResponsesHandler.shouldSendTemperature(for: config.model) {
            body["temperature"] = temperature
        }
        ReasoningRequestEncoder.apply(
            selection: reasoningSelection,
            profile: reasoningProfile,
            maxTokens: 32_768,
            to: &body
        )
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        ProviderHeaderStore.apply(config.requestHeaders, to: &request)
        return request
    }

    private func parseResponsesTurn(_ object: [String: Any]) -> TurnResult {
        var text = object["output_text"] as? String ?? ""
        var calls: [ToolCall] = []
        for item in object["output"] as? [[String: Any]] ?? [] {
            switch item["type"] as? String {
            case "message":
                guard text.isEmpty else { continue }
                for content in item["content"] as? [[String: Any]] ?? [] where content["type"] as? String == "output_text" {
                    text += content["text"] as? String ?? ""
                }
            case "function_call":
                guard let name = item["name"] as? String else { continue }
                calls.append(ToolCall(
                    id: item["call_id"] as? String ?? item["id"] as? String ?? UUID().uuidString,
                    name: name,
                    arguments: item["arguments"] as? String ?? "{}"
                ))
            default:
                continue
            }
        }
        return TurnResult(text: text, toolCalls: calls, textWasStreamed: false)
    }

    private func mergeResponsesFunctionCall(
        _ item: [String: Any],
        into calls: inout [String: ResponseCallAccumulator]
    ) {
        let key = item["id"] as? String ?? item["call_id"] as? String ?? UUID().uuidString
        var call = calls[key] ?? ResponseCallAccumulator()
        call.id = item["call_id"] as? String ?? call.id
        call.name = item["name"] as? String ?? call.name
        if let arguments = item["arguments"] as? String, !arguments.isEmpty { call.arguments = arguments }
        calls[key] = call
    }

    private struct ResponseCallAccumulator {
        var id = ""
        var name = ""
        var arguments = ""

        var toolCall: ToolCall? {
            guard !name.isEmpty else { return nil }
            return ToolCall(id: id.isEmpty ? UUID().uuidString : id, name: name, arguments: arguments.isEmpty ? "{}" : arguments)
        }
    }

    // MARK: - Ollama Execution
    private func executeTurnOllama(
        messages: [AgentMessage],
        tools: [ToolDefinition],
        temperature: Float,
        onText: @escaping (String) -> Void
    ) async throws -> TurnResult {
        guard !nativeSearchEnabled else {
            throw APIError.serverError("Native Search is not supported by the Ollama wire protocol")
        }

        let wireMessages = messages.flatMap { message -> [[String: Any]] in
            switch message {
            case .text(let role, let content):
                return [["role": role, "content": content]]
            case .userImages(let text, let images):
                return [["role": "user", "content": text, "images": images.map(\.data)]]
            case .assistant(let text, let calls):
                var value: [String: Any] = ["role": "assistant", "content": text]
                if !calls.isEmpty {
                    value["tool_calls"] = calls.map {
                        ["function": ["name": $0.name, "arguments": $0.argumentsJSON ?? [:]]]
                    }
                }
                return [value]
            case .toolResults(let results):
                return results.map { ["role": "tool", "content": $0.output] }
            }
        }
        let toolPayload = tools.map {
            [
                "type": "function",
                "function": [
                    "name": $0.name,
                    "description": $0.description,
                    "parameters": $0.parameters.openAIWireDict,
                ],
            ] as [String: Any]
        }
        var body: [String: Any] = [
            "model": config.model,
            "messages": wireMessages,
            "stream": true,
            "options": ["temperature": temperature],
        ]
        if !toolPayload.isEmpty { body["tools"] = toolPayload }
        ReasoningRequestEncoder.apply(
            selection: ReasoningPreferenceStore.selection(for: config.model),
            profile: ModelReasoningRegistry.resolve(modelID: config.model, serviceType: serviceType, serviceID: config.providerID),
            maxTokens: 32_768, to: &body
        )

        var request = URLRequest(url: baseURL)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let key = effectiveKey
        if !key.isEmpty { request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        ProviderHeaderStore.apply(config.requestHeaders, to: &request)

        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            var data = Data()
            for try await byte in bytes { data.append(byte) }
            throw APIError.serverError(String(data: data, encoding: .utf8) ?? "Ollama request failed")
        }

        var text = ""
        var calls: [ToolCall] = []
        for try await line in bytes.lines where !line.isEmpty {
            guard let data = line.data(using: .utf8) else { continue }
            tokenUsageTracker.record(data: data)
            guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                let message = object["message"] as? [String: Any]
            else { continue }
            if let chunk = message["content"] as? String, !chunk.isEmpty {
                text += chunk
                onText(chunk)
            }
            for toolCall in message["tool_calls"] as? [[String: Any]] ?? [] {
                guard let function = toolCall["function"] as? [String: Any],
                    let name = function["name"] as? String
                else { continue }
                let arguments = function["arguments"] as? [String: Any] ?? [:]
                let argumentData = try JSONSerialization.data(withJSONObject: arguments)
                calls.append(ToolCall(
                    id: toolCall["id"] as? String ?? UUID().uuidString,
                    name: name,
                    arguments: String(data: argumentData, encoding: .utf8) ?? "{}"
                ))
            }
        }
        return TurnResult(text: text, toolCalls: calls, textWasStreamed: !text.isEmpty)
    }


    // MARK: - Gemini Execution
    private func executeTurnGemini(
        messages: [AgentMessage],
        tools: [ToolDefinition],
        temperature: Float,
        onText: @escaping (String) -> Void
    ) async throws -> TurnResult {
        var targetURL = baseURL
        var urlString = targetURL.absoluteString
        urlString = urlString.replacingOccurrences(of: ":generateContent", with: ":streamGenerateContent")
        if !urlString.contains(":streamGenerateContent") {
            if !urlString.contains("/models/") {
                targetURL = targetURL.appendingPathComponent("models/\(config.model):streamGenerateContent")
            }
            else {
                targetURL = targetURL.appendingPathComponent(":streamGenerateContent")
            }
        }
        else if let streamingURL = URL(string: urlString) {
            targetURL = streamingURL
        }
        var components = URLComponents(url: targetURL, resolvingAgainstBaseURL: false)
        var queryItems = components?.queryItems ?? []
        if !queryItems.contains(where: { $0.name == "alt" }) {
            queryItems.append(URLQueryItem(name: "alt", value: "sse"))
        }
        components?.queryItems = queryItems
        if let url = components?.url { targetURL = url }
        var req = URLRequest(url: targetURL)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let key = effectiveKey
        if !key.isEmpty {
            req.setValue(key, forHTTPHeaderField: "x-goog-api-key")
            req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }

        let systemText = messages.compactMap { message -> String? in
            guard case .text(let role, let content) = message, role == "system" else { return nil }
            return content
        }.joined(separator: "\n\n")
        let contents = messages.compactMap { message -> [String: Any]? in
            switch message {
            case .text(let role, let content):
                guard role != "system", !content.isEmpty else { return nil }
                return [
                    "role": role == "assistant" ? "model" : "user",
                    "parts": [["text": content]],
                ]
            case .userImages(let text, let images):
                var parts: [[String: Any]] = []
                if !text.isEmpty { parts.append(["text": text]) }
                parts.append(contentsOf: images.map {
                    ["inlineData": ["mimeType": $0.mediaType, "data": $0.data]]
                })
                return ["role": "user", "parts": parts]
            case .assistant(let text, let calls):
                var parts: [[String: Any]] = []
                if !text.isEmpty {
                    parts.append(["text": text])
                }
                parts.append(
                    contentsOf: calls.map { call -> [String: Any] in
                        var part: [String: Any] = [
                            "functionCall": [
                                "name": call.name,
                                "args": call.argumentsJSON ?? [:],
                            ]
                        ]
                        if let signature = call.thoughtSignature {
                            part["thoughtSignature"] = signature
                        }
                        return part
                    }
                )
                return parts.isEmpty ? nil : ["role": "model", "parts": parts]
            case .toolResults(let results):
                let parts = results.map { result -> [String: Any] in
                    let response: [String: Any] =
                        result.isError
                        ? ["error": result.output]
                        : ["result": result.output]
                    return [
                        "functionResponse": [
                            "name": result.call.name,
                            "response": response,
                        ]
                    ]
                }
                return parts.isEmpty ? nil : ["role": "user", "parts": parts]
            }
        }

        var geminiTools: [[String: Any]] = []
        if !tools.isEmpty {
            geminiTools.append([
                "functionDeclarations": tools.map { t -> [String: Any] in
                    [
                        "name": t.name,
                        "description": t.description,
                        "parameters": t.parameters.openAIWireDict,
                    ]
                }
            ])
        }
        if nativeSearchEnabled {
            geminiTools.append(["googleSearch": [String: Any]()])
        }

        var body: [String: Any] = [
            "contents": contents,
            "tools": geminiTools,
            "generationConfig": [
                "temperature": temperature
            ],
        ]
        var generation = body["generationConfig"] as? [String: Any] ?? [:]
        ReasoningRequestEncoder.apply(
            selection: ReasoningPreferenceStore.selection(for: config.model),
            profile: ModelReasoningRegistry.resolve(modelID: config.model, serviceType: serviceType, serviceID: config.providerID),
            maxTokens: 32_768, to: &generation
        )
        body["generationConfig"] = generation
        if !systemText.isEmpty {
            body["systemInstruction"] = [
                "role": "user",
                "parts": [["text": systemText]],
            ]
        }

        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        ProviderHeaderStore.apply(config.requestHeaders, to: &req)
        let (bytes, response) = try await session.bytes(for: req)

        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            var data = Data()
            for try await byte in bytes { data.append(byte) }
            throw APIError.serverError(String(data: data, encoding: .utf8) ?? "HTTP Error")
        }

        var text = ""
        var streamedText = false
        var calls: [ToolCall] = []

        for try await line in bytes.lines {
            guard line.hasPrefix("data:") else { continue }
            let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            guard let data = payload.data(using: .utf8) else { continue }
            tokenUsageTracker.record(data: data)
            guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                let candidate = (object["candidates"] as? [[String: Any]])?.first,
                let content = candidate["content"] as? [String: Any],
                let parts = content["parts"] as? [[String: Any]]
            else { continue }

            for part in parts {
                if let chunk = part["text"] as? String, !chunk.isEmpty {
                    text += chunk
                    streamedText = true
                    onText(chunk)
                }
                if let functionCall = part["functionCall"] as? [String: Any],
                    let name = functionCall["name"] as? String
                {
                    let argumentsObject = functionCall["args"] as? [String: Any] ?? [:]
                    let argumentsData = try JSONSerialization.data(withJSONObject: argumentsObject)
                    calls.append(
                        ToolCall(
                            id: UUID().uuidString,
                            name: name,
                            arguments: String(data: argumentsData, encoding: .utf8) ?? "{}",
                            thoughtSignature: part["thoughtSignature"] as? String
                        )
                    )
                }
            }
        }

        return TurnResult(text: text, toolCalls: calls, textWasStreamed: streamedText)
    }

    // MARK: - Claude Execution
    private func executeTurnClaude(
        messages: [AgentMessage],
        tools: [ToolDefinition],
        temperature: Float,
        onText: @escaping (String) -> Void
    ) async throws -> TurnResult {
        var targetURL = baseURL
        if !targetURL.absoluteString.hasSuffix("/messages") {
            targetURL = targetURL.appendingPathComponent("messages")
        }
        var req = URLRequest(url: targetURL)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        let key = effectiveKey
        if !key.isEmpty {
            req.setValue(key, forHTTPHeaderField: "x-api-key")
            req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
        let resolvedModel = await ClaudeModelResolver.shared.resolve(
            config.model,
            baseURL: baseURL,
            apiKey: key,
            session: session,
            headers: config.requestHeaders
        )

        let systemText = messages.compactMap { message -> String? in
            guard case .text(let role, let content) = message, role == "system" else { return nil }
            return content
        }.joined(separator: "\n\n")
        let claudeMsgs = messages.compactMap { message -> [String: Any]? in
            switch message {
            case .text(let role, let content):
                guard role != "system", !content.isEmpty else { return nil }
                return [
                    "role": role == "assistant" ? "assistant" : "user",
                    "content": content,
                ]
            case .userImages(let text, let images):
                var blocks: [[String: Any]] = []
                if !text.isEmpty { blocks.append(["type": "text", "text": text]) }
                blocks.append(contentsOf: images.map {
                    [
                        "type": "image",
                        "source": ["type": "base64", "media_type": $0.mediaType, "data": $0.data],
                    ]
                })
                return ["role": "user", "content": blocks]
            case .assistant(let text, let calls):
                var blocks: [[String: Any]] = []
                if !text.isEmpty {
                    blocks.append(["type": "text", "text": text])
                }
                blocks.append(
                    contentsOf: calls.map { call in
                        [
                            "type": "tool_use",
                            "id": call.id,
                            "name": call.name,
                            "input": call.argumentsJSON ?? [:],
                        ]
                    }
                )
                return blocks.isEmpty ? nil : ["role": "assistant", "content": blocks]
            case .toolResults(let results):
                let blocks = results.map { result -> [String: Any] in
                    let content: Any
                    if !result.isError, let image = Self.toolImagePayload(from: result.output) {
                        content = [
                            ["type": "text", "text": "Screenshot captured for visual analysis."],
                            [
                                "type": "image",
                                "source": [
                                    "type": "base64",
                                    "media_type": image.mediaType,
                                    "data": image.data,
                                ],
                            ],
                        ] as [[String: Any]]
                    }
                    else {
                        content = result.output
                    }
                    return [
                        "type": "tool_result",
                        "tool_use_id": result.call.id,
                        "content": content,
                        "is_error": result.isError,
                    ]
                }
                return blocks.isEmpty ? nil : ["role": "user", "content": blocks]
            }
        }

        var claudeTools = tools.map { t -> [String: Any] in
            [
                "name": t.name,
                "description": t.description,
                "input_schema": t.parameters.openAIWireDict,
            ]
        }
        if nativeSearchEnabled {
            claudeTools.append([
                "type": "web_search_20250305",
                "name": "web_search",
            ])
        }

        var body: [String: Any] = [
            "model": resolvedModel,
            "max_tokens": 4096,
            "messages": claudeMsgs,
            "stream": true,
        ]
        if !claudeTools.isEmpty {
            body["tools"] = claudeTools
        }
        ClaudeRequestCompatibility.addTemperature(temperature, model: config.model, to: &body)
        ReasoningRequestEncoder.apply(
            selection: ReasoningPreferenceStore.selection(for: config.model),
            profile: ModelReasoningRegistry.resolve(modelID: config.model, serviceType: serviceType, serviceID: config.providerID),
            maxTokens: 4096, to: &body
        )
        if !systemText.isEmpty {
            body["system"] = systemText
        }

        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        AppLogger.shared.info(
            "engine.claude.request messages=\(claudeMsgs.count) tools=\(claudeTools.count) bodyBytes=\(req.httpBody?.count ?? 0)"
        )
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        ProviderHeaderStore.apply(config.requestHeaders, to: &req)
        let (bytes, response) = try await session.bytes(for: req)

        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            var data = Data()
            for try await byte in bytes { data.append(byte) }
            let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
            throw APIError.serverError(
                ClaudeRequestCompatibility.errorMessage(statusCode: statusCode, data: data)
            )
        }

        var text = ""
        var streamedText = false
        var callIDs: [Int: String] = [:]
        var callNames: [Int: String] = [:]
        var callArguments: [Int: String] = [:]

        for try await line in bytes.lines {
            guard line.hasPrefix("data:") else { continue }
            let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            if payload == "[DONE]" { break }
            guard let data = payload.data(using: .utf8) else { continue }
            tokenUsageTracker.record(data: data)
            guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                let eventType = object["type"] as? String
            else { continue }

            if eventType == "message_stop" { break }

            if eventType == "content_block_start",
                let index = object["index"] as? Int,
                let block = object["content_block"] as? [String: Any],
                block["type"] as? String == "tool_use"
            {
                callIDs[index] = block["id"] as? String ?? UUID().uuidString
                callNames[index] = block["name"] as? String ?? ""
            }
            else if eventType == "content_block_delta",
                let index = object["index"] as? Int,
                let delta = object["delta"] as? [String: Any]
            {
                switch delta["type"] as? String {
                case "text_delta":
                    if let chunk = delta["text"] as? String, !chunk.isEmpty {
                        text += chunk
                        streamedText = true
                        onText(chunk)
                    }
                case "input_json_delta":
                    if let partialJSON = delta["partial_json"] as? String {
                        callArguments[index, default: ""] += partialJSON
                    }
                default:
                    break
                }
            }
        }

        let indices = Set(callIDs.keys).union(callNames.keys).union(callArguments.keys).sorted()
        let calls = indices.compactMap { index -> ToolCall? in
            guard let name = callNames[index], !name.isEmpty else { return nil }
            return ToolCall(
                id: callIDs[index] ?? UUID().uuidString,
                name: name,
                arguments: callArguments[index].flatMap { $0.isEmpty ? nil : $0 } ?? "{}"
            )
        }
        return TurnResult(text: text, toolCalls: calls, textWasStreamed: streamedText)
    }
}
