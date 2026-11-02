import Foundation
import FoundationModels

/// A typed or spoken place search, split into what Google's text search takes as filters.
/// Google already reads phrases like "quiet coffee shop with outdoor seating" well; what it won't
/// infer are "open now" and a minimum rating, which have to be sent as request fields.
struct NaturalPlaceQuery: Equatable, Sendable {
    var text: String
    var openNow = false
    var minimumRating: Double?

    /// Parses on device when Apple Intelligence is available. Anything else (short queries,
    /// unsupported or not-ready devices, a model error) searches for exactly what was typed.
    static func parse(_ raw: String) async -> NaturalPlaceQuery {
        let plain = NaturalPlaceQuery(text: raw)
        guard raw.split(separator: " ").count >= 3,
              case .available = SystemLanguageModel.default.availability else { return plain }
        do {
            let session = LanguageModelSession(instructions: """
                You turn a map search into filters. Keep everything that describes the place in \
                searchText. Remove only the words that became a filter. Never invent a filter \
                the person didn't ask for.
                """)
            let parsed = try await session.respond(to: raw, generating: Parsed.self).content
            return sanitized(raw: raw, text: parsed.searchText, openNow: parsed.openNow, minimumRating: parsed.minimumRating)
        } catch {
            return plain
        }
    }

    /// Models can drift, so a filter only counts if the words for it are really in the query.
    static func sanitized(raw: String, text: String, openNow: Bool, minimumRating: Double?) -> NaturalPlaceQuery {
        let lowered = raw.lowercased()
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let mentionsOpen = ["open", "right now", "tonight", "still serving"].contains { lowered.contains($0) }
        let mentionsRating = ["star", "rated", "rating", "best"].contains { lowered.contains($0) }
        // Google takes ratings in half-star steps from 0 to 5.
        let rating = minimumRating.map { min(5, max(0, ($0 * 2).rounded() / 2)) }
        return NaturalPlaceQuery(
            text: trimmed.isEmpty ? raw : trimmed,
            openNow: openNow && mentionsOpen,
            minimumRating: mentionsRating ? rating : nil
        )
    }

    @Generable
    struct Parsed {
        @Guide(description: "The kind of place and its qualities, without filter words")
        var searchText: String
        @Guide(description: "True only if the person asked for places open now")
        var openNow: Bool
        @Guide(description: "Minimum star rating from 1 to 5, only if the person asked for one")
        var minimumRating: Double?
    }
}
