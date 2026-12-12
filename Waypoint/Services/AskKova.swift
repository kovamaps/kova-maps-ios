import Foundation

enum AskFailure: Error {
    case signIn, busy, unavailable, noMatch
}

/// A single turn classifies intent. No transcript, location, tool calls or generated prose.
struct AskKova: Sendable {
    let proxy: GoogleProxy?
    var session: URLSession = .shared
    var gated = true

    func suggest(_ question: String) async throws -> [SearchCategory] {
        guard let proxy, proxy.baseURL.scheme == "https" else { throw AskFailure.unavailable }
        guard !question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              question.count <= 500, question.utf8.count <= 4000 else { throw AskFailure.noMatch }
        let choices = SearchCategory.all.map(\.title).joined(separator: ", ")
        let instruction = """
        Choose up to three relevant map categories for the user's needs, in priority order.
        Return only exact labels separated by commas from this list: \(choices).
        For unrelated requests or directions return NONE.
        """
        let data = try await proxy.gemini(question: question, instruction: instruction, gated: gated, session: session)
        return try Self.categories(data)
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
        var text = answer.content.parts.filter { $0.thought != true }.map(\.text).joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if text.last == "." { text.removeLast() }
        let labels = text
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
