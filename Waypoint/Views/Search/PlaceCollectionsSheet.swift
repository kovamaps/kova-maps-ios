import SwiftUI

private func copyForCollections(_ key: String.LocalizationValue) -> String {
    String(localized: key, table: "Collections")
}

struct CollectionsButton: View {
    var result: SearchResult? = nil
    var open: ((FavoritePlace) -> Void)? = nil
    @State private var showing = false

    var body: some View {
        Button {
            showing = true
        } label: {
            Label(result == nil ? copyForCollections("Collections") : copyForCollections("Save to collections"),
                  systemImage: result == nil ? "folder" : "folder.badge.plus")
                .frame(minHeight: 44)
        }
        .accessibilityIdentifier("placeCollections")
        .sheet(isPresented: $showing) {
            PlaceCollectionsSheet(place: result.map(FavoritePlace.init(collectionPlace:))) { place in
                showing = false
                open?(place)
            }
        }
    }
}

struct PlaceCollectionsSheet: View {
    let place: FavoritePlace?
    let open: (FavoritePlace) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var store = PlaceCollections(scope: .current)
    @State private var editing = false
    @State private var renameID: UUID?
    @State private var name = ""
    @State private var deleting: PlaceCollection?

    var body: some View {
        NavigationStack {
            List {
                if let place {
                    Section {
                        Text(place.title).font(.headline)
                        if !place.subtitle.isEmpty { Text(place.subtitle).foregroundStyle(.secondary) }
                    }
                }
                Section {
                    Button {
                        renameID = nil
                        name = ""
                        editing = true
                    } label: {
                        Label(copyForCollections("New collection"), systemImage: "plus.circle.fill")
                    }
                    ForEach(store.lists) { list in
                        if let place {
                            membership(list, place)
                        } else {
                            NavigationLink(value: list.id) {
                                Label(list.name, systemImage: "folder.fill")
                                    .badge(list.places.count)
                            }
                        }
                    }
                } footer: {
                    Text(copyForCollections("Only on this device. Collections stay separate from Favorites and do not sync."))
                }
                if store.lists.isEmpty {
                    ContentUnavailableView(copyForCollections("No collections yet"), systemImage: "folder",
                        description: Text(copyForCollections("Create a collection for a trip or places to try.")))
                }
            }
            .navigationTitle(copyForCollections("Collections"))
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(copyForCollections("Done")) { dismiss() }
                }
            }
            .navigationDestination(for: UUID.self) { id in
                if let list = store.lists.first(where: { $0.id == id }) {
                    detail(list)
                }
            }
        }
        .alert(renameID == nil ? copyForCollections("New collection") : copyForCollections("Rename collection"),
               isPresented: $editing) {
            TextField(copyForCollections("Collection name"), text: $name)
            Button(copyForCollections("Save")) { store.saveName(name, id: renameID, including: place) }
                .disabled(!store.validName(name, except: renameID))
            Button(copyForCollections("Cancel"), role: .cancel) {}
        } message: {
            Text(copyForCollections("Choose a unique name."))
        }
        .alert(copyForCollections("Collections unavailable"), isPresented: Binding(
            get: { store.unavailable }, set: { _ in })) {
            Button(copyForCollections("Close")) { dismiss() }
        } message: {
            Text(copyForCollections("Close and reopen collections. No changes were saved."))
        }
        .onReceive(NotificationCenter.default.publisher(for: UserDataScope.didChange)) { _ in dismiss() }
    }

    private func membership(_ list: PlaceCollection, _ place: FavoritePlace) -> some View {
        let member = list.member(place)
        return Toggle(list.name, isOn: Binding(
            get: { member != nil },
            set: { store.set(member ?? place, in: list.id, included: $0) }
        ))
    }

    private func detail(_ list: PlaceCollection) -> some View {
        List {
            Section {
                ForEach(list.places) { saved in
                    Button {
                        if store.isCurrent { open(saved) }
                    } label: {
                        HStack {
                            VStack(alignment: .leading) {
                                Text(saved.title).font(.headline)
                                if !saved.subtitle.isEmpty {
                                    Text(saved.subtitle).font(.subheadline).foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            Image(systemName: "map").accessibilityHidden(true)
                        }
                        .frame(minHeight: 44)
                    }
                    .accessibilityHint(copyForCollections("Open place for directions"))
                    .swipeActions(allowsFullSwipe: false) {
                        Button(copyForCollections("Remove"), role: .destructive) {
                            store.set(saved, in: list.id, included: false)
                        }
                    }
                }
                if list.places.isEmpty {
                    Text(copyForCollections("Open a place and tap Save to collections to add it here."))
                        .foregroundStyle(.secondary)
                }
            }
            Section {
                Button(copyForCollections("Rename collection")) {
                    renameID = list.id
                    name = list.name
                    editing = true
                }
                Button(copyForCollections("Delete collection"), role: .destructive) { deleting = list }
            }
        }
        .navigationTitle(list.name)
        .confirmationDialog(list.name, isPresented: Binding(
            get: { deleting != nil }, set: { if !$0 { deleting = nil } }), titleVisibility: .visible) {
            Button(copyForCollections("Delete collection"), role: .destructive) {
                store.delete(list.id)
                dismiss()
            }
            Button(copyForCollections("Cancel"), role: .cancel) {}
        } message: {
            Text(copyForCollections("This deletes only this collection. Other collections and Favorites stay unchanged."))
        }
    }
}
