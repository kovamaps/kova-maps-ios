import SwiftUI

struct StopMove: Equatable {
    let from: Int
    let offset: Int

    static func target(at point: CGPoint, ids: [UUID], frames: [UUID: CGRect]) -> UUID? {
        ids.first { frames[$0]?.contains(point) == true }
    }

    static func resolve(_ source: UUID, onto target: UUID, in ids: [UUID]) -> Self? {
        guard source != target, let from = ids.firstIndex(of: source),
              let to = ids.firstIndex(of: target) else { return nil }
        // Array.move takes an insertion offset in the original collection.
        return Self(from: from, offset: to > from ? to + 1 : to)
    }
}

struct StopRows<Item: Identifiable, Row: View>: View where Item.ID == UUID {
    let items: [Item]
    let title: (Item) -> String
    let move: (IndexSet, Int) -> Void
    let row: (Item, StopGrip?) -> Row

    @Namespace private var space
    @State private var frames: [UUID: CGRect] = [:]
    @GestureState private var drag: (source: UUID, location: CGPoint)?
    private var ids: [UUID] { items.map(\.id) }

    private func target(at point: CGPoint) -> UUID? {
        StopMove.target(at: point, ids: ids, frames: frames)
    }

    private func commit(_ source: UUID, _ target: UUID) {
        guard let change = StopMove.resolve(source, onto: target, in: ids) else { return }
        move(IndexSet(integer: change.from), change.offset)
    }

    var body: some View {
        VStack(spacing: 0) {
            ForEach(items) { item in
                Divider().padding(.leading, 44)
                row(item, grip(for: item))
                    .onGeometryChange(for: CGRect.self) { [space] proxy in
                        proxy.frame(in: .named(space))
                    } action: { frames[item.id] = $0 }
                    .background {
                        if let drag, drag.source != item.id, target(at: drag.location) == item.id {
                            RoundedRectangle(cornerRadius: 10).fill(Color.accentColor.opacity(0.18))
                        }
                    }
                    .opacity(drag?.source == item.id ? 0.55 : 1)
            }
        }
        .coordinateSpace(name: space)
        .onChange(of: ids) { _, current in frames = frames.filter { current.contains($0.key) } }
    }

    private func grip(for item: Item) -> StopGrip? {
        guard items.count > 1, let index = ids.firstIndex(of: item.id) else { return nil }
        // Keep the model untouched during hover. GestureState resets even on system cancellation.
        let gesture = DragGesture(minimumDistance: 6, coordinateSpace: .named(space))
            .updating($drag) { value, state, _ in state = (item.id, value.location) }
            .onEnded { value in
                if let destination = target(at: value.location) { commit(item.id, destination) }
            }
        return StopGrip(
            title: title(item),
            up: index > 0 ? { commit(item.id, items[index - 1].id) } : nil,
            down: index + 1 < items.count ? { commit(item.id, items[index + 1].id) } : nil,
            gesture: AnyGesture(gesture)
        )
    }
}

struct StopGrip: View {
    let title: String
    let up: (() -> Void)?
    let down: (() -> Void)?
    let gesture: AnyGesture<DragGesture.Value>

    var body: some View {
        Menu {
            Button("Move Up", systemImage: "arrow.up") { up?() }.disabled(up == nil)
            Button("Move Down", systemImage: "arrow.down") { down?() }.disabled(down == nil)
        } label: {
            Image(systemName: "line.3.horizontal")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .frame(width: 32, height: 28)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("Reorder \(title)")
        .accessibilityHint("Drag to another stop or tap for move options")
        .highPriorityGesture(gesture)
    }
}
