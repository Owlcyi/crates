import CratesCore
import Foundation

/// A saved search open in one window: as stored (read against the library now) and as edited
/// here. Edits apply at once to the results but stay in this window until Save; Revert, or
/// closing the window, drops them (with a prompt: `UnsavedSearches`).
struct SavedSearchSession: Equatable {
    let id: Int64
    var name: String
    /// As stored, resolved against the library now.
    private(set) var saved: LibrarySearch
    private(set) var savedDescription: String?
    private(set) var savedSort: ResultSort
    /// Set when the stored criteria can't be read (made by a newer Crates, or damaged).
    private(set) var problem: SavedSearchQuery.DecodingProblem?

    /// As edited in this window.
    var search: LibrarySearch
    var description: String?
    var sort: ResultSort

    init(collection: LibraryCollection, resolved: ResolvedSavedSearch) {
        id = collection.id
        name = collection.name
        saved = resolved.search
        savedDescription = resolved.description
        savedSort = collection.sort ?? .newestFirst
        problem = resolved.problem
        search = saved
        description = savedDescription
        sort = savedSort
    }

    var isEdited: Bool {
        search != saved || normalized(description) != normalized(savedDescription) || sort != savedSort
    }

    /// The stored search changed (a Save, an Undo, the library changed under it): an unedited
    /// session follows it; an edited one keeps its edits, and Revert goes to the new state.
    mutating func storedChanged(collection: LibraryCollection, resolved: ResolvedSavedSearch) {
        let wasEdited = isEdited
        name = collection.name
        saved = resolved.search
        savedDescription = resolved.description
        savedSort = collection.sort ?? .newestFirst
        problem = resolved.problem
        if !wasEdited { revert() }
    }

    mutating func revert() {
        search = saved
        description = savedDescription
        sort = savedSort
    }

    private func normalized(_ text: String?) -> String {
        text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }
}
