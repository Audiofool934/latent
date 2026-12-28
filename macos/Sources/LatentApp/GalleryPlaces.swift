import Foundation
import LatentCore

/// Where the person was: enough to come back to the same photo, not only the same gallery.
struct GalleryPlace: Equatable {
    enum View: Equatable { case photos(GallerySource, PhotoFilters), sequences(folderID: String?) }

    var view: View
    var selectedID: Int?
    var selectedIDs: Set<Int> = []
    /// How many photos to load again so that the selected one is among them.
    var photoCount = 0
    var previewing = false
    var developing = false
    /// A finished search is shown again without asking the search engine twice.
    var searchID: String?
}

/// Positions of photos in the gallery on screen.
@MainActor protocol GalleryLayoutSource: AnyObject {
    /// The next photo above or below in the same column.
    func photo(above: Bool, from id: Int) -> Int?
    /// The photo about one screen away.
    func photo(pageUp: Bool, from id: Int) -> Int?
}

extension LibraryModel {
    private var currentPlace: GalleryPlace? {
        if showingSequences { return GalleryPlace(view: .sequences(folderID: selectedSequenceFolderID)) }
        guard !photos.isEmpty || !isLoading else { return nil }
        let index = photos.firstIndex { $0.id == selectedID }
        return GalleryPlace(view: .photos(source, searchFilters), selectedID: selectedID, selectedIDs: selectedIDs,
                            photoCount: index.map { $0 + 1 } ?? 0, previewing: previewPhoto != nil,
                            developing: developing, searchID: activeSearchHistoryID)
    }

    func rememberPlace(before next: GallerySource, filters: PhotoFilters?) {
        // Choosing the same gallery again is not a step.
        if !showingSequences, source == next || Self.sameSearch(source, next), filters == nil || filters == searchFilters { return }
        remember()
    }

    func rememberPlace(beforeSequences folderID: String?) {
        if showingSequences, selectedSequenceFolderID == folderID { return }
        remember()
    }

    private func remember() {
        guard let place = currentPlace else { return }
        backPlaces.append(place)
        if backPlaces.count > 50 { backPlaces.removeFirst() }
        forwardPlaces = []
    }

    var canGoBack: Bool { service.isConnected && !backPlaces.isEmpty }
    var canGoForward: Bool { service.isConnected && !forwardPlaces.isEmpty }

    func goBack() {
        guard canGoBack, let place = backPlaces.popLast() else { return }
        if let current = currentPlace { forwardPlaces.append(current) }
        show(place)
    }

    func goForward() {
        guard canGoForward, let place = forwardPlaces.popLast() else { return }
        if let current = currentPlace { backPlaces.append(current) }
        show(place)
    }

    private func show(_ place: GalleryPlace) {
        switch place.view {
        case .sequences(let folderID): showSequences(folderID: folderID, returning: true)
        case .photos(let source, let filters):
            navigate(to: source, filters: filters, cachedSearchID: place.searchID, returningTo: place)
        }
    }

    // MARK: Moving in the gallery

    /// Says why a key did nothing, and what comes next.
    func reportEdge(_ offset: Int) {
        guard !isPreviewPaging, !isLoading, !photos.isEmpty else { return }
        if previewScope != nil {
            showNotice(offset > 0 ? "Last of the selected photos" : "First of the selected photos")
        } else if neighboringPeriod(offset) != nil {
            showNotice(offset > 0 ? "Last photo here. Press ⌥→ for the next date." : "First photo here. Press ⌥← for the previous date.")
        } else { showNotice(offset > 0 ? "Last photo" : "First photo") }
    }

    func stepRow(up: Bool, extending: Bool = false) {
        guard previewPhoto == nil else { return }
        guard let selectedID else { stepPhoto(by: up ? -1 : 1); return }
        guard let id = galleryLayout?.photo(above: up, from: selectedID) else {
            if !up { loadMore() }
            return
        }
        selectPhoto(id, extending: extending)
    }

    func stepPage(up: Bool, extending: Bool = false) {
        guard previewPhoto == nil, let selectedID,
              let id = galleryLayout?.photo(pageUp: up, from: selectedID) else { return }
        selectPhoto(id, extending: extending)
    }

    func stepToEdge(first: Bool, extending: Bool = false) {
        guard let photo = first ? photos.first : photos.last else { return }
        if previewPhoto == nil { selectPhoto(photo.id, extending: extending) }
    }

    func selectAllPhotos() {
        guard previewPhoto == nil, !photos.isEmpty else { return }
        setSelection(Set(photos.map(\.id)), primary: selectedID)
        if nextOffset != nil {
            showNotice("Selected the \(photos.count.formatted()) loaded photos of \(total.formatted()). Scroll down to load more.")
        }
    }

    /// The date before or after the one on screen, at the same length: a day, a month, or a year.
    func neighboringPeriod(_ offset: Int) -> String? {
        guard let selectedDate, let summary else { return nil }
        let periods = Array(Set(summary.dates.map { String($0.captureDate.prefix(selectedDate.count)) })).sorted()
        guard let index = periods.firstIndex(of: selectedDate), periods.indices.contains(index + offset) else { return nil }
        return periods[index + offset]
    }

    func stepPeriod(by offset: Int) {
        guard selectedDate != nil else { return }
        guard let period = neighboringPeriod(offset) else {
            showNotice(offset > 0 ? "This is the latest date" : "This is the earliest date")
            return
        }
        navigate(to: .library(date: period))
    }

    // MARK: Quick filters

    var canShowOnly: Bool {
        guard service.isConnected, !showingSequences else { return false }
        return switch source {
        case .library, .starred, .importBatch, .search, .imageSearch, .similar: true
        case .sequence, .timelapse: false
        }
    }

    /// Narrows the gallery by flag or stars and keeps the selected photo when it still matches.
    func showOnly(flag: PhotoFlag? = nil, starred: Bool = false) {
        guard canShowOnly else { return }
        var filters = filtersForSearch
        filters.flag = flag?.rawValue
        filters.starred = starred ? "yes" : nil
        if starred { filters.ratingMin = nil }
        guard filters != searchFilters else { return }
        let next: GallerySource = if case .importBatch = source { source } else { isSemanticSearch ? source : .library(date: nil) }
        rememberPlace(before: next, filters: filters)
        navigate(to: next, preservingSelection: true, filters: filters)
    }
}
