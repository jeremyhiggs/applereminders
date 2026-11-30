// ABOUTME: Authenticated, read-only startup check for the installed Reminders server.

import Foundation
import RemindersCore

public enum RemindersStartupError: LocalizedError, Equatable {
    case timedOut
    case invalidResponse
    case toolFailed

    public var errorDescription: String? {
        switch self {
        case .timedOut:
            "The Reminders access check timed out."
        case .invalidResponse:
            "The server did not return a valid authenticated MCP response."
        case .toolFailed:
            "The server could not read Reminders. Check System Settings > Privacy & Security > Reminders."
        }
    }
}

/// Reads EventKit calendars through the server's stateless MCP transport.
public func checkRemindersAccess(_ configuration: ServerConfiguration) async throws {
    var endpoint = URLComponents()
    endpoint.scheme = "http"
    endpoint.host = configuration.host
    endpoint.port = configuration.port
    endpoint.path = "/mcp"
    guard let url = endpoint.url else { throw RemindersStartupError.invalidResponse }

    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.setValue("Bearer \(configuration.token)", forHTTPHeaderField: "Authorization")
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
    request.httpBody = Data(
        #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"show_lists"}}"#.utf8
    )

    let sessionConfiguration = URLSessionConfiguration.ephemeral
    sessionConfiguration.connectionProxyDictionary = [:]
    // Bound the entire read, including any wait for a macOS permission prompt.
    sessionConfiguration.timeoutIntervalForResource = 60
    let session = URLSession(configuration: sessionConfiguration, delegate: NoRedirects(), delegateQueue: nil)
    defer { session.finishTasksAndInvalidate() }
    let (body, response): (Data, URLResponse)
    do {
        (body, response) = try await session.data(for: request)
    } catch let error as URLError where error.code == .timedOut {
        throw RemindersStartupError.timedOut
    } catch {
        throw RemindersStartupError.invalidResponse
    }

    guard (response as? HTTPURLResponse)?.statusCode == 200,
          let envelope = try? JSONDecoder().decode(ReadResponse.self, from: body),
          envelope.jsonrpc == "2.0", envelope.id == 1 else {
        throw RemindersStartupError.invalidResponse
    }
    guard envelope.result.isError != true else { throw RemindersStartupError.toolFailed }
    guard let content = envelope.result.content.first, content.type == "text",
          (try? JSONDecoder().decode([ReminderList].self, from: Data(content.text.utf8))) != nil else {
        throw RemindersStartupError.invalidResponse
    }
}

private struct ReadResponse: Decodable {
    struct Result: Decodable {
        struct Content: Decodable {
            let type: String
            let text: String
        }
        let isError: Bool?
        let content: [Content]
    }
    let jsonrpc: String
    let id: Int
    let result: Result
}

private final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        nil
    }
}
