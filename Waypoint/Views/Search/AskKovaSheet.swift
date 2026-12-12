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
    let suggest: (String) async throws -> [SearchCategory]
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
                Section {
                    TextField(es ? "¿Qué necesitas?" : "What do you need?", text: $question, axis: .vertical)
                        .lineLimit(2...5).focused($editing)
                        .onChange(of: question) { turn.reset() }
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
                        .disabled(prompt.isEmpty || prompt.count > 500 || prompt.utf8.count > 4000)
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
                } else if !turn.loading {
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
        case .busy: es ? "Se alcanzó el límite. Inténtalo más tarde." : "Request limit reached. Try again later."
        case .unavailable: es ? "Servicio no disponible. Usa la búsqueda de mapas." : "Ask Kova is unavailable. Try map search."
        case .noMatch: es ? "No encontré una categoría. Prueba otra pregunta." : "No matching category. Try a different question."
        }
    }
}
