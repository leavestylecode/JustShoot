import Foundation
import Combine

enum FilmTileSize: String, Codable, Sendable {
    case small, medium, large
}

struct FilmTileStyle: Equatable, Sendable {
    var showsTitle = true
    var showsSubtitle = true
    var size: FilmTileSize = .medium
    var roundedCorners = true

    var showsText: Bool { showsTitle || showsSubtitle }
    var cornerRadius: CGFloat { roundedCorners ? 10 : 0 }
}

/// Membership and ordering use stable IDs, independently of packaging-card variants.
struct FilmPagePreferences: Codable, Equatable, Sendable {
    // Index is the saved selectionVersion. Unversioned membership used the first lineup.
    private static let previousSelections: [[FilmPreset]] = [
        [.kodakPortra400, .kodakGold200, .fujiPro400H, .fujiC200, .kodakEktar100,
         .fujiRawVelvia, .ilfordHP5Plus400, .kodakTriX400, .fujiRawClassicChrome],
        [.kodakPortra400, .fujiRawVelvia, .fujiRawACROS, .fujiPro400H,
         .fujiRawClassicChrome, .fujiRawClassicNeg, .kodakKodachrome64, .kodakTriX400],
        [.kodakPortra400, .fujiRawVelvia, .fujiRawACROS, .fujiPro400H,
         .fujiRawClassicChrome, .fujiRawClassicNeg, .kodakKodachrome64, .kodakTriX400,
         .fujiProvia100F, .kodakGold200, .kodakEktar100]
    ]
    static let defaultPresets: [FilmPreset] = [
        .kodakPortra400, .fujiC200, .fujiRawACROS, .fujiPro400H,
        .fujiRawClassicChrome, .fujiRawClassicNeg, .kodakKodachrome64, .kodakTriX400,
        .fujiProvia100F, .kodakGold200, .kodakEktar100
    ]
    static let catalogPresets = defaultPresets + FilmPreset.allCases.filter {
        $0.selectablePreset == $0 && !defaultPresets.contains($0)
    }
    private static let legacyPresets: [FilmPreset] = [
        .fujiRawVelvia, .fujiRawASTIA, .fujiRawClassicChrome, .fujiRawClassicNeg,
        .fujiRawACROS, .fujiC200, .fujiPro400H, .fujiProvia100F, .kodakPortra400
    ]

    var tileStyle = FilmTileStyle()
    var addedPresetIDs = Set(defaultPresets.map(\.rawValue))
    var hiddenCustomLUTIDs: Set<String> = []
    var orderedFilmIDs: [String] = []

    init() {}

    private enum CodingKeys: String, CodingKey {
        case showsTitle, showsSubtitle, tileSize, roundedCorners
        case addedPresetIDs, hiddenPresetIDs, hiddenCustomLUTIDs, orderedFilmIDs, selectionVersion
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        tileStyle.showsTitle = try values.decodeIfPresent(Bool.self, forKey: .showsTitle) ?? true
        tileStyle.showsSubtitle = try values.decodeIfPresent(Bool.self, forKey: .showsSubtitle) ?? true
        tileStyle.size = (try? values.decode(FilmTileSize.self, forKey: .tileSize)) ?? .medium
        tileStyle.roundedCorners = (try? values.decode(Bool.self, forKey: .roundedCorners)) ?? true
        orderedFilmIDs = try values.decodeIfPresent([String].self, forKey: .orderedFilmIDs) ?? []
        hiddenCustomLUTIDs = try values.decodeIfPresent(Set<String>.self, forKey: .hiddenCustomLUTIDs) ?? []
        if let added = try values.decodeIfPresent(Set<String>.self, forKey: .addedPresetIDs) {
            addedPresetIDs = added
            let version = try values.decodeIfPresent(Int.self, forKey: .selectionVersion) ?? 0
            if Self.previousSelections.indices.contains(version) {
                let previousDefaults = Self.previousSelections[version].map(\.id)
                if orderedFilmIDs.isEmpty && added == Set(previousDefaults) {
                    addedPresetIDs = Set(Self.defaultPresets.map(\.id))
                } else {
                    // Preserve the old implicit order of selected films after any saved positions.
                    // The normalization below also removes IDs that already have a position.
                    orderedFilmIDs += (previousDefaults + FilmPreset.allCases.map(\.id)).filter(added.contains)
                }
            }
        } else {
            // The earliest format stored exclusions against its own nine-film catalog.
            let hidden = try values.decodeIfPresent(Set<String>.self, forKey: .hiddenPresetIDs) ?? []
            addedPresetIDs = Set(Self.legacyPresets.map(\.rawValue)).subtracting(hidden)
            let savedOrder = Set(orderedFilmIDs)
            orderedFilmIDs += Self.legacyPresets.map(\.rawValue).filter { !savedOrder.contains($0) }
        }
        // A hidden variant can still have a saved position. Prefer the first visible
        // variant's position so merging the pair preserves the order the user saw.
        let orderedSelections = Set(orderedFilmIDs.filter(addedPresetIDs.contains).compactMap(Self.catalogID))
        var seen = Set<String>()
        orderedFilmIDs = orderedFilmIDs.compactMap { id in
            guard let retained = Self.catalogID(id),
                  addedPresetIDs.contains(id) || !orderedSelections.contains(retained),
                  seen.insert(retained).inserted else { return nil }
            return retained
        }
        addedPresetIDs = Set(addedPresetIDs.compactMap(Self.catalogID))
    }

    private static func catalogID(_ id: String) -> String? {
        guard let preset = FilmPreset(rawValue: id) else { return id }
        return preset.selectablePreset?.id
    }

    func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(tileStyle.showsTitle, forKey: .showsTitle)
        try values.encode(tileStyle.showsSubtitle, forKey: .showsSubtitle)
        try values.encode(tileStyle.size, forKey: .tileSize)
        try values.encode(tileStyle.roundedCorners, forKey: .roundedCorners)
        try values.encode(addedPresetIDs, forKey: .addedPresetIDs)
        try values.encode(Self.previousSelections.count, forKey: .selectionVersion)
        if !hiddenCustomLUTIDs.isEmpty {
            try values.encode(hiddenCustomLUTIDs, forKey: .hiddenCustomLUTIDs)
        }
        try values.encode(orderedFilmIDs, forKey: .orderedFilmIDs)
    }

    func ordered(_ sources: [FilmSource]) -> [FilmSource] {
        var byID: [String: FilmSource] = [:]
        for source in sources { byID[source.id] = source }
        var seen = Set<String>()
        // Saved items keep their relative order; newly available films append in catalog order.
        return (orderedFilmIDs + Self.defaultPresets.map(\.rawValue) + sources.map(\.id)).compactMap { id in
            guard seen.insert(id).inserted else { return nil }
            return byID[id]
        }
    }

    func isVisible(_ source: FilmSource) -> Bool {
        switch source {
        case .preset(let preset):
            return preset.selectablePreset == preset && addedPresetIDs.contains(preset.id)
        case .custom(let id, _, _, _):
            return !hiddenCustomLUTIDs.contains(id.uuidString)
        }
    }

    var addedPresets: [FilmPreset] {
        Self.catalogPresets.filter { addedPresetIDs.contains($0.rawValue) }
    }

    func cameraSources(_ sources: [FilmSource], current: FilmSource) -> [FilmSource] {
        let visible = ordered(sources).filter(isVisible)
        // A film opened directly from the catalog remains selectable for this camera visit.
        guard let selection = current.selectableSource else { return visible }
        return visible.contains(where: { $0.id == selection.id }) ? visible : visible + [selection]
    }
}

@MainActor
final class FilmPageSettings: ObservableObject {
    static let shared = FilmPageSettings()
    @Published var preferences: FilmPagePreferences {
        didSet {
            guard preferences != oldValue,
                  let data = try? JSONEncoder().encode(preferences) else { return }
            defaults.set(data, forKey: Self.storageKey)
        }
    }

    static let storageKey = "films.page.v1"
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        preferences = defaults.data(forKey: Self.storageKey)
            .flatMap { try? JSONDecoder().decode(FilmPagePreferences.self, from: $0) } ?? FilmPagePreferences()
        // Freeze the initial selection and upgrade the old visibility payload once.
        if let data = try? JSONEncoder().encode(preferences) { defaults.set(data, forKey: Self.storageKey) }
    }

    func setVisible(_ preset: FilmPreset, _ visible: Bool) {
        guard let id = preset.selectablePreset?.id else { return }
        if visible { preferences.addedPresetIDs.insert(id) }
        else { preferences.addedPresetIDs.remove(id) }
    }

    func setCustomVisible(_ id: UUID, _ visible: Bool) {
        if visible { preferences.hiddenCustomLUTIDs.remove(id.uuidString) }
        else { preferences.hiddenCustomLUTIDs.insert(id.uuidString) }
    }

    func move(from offsets: IndexSet, to destination: Int, in sources: [FilmSource]) {
        var ids = preferences.ordered(sources).map(\.id)
        // Keep the ordering policy independent of SwiftUI's collection helpers.
        let moving = offsets.sorted().filter { ids.indices.contains($0) }
        guard !moving.isEmpty, (0...ids.count).contains(destination) else { return }
        let movedIDs = moving.map { ids[$0] }
        for index in moving.reversed() { ids.remove(at: index) }
        ids.insert(contentsOf: movedIDs, at: destination - moving.filter { $0 < destination }.count)
        preferences.orderedFilmIDs = ids
    }

    func removeCustomFilm(id: UUID) {
        preferences.orderedFilmIDs.removeAll { $0 == id.uuidString }
        preferences.hiddenCustomLUTIDs.remove(id.uuidString)
    }

    func resetOrder() {
        preferences.orderedFilmIDs = []
    }
}

extension FilmSource {
    var selectableSource: FilmSource? {
        if case .preset(let preset) = self { return preset.selectablePreset.map(FilmSource.preset) }
        return self
    }

    var filmPageTitle: String {
        if case .preset(let preset) = self { return preset.rawSimulation?.displayName ?? preset.displayName }
        return displayName
    }
}
