import Foundation
import Security

public protocol HTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
    /// Same as `send`, plus ms from request start to the response's first
    /// byte when the transport can measure it.
    func sendTimed(_ request: URLRequest) async throws -> (Data, HTTPURLResponse, Int?)
    /// 1.29.22 (Archie 62.8.23 Item 1): `onWire` runs once when the request body starts going out (its connection
    /// is open). A transport that cannot tell runs it at once (the clock then starts when the request is queued).
    func send(_ request: URLRequest, onWire: @escaping @Sendable () -> Void) async throws -> (Data, HTTPURLResponse)
}

extension HTTPTransport {
    public func sendTimed(_ request: URLRequest) async throws -> (Data, HTTPURLResponse, Int?) {
        let (data, response) = try await send(request)
        return (data, response, nil)
    }

    public func send(_ request: URLRequest, onWire: @escaping @Sendable () -> Void) async throws -> (Data, HTTPURLResponse) {
        onWire()
        return try await send(request)
    }
}

/// Runs its action once: on the task's first body bytes, else when the request ends.
final class WireDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var action: (@Sendable () -> Void)?
    init(_ action: @escaping @Sendable () -> Void) { self.action = action }
    func fire() { lock.withLock { () -> (@Sendable () -> Void)? in defer { action = nil }; return action }?() }
    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64, totalBytesExpectedToSend: Int64) { fire() }
}

/// Collects URLSessionTaskMetrics for one task.
final class MetricsCollector: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var metrics: URLSessionTaskMetrics?
    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        lock.withLock { self.metrics = metrics }
    }
    var firstByteMs: Int? {
        lock.withLock {
            guard let t = metrics?.transactionMetrics.last, let start = t.fetchStartDate, let first = t.responseStartDate else { return nil }
            return Int(first.timeIntervalSince(start) * 1000)
        }
    }
}

public struct URLSessionTransport: HTTPTransport {
    /// One session per transport so keep-alive connections are reused: a fresh
    /// session per request paid a TLS handshake on every call.
    private let session: URLSession

    public init(timeout: TimeInterval = 60) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        session = URLSession(configuration: configuration)
    }

    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return (data, http)
    }

    public func send(_ request: URLRequest, onWire: @escaping @Sendable () -> Void) async throws -> (Data, HTTPURLResponse) {
        let wire = WireDelegate(onWire)
        defer { wire.fire() }
        let (data, response) = try await session.data(for: request, delegate: wire)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return (data, http)
    }

    public func sendTimed(_ request: URLRequest) async throws -> (Data, HTTPURLResponse, Int?) {
        let collector = MetricsCollector()
        let (data, response) = try await session.data(for: request, delegate: collector)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        // didFinishCollecting can land just after data(for:) returns.
        for _ in 0..<20 where collector.firstByteMs == nil { try? await Task.sleep(nanoseconds: 1_000_000) }
        return (data, http, collector.firstByteMs)
    }
}

public enum TranscriptionError: Error, Equatable, Sendable {
    case missingKey, auth, server(Int), client(Int), network(String), decode
    case rejected(String)

    public var logReason: String {
        switch self {
        case .missingKey: return "missing_key"
        case .auth: return "auth"
        case .server(let status): return "server_\(status)"
        case .client(let status): return "client_\(status)"
        case .network(let code):
            return "network_" + String(code.map { $0.isWhitespace ? "_" : $0 })
        case .decode: return "decode"
        case .rejected(let reason): return "rejected_\(reason)"
        }
    }
}

public struct TranscriptionClient: Sendable {
    public static let endpoint = URL(string: "https://api.groq.com/openai/v1/audio/transcriptions")!
    public static let model = "whisper-large-v3-turbo"
    public let transport: HTTPTransport
    public let apiKey: @Sendable () throws -> String

    public static let groqEndpoint = URL(string: "https://api.groq.com/openai/v1/audio/transcriptions")!
    /// Overridable model for Groq benchmark comparisons.
    public var endpointURL: URL = TranscriptionClient.endpoint
    public var modelName: String = TranscriptionClient.model

    public init(transport: HTTPTransport, apiKey: @escaping @Sendable () throws -> String) {
        self.transport = transport
        self.apiKey = apiKey
    }

    public func makeRequest(wav: Data, prompt: String, apiKey: String, boundary: String,
                            includeEmptyPrompt: Bool = false, responseFormat: String = "json") -> URLRequest {
        var request = URLRequest(url: endpointURL)
        request.httpMethod = "POST"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        var body = Data()
        func append(_ string: String) { body.append(contentsOf: string.utf8) }
        func part(_ name: String, _ value: String) {
            append("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n")
        }
        part("model", modelName)
        part("response_format", responseFormat)
        part("language", "en")
        if includeEmptyPrompt || !prompt.isEmpty { part("prompt", prompt) }
        append("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(FLACEncoder.fileType(wav).name)\"\r\nContent-Type: \(FLACEncoder.fileType(wav).mime)\r\n\r\n")
        body.append(wav)
        append("\r\n--\(boundary)--\r\n")
        request.httpBody = body
        return request
    }

    public func transcribe(wav: Data, prompt: String) async throws -> String {
        let key: String
        do { key = try apiKey().trimmingCharacters(in: .whitespacesAndNewlines) }
        catch { throw TranscriptionError.missingKey }
        guard !key.isEmpty else { throw TranscriptionError.missingKey }
        let request = makeRequest(wav: wav, prompt: prompt, apiKey: key, boundary: "dictate-\(UUID().uuidString)")
        let result: (Data, HTTPURLResponse)
        do { result = try await transport.send(request) }
        catch let error as TranscriptionError { throw error }
        catch let error as URLError {
            let code = error.code == .timedOut ? "timedOut" : String(error.code.rawValue)
            throw TranscriptionError.network(code)
        }
        catch { throw TranscriptionError.network("transport") }
        let (data, response) = result
        switch response.statusCode {
        case 200...299: break
        case 401, 403: throw TranscriptionError.auth
        case 500...599: throw TranscriptionError.server(response.statusCode)
        default: throw TranscriptionError.client(response.statusCode)
        }
        struct Transcript: Decodable { let text: String }
        guard let transcript = try? JSONDecoder().decode(Transcript.self, from: data) else {
            throw TranscriptionError.decode
        }
        return transcript.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

public enum KeychainAPIKey {
    /// Opt-in in-process read. User interaction is disabled first, so a changed code identity
    /// fails with `errSecInteractionNotAllowed` instead of putting a password dialog on screen.
    public static func read(service: String = "groq-api", account: String = NSUserName()) throws -> String {
        SecKeychainSetUserInteractionAllowed(false)
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
            kSecReturnData: true,
            kSecMatchLimit: kSecMatchLimitOne,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecInteractionNotAllowed { throw KeyReadError.promptSuppressed }
        guard status == errSecSuccess,
              let data = result as? Data,
              let value = String(data: data, encoding: .utf8) else { throw TranscriptionError.missingKey }
        let key = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw TranscriptionError.missingKey }
        return key
    }
}
