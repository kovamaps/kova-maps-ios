import Foundation

enum AskFailure: Error {
    case signIn, busy, unavailable, noMatch
}

/// A single turn classifies intent. No transcript, location, tool calls or generated prose.
struct AskKova: Sendable {
    let proxy: GoogleProxy?
    var session: URLSession = .shared
    var gated = true

    /// Whether the app may offer Ask Kova at all. It only ever goes through Kova's server
    /// (`/gemini` needs a signed-in Kova account), so a build without Supabase, or one that calls
    /// Google directly (`KOVA_SERVICE_ROUTE = direct`), hides it rather than show a chip that can
    /// never answer.
    static func isOffered(by proxy: GoogleProxy?) -> Bool {
        guard let proxy else { return false }
        return !proxy.isDirect
    }

    func suggest(_ question: String) async throws -> [SearchCategory] {
        guard let proxy, Self.isOffered(by: proxy), proxy.baseURL.scheme == "https" else { throw AskFailure.unavailable }
        guard Self.accepts(question) else { throw AskFailure.noMatch }
        let choices = SearchCategory.all.map(\.title).joined(separator: ", ")
        let instruction = """
        Choose up to three relevant map categories for the user's needs, in priority order.
        Return only exact labels separated by commas from this list: \(choices).
        For unrelated requests or directions return NONE.
        """
        let data = try await proxy.gemini(question: question, instruction: instruction, gated: gated, session: session)
        return try Self.categories(data)
    }

    static let maxCharacters = 500

    /// A question the sheet may send: not blank, at most 500 characters (4 KB).
    static func accepts(_ question: String) -> Bool {
        let trimmed = question.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && trimmed.count <= maxCharacters && trimmed.utf8.count <= 4000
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
        // Labels separated by commas or lines; matched to the list ignoring case. Anything off
        // the list (a place, a direction, prose) fails the whole answer.
        let labels = text.split(whereSeparator: { $0 == "," || $0.isNewline })
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard (1...3).contains(labels.count) else { throw AskFailure.noMatch }
        let found = try labels.map { label in
            guard let category = SearchCategory.all.first(where: {
                $0.title.compare(label, options: .caseInsensitive) == .orderedSame
            }) else { throw AskFailure.noMatch }
            return category
        }
        guard Set(found).count == found.count else { throw AskFailure.noMatch }
        return found
    }
}
