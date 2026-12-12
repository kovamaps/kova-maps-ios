import Foundation

enum AskFailure: Error {
    case signIn, busy, unavailable, noMatch
}

/// A single turn classifies intent. No transcript, location, tool calls or generated prose.
struct AskKova: Sendable {
    let proxy: GoogleProxy?
    var session: URLSession = .shared

    func suggest(_ question: String) async throws -> [SearchCategory] {
        guard let proxy, proxy.baseURL.scheme == "https" else { throw AskFailure.unavailable }
        guard let caller = await proxy.caller(), !caller.token.isEmpty else { throw AskFailure.signIn }
        try Task.checkCancellation()
        let choices = SearchCategory.all.map(\.title).joined(separator: ", ")
        let instruction = """
        Choose up to three relevant map categories for the user's needs, in priority order.
        Return only exact labels separated by commas from this list: \(choices).
        For unrelated requests or directions return NONE.
        """
        var request = URLRequest(url: proxy.baseURL.appending(path: "gemini"),
                                 cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 35)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        proxy.authorize(&request, bearer: caller.token)
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "model": "gemini-3.1-flash-lite",
            "systemInstruction": ["parts": [["text": instruction]]],
            "contents": [["role": "user", "parts": [["text": question]]]],
            "generationConfig": ["temperature": 0, "maxOutputTokens": 80]
        ])
        let (data, response) = try await session.data(for: request, delegate: NoRedirect())
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse, proxy.isProxyResponse(http),
              await proxy.caller()?.userID == caller.userID else { throw AskFailure.unavailable }
        switch http.statusCode {
        case 401, 403: throw AskFailure.signIn
        case 429: throw AskFailure.busy
        case 200: return try Self.categories(data)
        default: throw AskFailure.unavailable
        }
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? { nil }
    }

    static func categories(_ data: Data) throws -> [SearchCategory] {
        struct Reply: Decodable {
            struct Candidate: Decodable {
                struct Content: Decodable {
                    struct Part: Decodable { let text: String; let thought: Bool? }
                    let parts: [Part]
                }
                let finishReason: String
                let content: Content
            }
            let candidates: [Candidate]
        }
        guard let answer = try JSONDecoder().decode(Reply.self, from: data).candidates.first,
              answer.finishReason == "STOP" else { throw AskFailure.noMatch }
        let labels = answer.content.parts.filter { $0.thought != true }.map(\.text).joined()
            .components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard labels.count <= 3, Set(labels).count == labels.count else { throw AskFailure.noMatch }
        return try labels.map { label in
            guard let category = SearchCategory.all.first(where: { $0.title == label }) else {
                throw AskFailure.noMatch
            }
            return category
        }
    }
}
