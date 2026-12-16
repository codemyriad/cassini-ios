import Foundation

/// Chat message exchanged with a local or OpenAI-compatible LLM backend.
public struct LocalLLMChatMessage: Codable, Equatable, Sendable {
    public enum Role: String, Codable, Equatable, Sendable {
        case system
        case user
        case assistant
    }

    public let role: Role
    public let content: String

    public init(role: Role, content: String) {
        self.role = role
        self.content = content
    }
}

/// Structured JSON schema constraint passed via `response_format` when supported by the backend.
public struct LocalLLMResponseFormat: Equatable, Sendable {
    public let name: String
    public let strict: Bool
    public let schemaJSON: String

    public init(name: String, strict: Bool = true, schemaJSON: String) {
        self.name = name
        self.strict = strict
        self.schemaJSON = schemaJSON
    }
}

/// Request sent to `LocalLLMBackend.complete(_:)`.
public struct LocalLLMCompletionRequest: Equatable, Sendable {
    public let messages: [LocalLLMChatMessage]
    public let maxTokens: Int
    public let temperature: Double
    public let thinkingBudget: Int?
    public let chatTemplateKwargs: [String: Bool]?
    public let responseFormat: LocalLLMResponseFormat?
    public let repeatPenalty: Double?

    public init(
        messages: [LocalLLMChatMessage],
        maxTokens: Int = 1600,
        temperature: Double = 0.0,
        thinkingBudget: Int? = 0,
        chatTemplateKwargs: [String: Bool]? = nil,
        responseFormat: LocalLLMResponseFormat? = nil,
        repeatPenalty: Double? = nil
    ) {
        self.messages = messages
        self.maxTokens = maxTokens
        self.temperature = temperature
        self.thinkingBudget = thinkingBudget
        if let explicit = chatTemplateKwargs {
            self.chatTemplateKwargs = explicit
        } else if let tb = thinkingBudget {
            self.chatTemplateKwargs = ["enable_thinking": tb != 0]
        } else {
            self.chatTemplateKwargs = nil
        }
        self.responseFormat = responseFormat
        self.repeatPenalty = repeatPenalty
    }
}

/// Completion response returned by `LocalLLMBackend.complete(_:)`.
public struct LocalLLMCompletionResponse: Equatable, Sendable {
    public let content: String
    public let finishReason: String
    public let promptTokens: Int
    public let completionTokens: Int
    public let elapsedMs: Int
    public let model: String

    public init(
        content: String,
        finishReason: String = "stop",
        promptTokens: Int = 0,
        completionTokens: Int = 0,
        elapsedMs: Int = 0,
        model: String = ""
    ) {
        self.content = content
        self.finishReason = finishReason
        self.promptTokens = promptTokens
        self.completionTokens = completionTokens
        self.elapsedMs = elapsedMs
        self.model = model
    }
}

/// Swappable backend protocol for on-device llama.cpp or OpenAI-compatible endpoints.
public protocol LocalLLMBackend: Sendable {
    var modelName: String { get }
    func countTokens(_ text: String) -> Int?
    func complete(_ request: LocalLLMCompletionRequest) async throws -> LocalLLMCompletionResponse
}

public extension LocalLLMBackend {
    func countTokens(_ text: String) -> Int? { nil }
}

/// Errors thrown by the local LLM summary and title harness.
public enum LocalLLMHarnessError: Error, Equatable, Sendable {
    case insufficientContextBudget(ctxSize: Int, requiredTokens: Int)
    case protectedContentExceedsBudget(estimatedTokens: Int, tokenBudget: Int)
}
