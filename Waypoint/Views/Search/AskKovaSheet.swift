import SwiftUI

@MainActor @Observable
final class AskTurn {
    var suggestions: [SearchCategory] = []
    var failure: AskFailure?
    private var task: Task<Void, Never>?
    var loading: Bool { task != nil }

    func reset() {
        task?.cancel()
        task = nil
        suggestions = []
        failure = nil
    }

    func send(_ question: String, using suggest: @escaping (String) async throws -> [SearchCategory]) {
        reset()
        task = Task {
            defer { if !Task.isCancelled { task = nil } }
            do {
                let result = try await suggest(question)
                try Task.checkCancellation()
                suggestions = result
            } catch {
                if !Task.isCancelled { failure = error as? AskFailure ?? .unavailable }
            }
        }
    }
}

struct AskKovaSheet: View {
    /// Signed out, nothing can be sent: the sheet says so before anything is typed.
    var signedIn: Bool
    let suggest: (String) async throws -> [SearchCategory]
    /// Opens sign-in, where the presenter can reach it.
    var signIn: (() -> Void)?
    let search: (SearchCategory) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var question = ""
    @State private var turn = AskTurn()
    @FocusState private var editing: Bool
    static var spanish: Bool { Locale.preferredLanguages.first?.hasPrefix("es") == true }
    static var title: String { spanish ? "Pregúntale a Kova" : "Ask Kova" }
    private var es: Bool { Self.spanish }
    private var prompt: String { question.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack {
            Form {
                if !signedIn {
                    Section {
                        Text(message(.signIn))
                        if let signIn {
                            Button(es ? "Iniciar sesión" : "Sign In", systemImage: "person.crop.circle") { signIn() }
                        }
                    }
                }
                Section {
                    TextField(es ? "¿Qué necesitas?" : "What do you need?", text: $question, axis: .vertical)
                        .lineLimit(2...5).focused($editing)
                        .disabled(!signedIn)
                        .onChange(of: question) { turn.reset() }
                    if prompt.count > AskKova.maxCharacters - 50 {
                        Text("\(prompt.count)/\(AskKova.maxCharacters)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(prompt.count > AskKova.maxCharacters ? .red : .secondary)
                            .accessibilityLabel(es ? "\(prompt.count) de \(AskKova.maxCharacters) caracteres"
                                                   : "\(prompt.count) of \(AskKova.maxCharacters) characters")
                    }
                    if turn.loading {
                        Button(role: .cancel) { turn.reset() } label: {
                            HStack { ProgressView(); Text(es ? "Cancelar" : "Cancel") }
                        }
                    } else {
                        Button {
                            editing = false
                            turn.send(prompt, using: suggest)
                        } label: {
                            Label(es ? "Enviar pregunta" : "Send question", systemImage: "sparkles")
                        }
                        .disabled(!signedIn || !AskKova.accepts(prompt))
                    }
                } header: {
                    Text(es ? "Encuentra categorías de búsqueda" : "Find search categories")
                } footer: {
                    Text(es ? "Se requiere iniciar sesión. Kova envía tu pregunta a Google Gemini sin añadir tu ubicación ni tu historial. Máximo 500 caracteres."
                         : "Sign-in required. Kova sends your question to Google Gemini without adding your location or history. Limit 500 characters.")
                }
                if let failure = turn.failure {
                    Text(message(failure)).accessibilityAddTraits(.isStaticText)
                } else if !turn.suggestions.isEmpty {
                    Section {
                        ForEach(turn.suggestions, id: \.title) { category in
                            Button { search(category) } label: {
                                Label(name(category), systemImage: category.symbol)
                            }
                        }
                    } header: {
                        Text(es ? "Buscar cerca de mí" : "Search nearby")
                    } footer: {
                        Text(es ? "Al elegir una categoría, la búsqueda de mapas usará tu ubicación o el centro del mapa."
                             : "Choose a category to run a map search using your location or the map center.")
                    }
                } else if !turn.loading, signedIn {
                    Section(es ? "Prueba con" : "Try asking") {
                        ForEach(examples, id: \.self) { example in
                            Button(example) { question = example; editing = true }
                        }
                    }
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle(Self.title)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(es ? "Cerrar" : "Close", systemImage: "xmark") { dismiss() }
                }
            }
        }
        .onDisappear { turn.reset() }
        // The answer lands below the field; VoiceOver users hear it without hunting for it.
        .onChange(of: turn.suggestions) { _, found in
            guard !found.isEmpty else { return }
            let names = found.map(name).joined(separator: ", ")
            AccessibilityNotification.Announcement(es ? "Sugerencias: \(names)" : "Suggestions: \(names)").post()
        }
        .onChange(of: turn.failure) { _, failure in
            if let failure { AccessibilityNotification.Announcement(message(failure)).post() }
        }
    }

    private var examples: [String] {
        es ? ["Necesito cargar el coche y tomar un café", "Quiero cenar y ver una película"]
           : ["I need to charge my car and grab coffee", "I’d like dinner and a movie"]
    }

    private func name(_ category: SearchCategory) -> String {
        guard es else { return category.title }
        return ["Restaurants": "Restaurantes", "Groceries": "Supermercados", "Coffee": "Cafeterías",
                "Gas Stations": "Gasolineras", "Parking": "Estacionamiento", "EV Charging": "Carga eléctrica",
                "Fast Food": "Comida rápida", "Shopping": "Compras", "Movies": "Cines"][category.title] ?? category.title
    }

    private func message(_ failure: AskFailure) -> String {
        switch failure {
        case .signIn: es ? "Inicia sesión en tu perfil para preguntar." : "Sign in from your profile to ask Kova."
        case .busy: es ? "Kova está ocupado o llegó a su límite. Inténtalo más tarde." : "Ask Kova is busy or at its limit. Try again later."
        case .unavailable: es ? "Servicio no disponible. Usa la búsqueda de mapas." : "Ask Kova is unavailable. Try map search."
        case .noMatch: es ? "No encontré una categoría. Prueba otra pregunta." : "No matching category. Try a different question."
        }
    }
}
