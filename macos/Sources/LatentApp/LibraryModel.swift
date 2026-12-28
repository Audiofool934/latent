import AppKit
import LatentCore
import Observation
import OSLog
import UniformTypeIdentifiers

private struct AcknowledgedAnnotation {
    let target: AnnotationTarget
    var rating: (revision: Int, value: Int?)?
    var caption: (revision: Int, value: String?)?
    var flag: (revision: Int, value: PhotoFlag?)?
}

@MainActor @Observable
final class LibraryModel {
    let client: LibraryClient
    let service: ServiceConnection
    let preferences: UserDefaults
    var summary: LibrarySummary?
    var photos: [Photo] = [] { didSet { photoIndex.invalidate() } }
    @ObservationIgnored private var photoIndex = PhotoIndex()
    @ObservationIgnored private let preloader = PreviewPreloader()
    var sequences: [PhotoSequence] = []
    var sequenceFolders: [SequenceFolder] = []
    var selectedSequenceFolderID: String?
    var expandedSequenceFolders: Set<String> = []
    var folderEditor: SequenceFolderDraft?
    var movingSequenceItem: SequenceMoveDraft?
    var organizationBusy = false
    let sequenceDrag = SequenceDragSession()
    @ObservationIgnored var organizationDataID: String?
    var activeSequence: PhotoSequence?
    var source: GallerySource = .library(date: nil) {
        // The result belongs to the photos that were on screen. An error stays until the user closes it.
        didSet { if source != oldValue { originalsDownload.dismissResult() } }
    }
    var showingSequences = false
    var selectedID: Int? {
        didSet {
            if let selectedID {
                if !selectedIDs.contains(selectedID) { selectedIDs = [selectedID] }
            } else { selectedIDs = [] }
        }
    }
    var selectedIDs: Set<Int> = []
    var selectionAnchor: Int?
    var batches: [EditingBatch] = []
    var showingEditing = false
    var showingTrash = false
    var trashSelection: PhotoTrashSelection?
    var trashBatches: [PhotoTrashBatch] = []
    var trashBusy = false
    var trashError: String?
    @ObservationIgnored private var trashDataID: String?
    @ObservationIgnored private var trashGeneration = 0
    var showingLocations = false
    var importsAfterLocations = false
    var showingImports = false
    var importTab = "imports"
    var photoImports: [PhotoImport] = []
    var embeddingRuns: [PhotoEmbeddingRun] = []
    var workflowBusy = false
    var workflowError: String?
    var embeddingReview: PhotoEmbeddingRun?
    var searchEngines: SearchEngineList?
    @ObservationIgnored var workflowDataID: String?
    @ObservationIgnored var workflowGeneration = 0
    var showingTimelapses = false
    var collapseTimelapses = false
    var timelapseGroups: [TimelapseGroup] = []
    var timelapseBusy = false
    var timelapseError: String?
    @ObservationIgnored var timelapseDataID: String?
    @ObservationIgnored var timelapseGeneration = 0
    var expandedPhotoTotal: Int?
    var timelapseReturnSource: GallerySource = .library(date: nil)
    var timelapseReturnFilters = PhotoFilters()
    var showingCurator = false
    var curatorPhoto: Photo?
    var curatorReport: CuratorReportResponse?
    var curatorLoading = false
    var curatorError: String?
    @ObservationIgnored var curatorDataID: String?
    @ObservationIgnored var curatorGeneration = 0
    @ObservationIgnored var curatorTask: Task<Void, Never>?
    var showingMotifs = false
    var motifClusterCount = 12
    var motifClusters: MotifClustersResponse?
    var motifsLoading = false
    var motifsError: String?
    @ObservationIgnored var motifsDataID: String?
    @ObservationIgnored var motifsGeneration = 0
    @ObservationIgnored var motifsTask: Task<Void, Never>?
    @ObservationIgnored var pendingSequenceEditorAfterSheet: SequenceDraft?
    @ObservationIgnored var pendingCuratorAfterMotifs: Photo?
    var locations: LibraryLocations?
    var locationsBusy = false
    var locationsError: String?
    var locationsNotice: String?
    @ObservationIgnored var locationsGeneration = 0
    var editingErrorMessage: String?
    var sequenceEditor: SequenceDraft?
    private var sequenceDrafts: [String: SequenceDraft] = [:]
    private var editingPolicies: [String: String] = [:]
    @ObservationIgnored private var libraryDataID: String?
    @ObservationIgnored private var editingDataID: String?
    @ObservationIgnored private var editingRevision = 0
    var editingBusy = false
    var openingBatchID: String?
    var previewPhoto: Photo? {
        didSet {
            guard oldValue?.id != previewPhoto?.id else { return }
            cancelPreviewNavigation()
            preloadPreviews(after: oldValue)
            if previewPhoto == nil {
                previewScope = nil
                previewZoom = .fit
                previewFocus = CGPoint(x: 0.5, y: 0.5)
            }
        }
    }
    var isPreviewPaging = false
    var showingPhotoInfo = false {
        didSet { preferences.set(showingPhotoInfo, forKey: "showingPhotoInfo") }
    }
    /// Downloads the full resolution of a cloud photo that stays on screen, so that 100% opens at once.
    var fetchesViewedOriginals: Bool {
        didSet { preferences.set(fetchesViewedOriginals, forKey: "fetchesViewedOriginals") }
    }
    let originalsDownload: OriginalsDownloadModel
    /// The selected RAW files, and those of them that are not on this Mac.
    private(set) var missingRAWFiles: (selection: [Int], missing: [Int])?
    /// Grows when a RAW file may have reached this Mac, so that the photo menu checks again.
    var rawFilesArrived = 0
    /// Outlives the preview for a moment, so that opening it again shows the photo at once.
    @ObservationIgnored let fullPictures = FullPictureStore()
    var photoInfoPositionReset = UUID()
    var showingPhotoCaption = false
    var previewPagingError: String?
    var searchText = ""
    var searchFilters = PhotoFilters()
    var searchOrder: PhotoSearchOrder
    var referenceImage: SearchReference?
    var searchHistory: [SearchHistoryEntry] = []
    var searchHistoryLoading = false
    var searchHistoryError: String?
    var searchQueryWasCached = false
    @ObservationIgnored var searchHistoryDataID: String?
    @ObservationIgnored var searchHistoryGeneration = 0
    @ObservationIgnored private(set) var activeSearchHistoryID: String?
    var isPreparingReference = false
    @ObservationIgnored private var referenceTask: Task<Void, Never>?
    @ObservationIgnored private var referenceRequest = UUID()
    var minimumColumnWidth: Double
    var isLoading = false
    var isPaging = false
    private var savingSequence = false
    var isSaving: Bool { savingSequence || organizationBusy || annotationQueue.isSaving }
    let annotationQueue: AnnotationQueue
    var edits = EditHistory()
    /// Earlier and later places for Back and Forward.
    var backPlaces: [GalleryPlace] = []
    var forwardPlaces: [GalleryPlace] = []
    /// The photos that paging stays within, when a preview opened on several selected photos.
    var previewScope: [Int]?
    var previewZoom = PreviewZoom.fit
    /// The zoom that shows the open photo at 100%. The preview sets it, because it knows its own size.
    var previewActualFactor = PreviewZoom.smallPhoto
    /// The spot in the photo at the center of the zoomed preview, in unit coordinates.
    @ObservationIgnored var previewFocus = CGPoint(x: 0.5, y: 0.5)
    var advancesAfterGrading: Bool {
        didSet { preferences.set(advancesAfterGrading, forKey: "advancesAfterGrading") }
    }
    var showingShortcuts = false
    /// The gallery on screen answers questions about positions, which the model does not know.
    @ObservationIgnored weak var galleryLayout: (any GalleryLayoutSource)?
    /// Photos to select once a reload brings them back.
    @ObservationIgnored private var revealAfterReload: Set<Int> = []
    var total = 0
    var nextOffset: Int?
    var errorMessage: String?
    var notice: String?
    var focusSearchRequest = UUID()
    var datasetID = UUID()
    var selectionRequest = UUID()

    @ObservationIgnored private var reloadingStarredAfterSave = false
    @ObservationIgnored private var annotationRevision = 0
    @ObservationIgnored private var photoReads: [UUID: Int] = [:]
    @ObservationIgnored private var acknowledgedAnnotations: [Int: AcknowledgedAnnotation] = [:]
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var navigationRevision = 0
    @ObservationIgnored var sequenceRevision = 0
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var pageTask: Task<Void, Never>?
    @ObservationIgnored private var pageErrorMessage: String?
    @ObservationIgnored private var previewMoveTask: Task<Void, Never>?
    @ObservationIgnored private var previewMoveID = UUID()
    @ObservationIgnored private var noticeTask: Task<Void, Never>?
    @ObservationIgnored private var starting = false
    @ObservationIgnored private let log = Logger(subsystem: "io.audiofool.Latent", category: "Library")

    init(client: LibraryClient, preferences: UserDefaults = .standard, service: ServiceConnection? = nil,
         annotationStore: any AnnotationDraftStore = MemoryAnnotationDraftStore()) {
        self.client = client
        let connection = service ?? ServiceConnection(client: client)
        self.service = connection
        annotationQueue = AnnotationQueue(client: client, service: connection, store: annotationStore)
        self.preferences = preferences
        advancesAfterGrading = preferences.bool(forKey: "advancesAfterGrading")
        originalsDownload = OriginalsDownloadModel(client: client)
        fetchesViewedOriginals = preferences.object(forKey: "fetchesViewedOriginals") as? Bool ?? true
        showingPhotoInfo = preferences.bool(forKey: "showingPhotoInfo")
        searchOrder = preferences.string(forKey: "searchOrder").flatMap(PhotoSearchOrder.init(rawValue:))
            ?? (preferences.bool(forKey: "moreVariety") ? .variety : .closest)
        let savedWidth = preferences.double(forKey: "minimumColumnWidth")
        minimumColumnWidth = savedWidth > 0 ? min(420, max(190, savedWidth)) : 224
        annotationQueue.didSave = { [weak self] updated, drained, rating, caption, flag in
            self?.annotationsSaved(updated, drained: drained, rating: rating, caption: caption, flag: flag)
        }
        originalsDownload.arrived = { [weak self] in self?.rawFilesArrived += 1 }
    }

    /// The place of a photo in `photos`. Use it instead of a search, because views ask often.
    func position(of id: Int) -> Int? { photoIndex.position(of: id, in: photos) }

    var selectedPhotos: [Photo] { selectedIDs.compactMap(position(of:)).sorted().map { photos[$0] } }
    var selectedPhoto: Photo? { selectedID.flatMap(position(of:)).map { photos[$0] } }

    /// The photos that paging reaches next, the likeliest first.
    @ObservationIgnored private(set) var previewNeighbours: [Photo] = []

    private func preloadPreviews(after last: Photo?) {
        // Several selected photos open as a set of their own, which paging stays within.
        let shown = previewScope?.compactMap(position(of:)).map { photos[$0] }
        func place(_ id: Int) -> Int? { shown.map { $0.firstIndex { $0.id == id } } ?? position(of: id) }
        guard let previewPhoto, let index = place(previewPhoto.id) else { previewNeighbours = []; preloader.stop(); return }
        let backwards = last.flatMap { place($0.id) }.map { $0 > index } ?? false
        previewNeighbours = PreviewPreloader.neighbours(of: index, in: shown ?? photos, backwards: backwards)
        preloader.show(previewPhoto, neighbours: previewNeighbours, client: client)
    }

    var isSemanticSearch: Bool {
        switch source { case .search, .imageSearch, .similar: true; default: false }
    }
    var libraryNavigationSelected: Bool {
        guard !showingSequences else { return false }
        switch source {
        case .library(let date): return date == nil
        case .search, .imageSearch, .similar: return true
        case .sequence, .starred, .timelapse, .importBatch: return false
        }
    }
    var selectedDate: String? { if case .library(let date) = source, !showingSequences { date } else { nil } }
    var workspaceWritable: Bool {
        service.isConnected && libraryDataID == service.identity?.dataId && summary?.workspace.writable == true
    }
    var years: [String] { Array(Set(summary?.dates.map(\.year) ?? [])).sorted(by: >) }

    var title: String {
        if showingSequences { return sequenceHierarchy.folders[selectedSequenceFolderID ?? ""]?.name ?? "Sequences" }
        switch source {
        case .library(let date): return date.map(PhotoFormatting.archivePeriod) ?? (searchFilters.isEmpty ? "Timeline" : "Filtered photos")
        case .starred: return "Starred"
        case .search: return "Search results"
        case .imageSearch: return "Image search"
        case .similar: return "Similar photos"
        case .sequence: return activeSequence?.name ?? "Sequence"
        case .timelapse: return "Time-lapse frames"
        case .importBatch(_, let name): return name
        }
    }

    var subtitle: String {
        if showingSequences { return sequenceFolderSummary(selectedSequenceFolderID) }
        if let previewScope, let id = previewPhoto?.id, let index = previewScope.firstIndex(of: id) {
            return "\(index + 1) of \(previewScope.count.formatted()) selected photos"
        }
        switch source {
        case .search, .imageSearch: return "\(total.formatted()) matches across your archive"
        case .similar(_, let name, _): return "\(total.formatted()) photos related to \(name)"
        case .sequence:
            if activeSequence?.smartFilters != nil {
                return nextOffset == nil ? "\(total.formatted()) photos" : "\(photos.count.formatted()) of \(total.formatted()) photos"
            }
            let missing = (activeSequence?.itemCount ?? total) - photos.count
            return missing > 0 ? "\(total) photos · \(missing) unavailable in this index" : "\(total.formatted()) photos"
        case .library, .starred, .timelapse, .importBatch:
            if let expandedPhotoTotal, expandedPhotoTotal > total {
                let shown = nextOffset == nil ? total.formatted() : "\(photos.count.formatted()) of \(total.formatted())"
                return "\(shown) items · \(expandedPhotoTotal.formatted()) photos"
            }
            return nextOffset == nil ? "\(total.formatted()) photos" : "\(photos.count.formatted()) of \(total.formatted()) photos"
        }
    }

    func start() async {
        guard !starting else { return }
        starting = true
        defer { starting = false }
        let reconnecting = summary != nil || navigationRevision > 0
        let startingNavigation = navigationRevision
        isLoading = true
        errorMessage = nil
        do {
            try await service.connect()
            try requireServiceConnection()
            let startingDataID = service.identity?.dataId
            sequenceRevision += 1
            let startingSequences = sequenceRevision
            async let library = client.library()
            async let saved = client.sequenceLibrary()
            let (libraryResult, sequenceResult) = try await (library, saved)
            try requireServiceConnection()
            guard service.identity?.dataId == startingDataID else {
                throw ServiceConnectionError("The library connection changed. Reconnect to load its current contents.")
            }
            summary = libraryResult
            // Places in another library lead nowhere here.
            if libraryDataID != startingDataID { backPlaces = []; forwardPlaces = [] }
            libraryDataID = startingDataID
            if let startingDataID {
                collapseTimelapses = preferences.bool(forKey: "collapseTimelapses.\(startingDataID)")
                if timelapseDataID != startingDataID { timelapseGroups = []; timelapseDataID = nil }
                if curatorDataID != startingDataID { curatorReport = nil; curatorDataID = nil }
                if motifsDataID != startingDataID { motifClusters = nil; motifsDataID = nil }
            }
            if sequenceRevision == startingSequences { applySequenceLibrary(sequenceResult, dataID: startingDataID) }
            // Loading sidebar metadata must not replace a choice made while it was pending.
            guard navigationRevision == startingNavigation else { return }
            if reconnecting {
                if showingSequences { isLoading = false }
                else { navigate(to: source, filters: searchFilters) }
                return
            }
            let initialQuery = ProcessInfo.processInfo.argument(after: "--initial-query")
            if let initialQuery {
                searchText = initialQuery
                submitSearch()
            } else {
                let requested = ProcessInfo.processInfo.argument(after: "--initial-date")
                    ?? preferences.string(forKey: "lastCaptureDate")
                let date = requested.flatMap { period in
                    [4, 7, 10].contains(period.count) && libraryResult.dates.contains { $0.captureDate.hasPrefix(period) }
                        ? period : nil
                } ?? libraryResult.dates.first?.captureDate
                navigate(to: .library(date: date))
            }
        } catch {
            if navigationRevision == startingNavigation { isLoading = false }
            if service.isConnected { present(error) }
        }
    }

    func navigate(to newSource: GallerySource, preservingSelection: Bool = false, retainingPhotos: Bool = false,
                  filters: PhotoFilters? = nil, cachedSearchID: String? = nil, returningTo place: GalleryPlace? = nil) {
        guard service.isConnected else { refresh(); return }
        if !preservingSelection, !retainingPhotos, place == nil { rememberPlace(before: newSource, filters: filters) }
        let reusableID = cachedSearchID ?? (Self.sameSearch(source, newSource) ? activeSearchHistoryID : nil)
        let searchDataID = service.identity?.dataId
        activeSearchHistoryID = nil
        searchQueryWasCached = false
        if let filters { searchFilters = filters }
        else if !preservingSelection {
            switch newSource { case .library, .starred, .sequence, .timelapse, .importBatch: searchFilters = .init(); default: break }
        }
        let requestFilters = searchFilters
        let requestCollapse = collapseTimelapses
        cancelPreviewNavigation()
        if !retainingPhotos { previewPhoto = nil; selectionAnchor = nil; revealAfterReload = [] }
        let previousSelection = preservingSelection ? selectedIDs : []
        let previousPrimary = preservingSelection ? selectedID : nil
        let previousOrder = preservingSelection ? photos.map(\.id) : []
        // Staying in place needs every page down to that place, not only the first one.
        let minimumCount = max(retainingPhotos ? photos.count : 0, place?.photoCount ?? 0)
        reloadingStarredAfterSave = retainingPhotos && newSource == .starred
        navigationRevision += 1
        generation += 1
        let requestGeneration = generation
        loadTask?.cancel()
        pageTask?.cancel()
        isPaging = false
        source = newSource
        showingSequences = false
        errorMessage = nil
        // A reload in place follows an action, whose result the person may still be reading.
        if !retainingPhotos { notice = nil }
        nextOffset = nil
        activeSequence = nil
        expandedPhotoTotal = nil
        if !retainingPhotos {
            photos = []
            selectedID = nil
            total = 0
            datasetID = UUID()
        }
        isLoading = true
        if case .library(let date) = newSource {
            preferences.set(date, forKey: "lastCaptureDate")
            searchText = ""
        }
        switch newSource {
        case .search(let query, let order): referenceImage = nil; searchText = query; searchOrder = order
        case .imageSearch(let reference, let query, let order):
            referenceImage = reference; searchText = query; searchOrder = order
        default: referenceImage = nil; searchText = ""
        }
        loadTask = Task {
            let read = beginPhotoRead()
            defer { finishPhotoRead(read) }
            let start = ContinuousClock.now
            do {
                try requireServiceConnection()
                var result: [Photo]
                var resultTotal: Int
                var followingOffset: Int?
                var expandedTotal: Int?
                var sequence: PhotoSequence?
                var completedSearch: SearchResults?
                switch newSource {
                case .library(let date):
                    try requireServiceConnection()
                    let page = try await client.photos(date: date, filters: requestFilters, collapseTimelapses: requestCollapse)
                    result = page.assets
                    resultTotal = page.total
                    followingOffset = page.nextOffset
                    expandedTotal = page.expandedTotal
                case .timelapse(let id):
                    let page = try await client.photos(date: nil, timelapseGroup: id)
                    result = page.assets
                    resultTotal = page.total
                    followingOffset = page.nextOffset
                case .importBatch(let id, _):
                    let page = try await client.photos(date: nil, filters: requestFilters, importID: id)
                    result = page.assets
                    resultTotal = page.total
                    followingOffset = page.nextOffset
                case .starred:
                    try requireServiceConnection()
                    let page = try await client.starred()
                    result = page.assets
                    resultTotal = page.total
                    followingOffset = page.nextOffset
                case .search(let query, let order):
                    try requireServiceConnection()
                    let response: SearchResults
                    if let reusableID, let searchDataID {
                        response = try await client.replaySearch(id: reusableID, filters: requestFilters, order: order, dataID: searchDataID)
                    } else { response = try await client.search(query, order: order, filters: requestFilters) }
                    completedSearch = response
                    result = response.results
                    resultTotal = response.total
                case .imageSearch(let reference, let query, let order):
                    try requireServiceConnection()
                    let response: SearchResults
                    if let reusableID, let searchDataID {
                        response = try await client.replaySearch(id: reusableID, filters: requestFilters, order: order, dataID: searchDataID)
                    } else { response = try await client.search(image: reference, query: query, order: order, filters: requestFilters) }
                    completedSearch = response
                    result = response.results
                    resultTotal = response.total
                case .similar(let id, _, let order):
                    try requireServiceConnection()
                    let response = try await client.similar(to: id, order: order, filters: requestFilters)
                    result = response.results
                    resultTotal = response.total
                case .sequence(let id):
                    try requireServiceConnection()
                    let response = try await client.sequence(id: id)
                    sequence = response
                    result = response.items?.compactMap(\.asset) ?? []
                    resultTotal = response.itemCount
                    followingOffset = response.nextOffset
                }
                let smartFilters = sequence?.smartFilters
                while result.count < minimumCount, let offset = followingOffset, isPaged(newSource, smart: smartFilters != nil) {
                    try Task.checkCancellation()
                    try requireServiceConnection()
                    let page = try await page(of: newSource, offset: offset, limit: 500, filters: smartFilters ?? requestFilters,
                                              collapse: requestCollapse)
                    guard !page.assets.isEmpty else { followingOffset = page.nextOffset; break }
                    let existing = Set(result.map(\.id))
                    result += page.assets.filter { !existing.contains($0.id) }
                    resultTotal = page.total
                    expandedTotal = page.expandedTotal
                    followingOffset = page.nextOffset
                }
                try Task.checkCancellation()
                guard generation == requestGeneration else { return }
                activeSearchHistoryID = completedSearch?.historyId
                searchQueryWasCached = completedSearch?.queryCached == true
                let previousSelection = retainingPhotos ? selectedIDs : place?.selectedIDs ?? previousSelection
                let previousPrimary = retainingPhotos ? selectedID : place?.selectedID ?? previousPrimary
                let previousOrder = retainingPhotos ? photos.map(\.id) : previousOrder
                photos = reconcilePhotoRead(result, read: read)
                total = resultTotal
                expandedPhotoTotal = expandedTotal
                nextOffset = newSource == .starred && annotationQueue.hasPendingEdits ? nil : followingOffset
                reloadingStarredAfterSave = false
                activeSequence = sequence
                let available = Set(result.map(\.id))
                let surviving = previousSelection.intersection(available)
                let revealed = revealAfterReload.intersection(available)
                revealAfterReload = []
                if !revealed.isEmpty {
                    select(revealed)
                } else if let previousPrimary, !available.contains(previousPrimary),
                          let index = previousOrder.firstIndex(of: previousPrimary) {
                    // The photo is gone, so its nearest neighbor takes over, within the selection if others remain.
                    let candidates = surviving.isEmpty ? available : surviving
                    let next = previousOrder.dropFirst(index + 1).first(where: candidates.contains)
                        ?? previousOrder.prefix(index).last(where: candidates.contains) ?? result.first?.id
                    if surviving.isEmpty { selectedID = next } else { setSelection(surviving, primary: next) }
                    selectionRequest = UUID()
                } else if !surviving.isEmpty {
                    setSelection(surviving, primary: previousPrimary)
                    if !retainingPhotos { selectionRequest = UUID() }
                } else {
                    selectedID = result.first?.id
                }
                if let scope = previewScope { previewScope = scope.filter(available.contains) }
                if let id = previewPhoto?.id {
                    previewPhoto = revealed.isEmpty ? photos.first(where: { $0.id == id }) ?? selectedPhoto : selectedPhoto
                }
                if let place {
                    selectionRequest = UUID()
                    // Only the photo that was open comes back in the preview, never its replacement.
                    if place.previewing, let photo = selectedPhoto, photo.id == place.selectedID {
                        previewPhoto = photo
                    }
                }
                isLoading = false
                log.info("Loaded \(result.count) photos in \(String(describing: start.duration(to: .now)), privacy: .public)")
            } catch {
                guard generation == requestGeneration, !Task.isCancelled else { return }
                isLoading = false
                present(error)
            }
        }
    }

    func submitSearch() {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty || referenceImage != nil else { navigate(to: .library(date: nil), filters: searchFilters); return }
        guard query.count <= 200 else {
            errorMessage = "Keep your search to 200 characters or fewer."
            return
        }
        if let referenceImage {
            if !query.isEmpty, summary?.embeddingIndex?.imageTextQueries == false {
                showNotice("Remove the words: this search engine matches by image only")
                return
            }
            navigate(to: .imageSearch(reference: referenceImage, query: query, order: searchOrder))
        } else {
            navigate(to: .search(query: query, order: searchOrder))
        }
    }

    static func sameSearch(_ first: GallerySource, _ second: GallerySource) -> Bool {
        switch (first, second) {
        case let (.search(a, _), .search(b, _)): a == b
        case let (.imageSearch(a, qa, _), .imageSearch(b, qb, _)): a.jpeg == b.jpeg && qa == qb
        default: false
        }
    }

    func replaySearch(_ entry: SearchHistoryEntry) {
        guard entry.reusable, let dataID = service.identity?.dataId, dataID == searchHistoryDataID else { return }
        referenceTask?.cancel()
        let request = UUID()
        referenceRequest = request
        let navigation = navigationRevision
        isPreparingReference = true
        errorMessage = nil
        referenceTask = Task {
            defer { if referenceRequest == request { isPreparingReference = false; referenceTask = nil } }
            do {
                let reference = try await client.searchHistoryReference(entry)
                try Task.checkCancellation()
                guard navigationRevision == navigation, referenceRequest == request,
                      service.identity?.dataId == dataID else { return }
                let destination: GallerySource = reference.map {
                    .imageSearch(reference: $0, query: entry.query, order: entry.order)
                } ?? .search(query: entry.query, order: entry.order)
                navigate(to: destination, filters: entry.filters, cachedSearchID: entry.id)
            } catch {
                if !Task.isCancelled, navigationRevision == navigation { errorMessage = error.localizedDescription }
            }
        }
    }

    func refreshSearchHistory() async {
        guard service.isConnected, let dataID = service.identity?.dataId else { return }
        searchHistoryGeneration += 1
        let generation = searchHistoryGeneration
        if searchHistoryDataID != dataID { searchHistory = [] }
        searchHistoryDataID = dataID
        searchHistoryLoading = true
        searchHistoryError = nil
        defer { if searchHistoryGeneration == generation { searchHistoryLoading = false } }
        do {
            let entries = try await client.searchHistory()
            guard generation == searchHistoryGeneration, service.identity?.dataId == dataID else { return }
            searchHistory = entries
        } catch {
            if generation == searchHistoryGeneration { searchHistoryError = error.localizedDescription }
        }
    }

    func removeSearchHistory(_ entry: SearchHistoryEntry) async {
        guard let dataID = service.identity?.dataId, dataID == searchHistoryDataID else { return }
        searchHistoryGeneration += 1
        searchHistoryLoading = false
        do {
            try await client.deleteSearchHistory(id: entry.id, dataID: dataID)
            guard service.identity?.dataId == dataID else { return }
            searchHistory.removeAll { $0.id == entry.id }
            if activeSearchHistoryID == entry.id { activeSearchHistoryID = nil }
        } catch {
            if service.identity?.dataId == dataID { searchHistoryError = error.localizedDescription }
        }
    }

    func setSearchOrder(_ order: PhotoSearchOrder) {
        searchOrder = order
        preferences.set(order.rawValue, forKey: "searchOrder")
        switch source {
        case .search(let query, _): navigate(to: .search(query: query, order: order))
        case .imageSearch(let reference, let query, _):
            navigate(to: .imageSearch(reference: reference, query: query, order: order))
        case .similar(let id, let name, _): navigate(to: .similar(id: id, name: name, order: order))
        default: break
        }
    }

    func chooseReferenceImage() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.title = "Search with an image"
        panel.prompt = "Search"
        panel.message = "Find photos across your archive. A small 512 px preview is sent to Gemini for this search."
        Task {
            let result: NSApplication.ModalResponse
            if let window = NSApp.keyWindow { result = await panel.beginSheetModal(for: window) }
            else { result = await panel.begin() }
            if result == .OK, let url = panel.url { loadReferenceImage(url) }
        }
    }

    func loadReferenceImage(_ url: URL) {
        referenceTask?.cancel()
        let request = UUID()
        referenceRequest = request
        let navigation = navigationRevision
        isPreparingReference = true
        errorMessage = nil
        referenceTask = Task {
            defer { if referenceRequest == request { isPreparingReference = false; referenceTask = nil } }
            do {
                let reference = try await Task.detached(priority: .userInitiated) { try ReferenceImageLoader.load(url) }.value
                try Task.checkCancellation()
                guard navigationRevision == navigation, referenceRequest == request else { return }
                referenceImage = reference
                submitSearch()
            } catch {
                if !Task.isCancelled, navigationRevision == navigation { errorMessage = error.localizedDescription }
            }
        }
    }

    func clearReferenceImage() {
        referenceRequest = UUID()
        referenceTask?.cancel()
        isPreparingReference = false
        referenceImage = nil
        submitSearch()
    }

    @discardableResult
    func loadMore() -> Task<Void, Never>? {
        guard service.isConnected, !isLoading else { return nil }
        guard isPaged(source, smart: activeSequence?.smartFilters != nil) else { return nil }
        if isPaging { return pageTask }
        guard let offset = nextOffset else { return nil }
        let requestSource = source
        let requestFilters = activeSequence?.smartFilters ?? searchFilters
        let requestCollapse = collapseTimelapses
        let requestGeneration = generation
        if let pageErrorMessage, errorMessage == pageErrorMessage { errorMessage = nil }
        pageErrorMessage = nil
        isPaging = true
        pageTask = Task {
            let read = beginPhotoRead()
            defer { finishPhotoRead(read) }
            do {
                try requireServiceConnection()
                let page = try await page(of: requestSource, offset: offset, filters: requestFilters, collapse: requestCollapse)
                try Task.checkCancellation()
                guard generation == requestGeneration else { return }
                let existing = Set(photos.map(\.id))
                photos.append(contentsOf: reconcilePhotoRead(page.assets, read: read).filter { !existing.contains($0.id) })
                total = page.total
                expandedPhotoTotal = page.expandedTotal
                nextOffset = page.nextOffset
                isPaging = false
            } catch {
                guard generation == requestGeneration, !Task.isCancelled else { return }
                isPaging = false
                present(error)
                pageErrorMessage = errorMessage
            }
        }
        return pageTask
    }

    private func isPaged(_ source: GallerySource, smart: Bool) -> Bool {
        switch source {
        case .library, .starred, .timelapse, .importBatch: true
        case .sequence: smart
        case .search, .imageSearch, .similar: false
        }
    }

    /// A later page of the photos in a gallery.
    private func page(of source: GallerySource, offset: Int, limit: Int = 250, filters: PhotoFilters,
                      collapse: Bool) async throws -> PhotoPage {
        switch source {
        case .starred: try await client.starred(offset: offset)
        case .library(let date):
            try await client.photos(date: date, offset: offset, limit: limit, filters: filters, collapseTimelapses: collapse)
        case .timelapse(let id):
            try await client.photos(date: nil, offset: offset, limit: limit, filters: filters, timelapseGroup: id)
        case .importBatch(let id, _):
            try await client.photos(date: nil, offset: offset, limit: limit, filters: filters, importID: id)
        case .sequence, .search, .imageSearch, .similar:
            try await client.photos(date: nil, offset: offset, limit: limit, filters: filters)
        }
    }

    func showSequences(folderID: String? = nil, returning: Bool = false) {
        guard service.isConnected else { return }
        if !returning { rememberPlace(beforeSequences: folderID) }
        cancelPreviewNavigation()
        navigationRevision += 1
        generation += 1
        loadTask?.cancel()
        pageTask?.cancel()
        isLoading = false
        isPaging = false
        showingSequences = true
        previewPhoto = nil
        selectedSequenceFolderID = folderID
        expandSequenceAncestors(of: folderID)
        selectedID = nil
        errorMessage = nil
        Task { await refreshSequences() }
    }

    func refresh() {
        if summary == nil || !service.isConnected { Task { await start() } }
        else {
            Task { await refreshCatalogSummary() }
            if showingSequences { Task { await refreshSequences() } }
            else { navigate(to: source, preservingSelection: true, retainingPhotos: true, filters: searchFilters) }
        }
    }

    /// Saved query vectors belong to one engine, so an active search is re-run fresh after a switch.
    func searchEngineChanged() async {
        activeSearchHistoryID = nil
        searchQueryWasCached = false
        await refreshCatalogSummary()
        await refreshSearchHistory()
        switch source {
        case .search, .imageSearch: navigate(to: source, preservingSelection: true, filters: searchFilters)
        default: break
        }
    }

    func refreshCatalogSummary() async {
        guard service.isConnected, let dataID = service.identity?.dataId else { return }
        do {
            let current = try await client.library()
            guard service.isConnected, service.identity?.dataId == dataID else { return }
            summary = current
        } catch { errorMessage = error.localizedDescription }
    }

    func serviceStateChanged() {
        guard !service.isConnected else { return }
        timelapseGeneration += 1
        timelapseBusy = false
        curatorGeneration += 1
        curatorTask?.cancel()
        curatorTask = nil
        curatorLoading = false
        motifsGeneration += 1
        motifsTask?.cancel()
        motifsTask = nil
        motifsLoading = false
        cancelPreviewNavigation()
        annotationQueue.connectionLost()
        editingRevision += 1
        generation += 1
        loadTask?.cancel()
        pageTask?.cancel()
        isLoading = false
        isPaging = false
    }

    func shutdownService() {
        service.shutdown()
        serviceStateChanged()
    }

    func findSimilar() {
        guard let selectedPhoto else { return }
        navigate(to: .similar(id: selectedPhoto.id, name: selectedPhoto.name))
    }

    func setSelection(_ ids: Set<Int>, primary: Int? = nil) {
        selectedIDs = ids
        selectedID = primary.flatMap { ids.contains($0) ? $0 : nil }
            ?? selectedID.flatMap { ids.contains($0) ? $0 : nil } ?? ids.compactMap(position(of:)).min().map { photos[$0].id }
    }

    func selectPhoto(_ id: Int, extending: Bool = false, toggling: Bool = false) {
        guard let index = position(of: id) else { return }
        if extending, let anchor = selectionAnchor ?? selectedID,
           let start = position(of: anchor) {
            let range = Set(photos[min(start, index)...max(start, index)].map(\.id))
            setSelection(toggling ? selectedIDs.union(range) : range, primary: id)
            selectionAnchor = anchor
        } else if toggling {
            var selection = selectedIDs
            if !selection.insert(id).inserted { selection.remove(id) }
            setSelection(selection, primary: id)
            selectionAnchor = id
        } else {
            setSelection([id], primary: id)
            selectionAnchor = id
        }
        selectionRequest = UUID()
    }

    func stepPhoto(by offset: Int, extending: Bool = false) {
        if previewPhoto != nil {
            if !canMovePreview(by: offset) { reportEdge(offset) } else { movePreview(by: offset) }
            return
        }
        guard let selectedID, let index = position(of: selectedID) else {
            if let photo = offset > 0 ? photos.first : photos.last { selectPhoto(photo.id) }
            return
        }
        guard photos.indices.contains(index + offset) else {
            if offset > 0, nextOffset != nil { loadMore() } else { reportEdge(offset) }
            return
        }
        selectPhoto(photos[index + offset].id, extending: extending)
    }

    /// Selects photos that are already in the gallery and brings them into view.
    func select(_ ids: Set<Int>) {
        setSelection(ids)
        selectionAnchor = selectedID
        selectionRequest = UUID()
    }

    /// An edit can move a photo in or out of these galleries.
    private var reloadsAfterEdits: Bool {
        source == .starred || activeSequence?.smartFilters != nil || !searchFilters.isEmpty
    }

    /// Shows the photos that an undo changed, in the preview when one of them was open there.
    func reveal(_ changed: [Photo]) {
        let ids = Set(changed.map(\.id))
        let visible = photos.filter { ids.contains($0.id) }
        guard visible.count == ids.count else {
            // A filter can hide the photo until the saved change brings it back.
            if reloadsAfterEdits { revealAfterReload = ids }
            return
        }
        if previewPhoto != nil {
            guard visible.count == 1, previewPhoto?.id != visible[0].id else { return }
            if previewScope?.contains(visible[0].id) == false { previewScope = nil }
            showInPreview(visible[0])
        } else if !visible.isEmpty { select(ids) }
    }

    func rateSelection(_ rating: Int) { annotate(ids: gradingPhotos.map(\.id), rating: rating) }

    /// The photos that an action applies to: the one in the preview, or the gallery selection.
    var gradingPhotos: [Photo] { previewPhoto.map { [$0] } ?? selectedPhotos }

    func flagSelection(_ action: PhotoFlag) {
        let before = gradingPhotos
        guard service.isConnected, !before.isEmpty else { return }
        for flag in [PhotoFlag.unmarked, .pick, .reject] {
            let photos = before.filter { photo in
                Self.nextFlag(current: photo.flag ?? .unmarked, action: action) == flag
            }
            if !photos.isEmpty { guard write(photos, flag: flag) else { return } }
        }
        // One key press is one undo step, also when it gives photos different flags.
        record(before) { .flag(before: $0, after: $1) }
    }

    static func nextFlag(current: PhotoFlag, action: PhotoFlag) -> PhotoFlag {
        switch action {
        case .pick: current == .pick ? .unmarked : .pick
        case .reject: current == .pick ? .unmarked : .reject
        case .unmarked: .unmarked
        }
    }

    func annotate(ids: [Int], rating: Int? = nil, caption: String? = nil, flag: PhotoFlag? = nil) {
        guard service.isConnected, !ids.isEmpty else { return }
        let selected = photos.filter { ids.contains($0.id) }
        guard selected.count == Set(ids).count else {
            errorMessage = "The selected photos are no longer visible. Select them again before saving."
            return
        }
        guard write(selected, rating: rating, caption: caption, flag: flag) else { return }
        if rating != nil { record(selected) { .rating(before: $0, after: $1) } }
        if caption != nil { record(selected) { .caption(before: $0, after: $1) } }
        if flag != nil { record(selected) { .flag(before: $0, after: $1) } }
    }

    /// Saves an edit and shows it at once. The photos do not have to be in the gallery.
    func write(_ targets: [Photo], rating: Int? = nil, caption: String? = nil, flag: PhotoFlag? = nil) -> Bool {
        guard annotationQueue.enqueue(photos: targets, rating: rating, caption: caption, flag: flag) else { return false }
        invalidateStarredPage()
        photos = annotationQueue.overlay(photos)
        if let previewPhoto { self.previewPhoto = annotationQueue.overlay([previewPhoto]).first }
        return true
    }

    /// Keeps the values from before an edit, and those that the edit gave.
    private func record(_ before: [Photo], _ change: ([Photo], [Photo]) -> EditStep.Change) {
        guard let dataID = service.identity?.dataId else { return }
        let after = annotationQueue.overlay(before)
        let changed = zip(before, after).filter {
            ($0.rating ?? 0) != ($1.rating ?? 0) || ($0.flag ?? .unmarked) != ($1.flag ?? .unmarked) || ($0.caption ?? "") != ($1.caption ?? "")
        }
        guard !changed.isEmpty else { return }
        edits.record(EditStep(change: change(changed.map(\.0), changed.map(\.1)), dataID: dataID))
    }

    /// Text typed for a photo is kept when the person moves on without pressing Return.
    func saveCaption(_ caption: String, for photo: Photo) {
        guard workspaceWritable, caption != (photo.caption ?? ""), write([photo], caption: caption) else { return }
        record([photo]) { .caption(before: $0, after: $1) }
    }

    func retryAnnotations() { annotationQueue.retry() }

    func discardAnnotations() {
        guard annotationQueue.discard() else { return }
        // Undo would bring back values that the library never saved.
        edits.clear()
        // The gallery still shows the discarded values, so it cannot stay in place.
        if showingSequences { refresh() } else { navigate(to: source, preservingSelection: true, filters: searchFilters) }
    }

    private func invalidateStarredPage() {
        guard source == .starred, !showingSequences else { return }
        pageTask?.cancel()
        isPaging = false
        nextOffset = nil
        if reloadingStarredAfterSave {
            generation += 1
            loadTask?.cancel()
            isLoading = false
            reloadingStarredAfterSave = false
        }
    }

    private func annotationsSaved(_ updated: [Photo], drained: Bool, rating: Bool, caption: Bool, flag: Bool) {
        annotationRevision += 1
        if !photoReads.isEmpty {
            for photo in updated {
                guard let target = try? AnnotationTarget(photo: photo) else { continue }
                var fields = acknowledgedAnnotations[photo.id].flatMap { $0.target == target ? $0 : nil }
                    ?? AcknowledgedAnnotation(target: target)
                if rating { fields.rating = (annotationRevision, photo.rating) }
                if caption { fields.caption = (annotationRevision, photo.caption) }
                if flag { fields.flag = (annotationRevision, photo.flag) }
                acknowledgedAnnotations[photo.id] = fields
            }
        }
        let byID = Dictionary(uniqueKeysWithValues: updated.map { ($0.id, $0) })
        photos = annotationQueue.overlay(photos.map { photo in
            guard let replacement = byID[photo.id], replacement.remotePath == photo.remotePath,
                  replacement.provider == photo.provider, replacement.fingerprint == photo.fingerprint else { return photo }
            var result = photo
            if rating { result.rating = replacement.rating }
            if caption { result.caption = replacement.caption }
            if flag { result.flag = replacement.flag }
            return result
        })
        if let previewPhoto, let updated = position(of: previewPhoto.id).map({ photos[$0] }) { self.previewPhoto = updated }
        invalidateStarredPage()
        if drained {
            if !showingSequences && reloadsAfterEdits {
                navigate(to: source, preservingSelection: true, retainingPhotos: true)
            }
            if sequences.contains(where: { $0.smartFilters != nil }) { Task { await refreshSequences() } }
        }
    }

    func beginEditing() {
        let ids = gradingPhotos.map(\.id)
        guard service.isConnected, !ids.isEmpty, !editingBusy,
              let dataID = service.identity?.dataId else { return }
        guard libraryDataID == nil || libraryDataID == dataID else {
            errorMessage = "These photos belong to another library. Reconnect there before editing."
            return
        }
        guard editingDataID == nil || editingDataID == dataID else {
            editingErrorMessage = "These editing batches belong to another library. Reconnect there before continuing."
            errorMessage = editingErrorMessage
            return
        }
        editingBusy = true
        editingRevision += 1
        let revision = editingRevision
        Task {
            defer { editingBusy = false }
            do {
                try requireServiceConnection()
                let batch = try await client.beginEditing(ids: ids, expectedDataID: dataID)
                guard service.isConnected, service.identity?.dataId == dataID, editingRevision == revision else { return }
                editingDataID = dataID
                batches.insert(batch, at: 0)
                openingBatchID = batch.id
                showingEditing = true
            } catch { present(error) }
        }
    }

    var canTrashSelection: Bool {
        workspaceWritable && !gradingPhotos.isEmpty && gradingPhotos.count <= 500
            && !trashBusy && !trashBatches.contains(where: \.transferring)
            && !annotationQueue.hasPendingEdits && !batches.contains(where: \.transferring)
    }

    func requestTrashSelection() {
        guard canTrashSelection, let dataID = service.identity?.dataId else { return }
        trashSelection = PhotoTrashSelection(photos: gradingPhotos, dataID: dataID)
    }

    func moveSelectionToTrash(_ selected: PhotoTrashSelection? = nil) {
        guard let selection = selected ?? trashSelection else { return }
        trashSelection = nil
        guard workspaceWritable, selection.dataID == service.identity?.dataId, !trashBusy else { return }
        trashBusy = true
        trashError = nil
        Task {
            defer { trashBusy = false }
            do {
                _ = try await client.trash(selection)
                guard service.identity?.dataId == selection.dataID else { return }
                await refreshTrash()
                await refreshAfterPhotoMove(dataID: selection.dataID)
                showNotice("Moving \(selection.photos.count) photos to Trash")
            } catch {
                guard service.identity?.dataId == selection.dataID else { return }
                trashError = error.localizedDescription
                showingTrash = true
                await refreshTrash()
            }
        }
    }

    func refreshTrash() async {
        guard service.isConnected, let dataID = service.identity?.dataId else { return }
        trashGeneration += 1
        let revision = trashGeneration
        do {
            let updated = try await client.trashBatches()
            guard service.identity?.dataId == dataID, trashGeneration == revision else { return }
            let old = Dictionary(uniqueKeysWithValues: trashBatches.map { ($0.id, $0.status) })
            let changed = trashDataID == dataID && updated.contains { old[$0.id] != $0.status && !$0.transferring }
            trashDataID = dataID
            trashBatches = updated
            if changed { await refreshAfterPhotoMove(dataID: dataID) }
        } catch {
            if showingTrash, trashGeneration == revision { trashError = error.localizedDescription }
        }
    }

    private func refreshAfterPhotoMove(dataID: String) async {
        guard service.identity?.dataId == dataID else { return }
        do {
            let result = try await client.library()
            guard service.identity?.dataId == dataID else { return }
            summary = result
            await refreshSequences()
            if !showingSequences {
                navigate(to: source, preservingSelection: true, retainingPhotos: true, filters: searchFilters)
            }
        } catch { trashError = error.localizedDescription }
    }

    func restoreTrash(_ batch: PhotoTrashBatch, restore: Bool = true) {
        guard workspaceWritable, !trashBusy, let dataID = service.identity?.dataId, trashDataID == dataID else { return }
        trashBusy = true
        trashError = nil
        Task {
            defer { trashBusy = false }
            do {
                _ = try await client.trashAction(id: batch.id, restore: restore, dataID: dataID)
                guard service.identity?.dataId == dataID else { return }
                await refreshTrash()
            } catch {
                if service.identity?.dataId == dataID { trashError = error.localizedDescription }
            }
        }
    }

    func monitorTrash() async {
        while !Task.isCancelled {
            if service.isConnected { await refreshTrash() }
            do { try await Task.sleep(for: .seconds(trashBatches.contains(where: \.transferring) ? 1 : 5)) }
            catch { return }
        }
    }

    func monitorEditing() async {
        while !Task.isCancelled {
            if service.isConnected { await refreshEditing(clearError: false) }
            do { try await Task.sleep(for: .seconds(batches.contains(where: \.transferring) ? 1 : 5)) }
            catch { return }
        }
    }

    func refreshEditing(clearError: Bool = true) async {
        guard service.isConnected, !editingBusy, let dataID = service.identity?.dataId else { return }
        editingRevision += 1
        let revision = editingRevision
        do {
            let current = try await client.editingBatches()
            guard service.isConnected, service.identity?.dataId == dataID, editingRevision == revision else { return }
            batches = current
            editingDataID = dataID
            if clearError { editingErrorMessage = nil }
            if let id = openingBatchID, let batch = batches.first(where: { $0.id == id }) {
                if batch.status == "ready" {
                    openingBatchID = nil
                    openInPhotoLab(batch)
                } else if ["needs_attention", "interrupted"].contains(batch.status) { openingBatchID = nil }
            }
        } catch {
            guard editingRevision == revision else { return }
            if showingEditing { editingErrorMessage = error.localizedDescription }
        }
    }

    private func policyKey(_ batch: EditingBatch) -> String {
        [editingDataID ?? libraryDataID ?? service.identity?.dataId ?? "", batch.id, batch.uploadDestination ?? ""].joined(separator: "\u{0}")
    }

    func editingPolicy(for batch: EditingBatch) -> String { editingPolicies[policyKey(batch)] ?? "" }
    func setEditingPolicy(_ value: String, for batch: EditingBatch) { editingPolicies[policyKey(batch)] = value }

    func editAction(_ batch: EditingBatch, action: String, policy: String? = nil, exports: [ExportSelection]? = nil) {
        guard !editingBusy else { return }
        guard service.isConnected, let dataID = service.identity?.dataId else {
            editingErrorMessage = "Reconnect to the library, then check this editing batch."
            errorMessage = editingErrorMessage
            return
        }
        guard editingDataID == nil || editingDataID == dataID else {
            editingErrorMessage = "These editing batches belong to another library. Reconnect there before continuing."
            return
        }
        editingBusy = true
        editingErrorMessage = nil
        editingRevision += 1
        let revision = editingRevision
        Task {
            defer { editingBusy = false }
            do {
                let current = try await client.editingBatch(id: batch.id)
                try requireServiceConnection()
                guard service.identity?.dataId == dataID, editingRevision == revision else {
                    throw ServiceConnectionError("The library connection changed. Reconnect and check the batch status.")
                }
                guard current.id == batch.id else { throw LibraryError.invalidResponse }
                replaceEditingBatch(current, dataID: dataID)
                guard let expected = batch.updatedAt, current.updatedAt == expected,
                      current.uploadDestination == batch.uploadDestination else {
                    throw ServiceConnectionError("This batch changed. Its current status is shown; review it before choosing an action again.")
                }
                if action == "finish", !batch.usesFolderOutput, !["keep_exports", "clear_batch"].contains(policy ?? "") {
                    throw ServiceConnectionError("Choose which local files to keep before uploading.")
                }
                let updated = try await client.editingAction(id: batch.id, action: action, policy: policy,
                    expectedDataID: dataID, expectedUpdatedAt: expected, exports: exports)
                guard updated.id == batch.id else { throw LibraryError.invalidResponse }
                guard service.isConnected, service.identity?.dataId == dataID, editingRevision == revision else {
                    throw ServiceConnectionError("Check this batch after reconnecting to confirm its status.")
                }
                replaceEditingBatch(updated, dataID: dataID)
            } catch {
                editingErrorMessage = error.localizedDescription
            }
        }
    }

    private func replaceEditingBatch(_ batch: EditingBatch, dataID: String) {
        editingDataID = dataID
        if let index = batches.firstIndex(where: { $0.id == batch.id }) { batches[index] = batch }
        else { batches.append(batch) }
    }

    func openInPhotoLab(_ batch: EditingBatch) {
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.dxo.PhotoLab10") else {
            errorMessage = "DxO PhotoLab 10 is not installed. Your downloaded RAWs are available in the editing folder."
            return
        }
        let folder = URL(fileURLWithPath: batch.folder, isDirectory: true)
        let urls = batch.items.map { folder.appendingPathComponent($0.localPath) }
        guard urls.allSatisfy({ FileManager.default.fileExists(atPath: $0.path) }) else {
            errorMessage = "Some working RAWs are missing. Open the editing folder to check the batch."
            return
        }
        Task {
            // PhotoLab registers public.folder as an editable document. Opening
            // the folder selects the batch in its browser; individual RAW open
            // events can leave its previous source and filmstrip unchanged.
            do { _ = try await NSWorkspace.shared.open([folder], withApplicationAt: app, configuration: .init()) }
            catch { present(error) }
        }
    }

    func previewSelection() {
        guard service.isConnected, let photo = selectedPhoto else { return }
        if let group = photo.timelapse { openTimelapse(group.id); return }
        if selectedIDs.count > 1 {
            // Several selected photos open as a set to page through, and stay selected afterwards.
            previewScope = selectedPhotos.map(\.id)
            selectionRequest = UUID()
        } else { selectPhoto(photo.id) }
        previewPhoto = photo
    }

    private func showInPreview(_ photo: Photo) {
        previewPhoto = photo
        if let previewScope {
            setSelection(Set(previewScope), primary: photo.id)
            selectionRequest = UUID()
        } else { selectPhoto(photo.id) }
    }

    var selectedRAWPhotos: [Photo] { gradingPhotos.filter(\.isRAW) }

    var canDownloadSelection: Bool {
        service.isConnected && (1...OriginalsDownloadModel.maximum).contains(selectedRAWPhotos.count)
    }

    /// Finds which of the selected RAW files still need a download.
    func checkSelectedRAWFiles() async {
        let ids = selectedRAWPhotos.map(\.id)
        if missingRAWFiles?.selection != ids { missingRAWFiles = nil }
        guard canDownloadSelection, let states = try? await client.originals(ids), !Task.isCancelled else { return }
        missingRAWFiles = (ids, states.filter { $0.originalIsLocal != true }.map(\.assetId))
    }

    var downloadSelectionTitle: String {
        let ids = selectedRAWPhotos.map(\.id)
        guard let known = missingRAWFiles, known.selection == ids, !ids.isEmpty else { return "Download RAW to this Mac" }
        if known.missing.isEmpty { return ids.count == 1 ? "RAW is on this Mac" : "All \(ids.count) RAW files are on this Mac" }
        return ids.count == 1 ? "Download RAW to this Mac"
            : "Download \(known.missing.count) RAW \(known.missing.count == 1 ? "file" : "files") to this Mac"
    }

    var selectedRAWFilesAreLocal: Bool {
        missingRAWFiles.map { $0.missing.isEmpty && $0.selection == selectedRAWPhotos.map(\.id) } ?? false
    }

    /// Copies the selected RAW files from the cloud to this Mac before the user needs them.
    func downloadSelection() {
        guard canDownloadSelection, let dataID = service.identity?.dataId else { return }
        let ids = selectedRAWPhotos.map(\.id)
        Task {
            // A file can arrive after the menu opened, and one on a disk of this Mac needs no copy.
            await checkSelectedRAWFiles()
            let missing = missingRAWFiles.flatMap { $0.selection == ids ? $0.missing : nil } ?? ids
            if missing.isEmpty { showNotice(downloadSelectionTitle) } else { originalsDownload.start(missing, dataID: dataID) }
        }
    }

    func togglePreview() {
        if previewPhoto != nil { previewPhoto = nil } else { previewSelection() }
    }

    func canMovePreview(by offset: Int) -> Bool {
        guard !isPreviewPaging, [-1, 1].contains(offset), let id = previewPhoto?.id else { return false }
        if let previewScope {
            return previewScope.firstIndex(of: id).map { previewScope.indices.contains($0 + offset) } ?? false
        }
        guard let index = position(of: id) else { return false }
        if photos.indices.contains(index + offset) { return true }
        guard offset == 1, index == photos.count - 1, nextOffset != nil,
              service.isConnected, !isLoading else { return false }
        return isPaged(source, smart: activeSequence?.smartFilters != nil)
    }

    func movePreview(by offset: Int) {
        guard canMovePreview(by: offset), let anchor = previewPhoto?.id else { return }
        if let previewScope {
            guard let index = previewScope.firstIndex(of: anchor),
                  let photo = position(of: previewScope[index + offset]).map({ photos[$0] }) else { return }
            showInPreview(photo)
            return
        }
        guard let index = position(of: anchor) else { return }
        previewPagingError = nil
        if photos.indices.contains(index + offset) {
            showInPreview(photos[index + offset])
            return
        }
        guard let page = loadMore() else { return }
        let requestID = UUID()
        let requestGeneration = generation
        let dataID = service.identity?.dataId
        previewMoveID = requestID
        isPreviewPaging = true
        previewMoveTask = Task {
            defer {
                if previewMoveID == requestID {
                    isPreviewPaging = false
                    previewMoveTask = nil
                }
            }
            await page.value
            guard !Task.isCancelled, previewMoveID == requestID,
                  generation == requestGeneration, previewPhoto?.id == anchor,
                  service.isConnected, service.identity?.dataId == dataID else { return }
            guard !page.isCancelled else {
                previewPagingError = "The photo order changed. Close this preview and choose a photo again."
                return
            }
            if let pageErrorMessage {
                previewPagingError = pageErrorMessage
                return
            }
            // The gallery may have changed positions while loading; resolve the anchor again.
            guard let current = position(of: anchor),
                  photos.indices.contains(current + 1) else {
                previewPagingError = nextOffset == nil
                    ? "You have reached the end of these results."
                    : "The next page did not contain another photo. Retry to continue."
                return
            }
            showInPreview(photos[current + 1])
        }
    }

    private func cancelPreviewNavigation() {
        previewMoveID = UUID()
        previewMoveTask?.cancel()
        previewMoveTask = nil
        isPreviewPaging = false
        previewPagingError = nil
    }

    func resizeThumbnails(by delta: Double) {
        resizeThumbnails(to: minimumColumnWidth + delta)
    }

    func resizeThumbnails(to width: Double) {
        minimumColumnWidth = min(420, max(190, width))
        preferences.set(minimumColumnWidth, forKey: "minimumColumnWidth")
    }

    func addSelected(to sequence: PhotoSequence) {
        add(gradingPhotos, to: sequence)
    }

    func add(_ selected: [Photo], to sequence: PhotoSequence) {
        guard workspaceWritable, sequence.smartFilters == nil, let dataID = service.identity?.dataId, !selected.isEmpty, !isSaving else { return }
        savingSequence = true
        Task {
            defer { savingSequence = false }
            do {
                try requireServiceConnection()
                var remaining = selected[...]
                var added = 0
                while !remaining.isEmpty {
                    guard workspaceWritable, service.identity?.dataId == dataID else {
                        throw ServiceConnectionError("The library changed before all photos were added. Reconnect and retry.")
                    }
                    var batch = Array(remaining.prefix(100))
                    var expected = AnnotationExpectation(dataID: dataID, assets: try batch.map(AnnotationTarget.init(photo:)))
                    while try client.sequenceAdditionSize(photoIDs: batch.map(\.id), expected: expected) > 64 * 1024 {
                        guard batch.count > 1 else { throw ServiceConnectionError("A photo reference exceeds the request size limit.") }
                        batch = Array(batch.prefix(batch.count / 2))
                        expected = AnnotationExpectation(dataID: dataID, assets: try batch.map(AnnotationTarget.init(photo:)))
                    }
                    let result = try await client.add(photoIDs: batch.map(\.id), to: sequence.id, expected: expected)
                    added += result.added ?? 0
                    remaining = remaining.dropFirst(batch.count)
                }
                await refreshSequences()
                showNotice(added == 0 ? "Already in \(sequence.name)"
                           : "Added \(added == 1 ? "1 photo" : "\(added.formatted()) photos") to \(sequence.name)")
            } catch { present(error) }
        }
    }

    var pendingSequenceDrafts: [SequenceDraft] {
        sequenceDrafts.values.filter { !$0.completed }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func sequenceDraft(editing: PhotoSequence? = nil, adding: Photo? = nil) -> SequenceDraft {
        sequenceDraft(editing: editing, addingPhotos: adding.map { [$0] } ?? [])
    }

    func sequenceDraft(editing: PhotoSequence? = nil, addingPhotos: [Photo], folderID: String? = nil,
                       sourceDataID: String? = nil) -> SequenceDraft {
        let identities = addingPhotos.map { "\($0.provider ?? ""):\($0.remotePath)" }
        let key = editing.map { "sequence:\($0.id)" }
            ?? ((identities.isEmpty ? "new" : "photos:" + identities.joined(separator: "\n")) + (folderID.map { "\nfolder:\($0)" } ?? ""))
        if let draft = sequenceDrafts[key] { return draft }
        // Retained source objects belong to the library that supplied the view,
        // even if a new connection is ready before its metadata has loaded.
        let dataID = sourceDataID
            ?? (editing != nil || !addingPhotos.isEmpty || folderID != nil ? libraryDataID : service.identity?.dataId ?? libraryDataID)
        let draft = SequenceDraft(key: key, endpoint: client.baseURL,
            dataID: dataID, editing: editing, adding: addingPhotos, folderID: folderID)
        sequenceDrafts[key] = draft
        return draft
    }

    func openSequenceEditor(editing: PhotoSequence? = nil, adding: Photo? = nil) {
        sequenceEditor = sequenceDraft(editing: editing, addingPhotos: adding.map { [$0] } ?? [],
            folderID: showingSequences ? selectedSequenceFolderID : nil)
    }

    func newSequence(in folderID: String?) {
        sequenceEditor = sequenceDraft(addingPhotos: [], folderID: folderID)
    }

    func retainSmartSequenceDraft(_ draft: SequenceDraft) {
        sequenceDrafts[draft.key] = draft
        sequenceEditor = draft
    }

    func openSequenceEditorForSelection() {
        sequenceEditor = sequenceDraft(addingPhotos: gradingPhotos)
    }

    func discardSequenceDraft(_ draft: SequenceDraft) {
        guard !draft.isSaving else { return }
        if sequenceDrafts[draft.key]?.id == draft.id { sequenceDrafts.removeValue(forKey: draft.key) }
        if sequenceEditor?.id == draft.id { sequenceEditor = nil }
    }

    func forgetDeletedSequence(_ id: String, dataID: String) {
        for draft in Array(sequenceDrafts.values) where draft.dataID == dataID && draft.confirmed?.id == id {
            discardSequenceDraft(draft)
        }
        if movingSequenceItem?.item.id == "sequence:\(id)" { movingSequenceItem = nil }
        if activeSequence?.id == id { activeSequence = nil }
    }

    func reconnectSheets() async {
        await start()
        if service.isConnected, showingEditing { await refreshEditing() }
        if service.isConnected, showingMotifs { await loadMotifs() }
        if service.isConnected, showingCurator, let photo = curatorPhoto { await loadCuratorReport(for: photo) }
    }

    // Retained for non-sheet callers; the same draft makes partial-save retries safe.
    func saveSequence(name: String, note: String, editing: PhotoSequence?, adding photo: Photo?) async -> Bool {
        let draft = sequenceDraft(editing: editing, adding: photo)
        guard !draft.isSaving else { return false }
        draft.name = name
        draft.note = note
        let saved = await saveSequence(draft)
        if !saved, let message = draft.errorMessage { errorMessage = message }
        return saved
    }

    func saveSequence(_ draft: SequenceDraft) async -> Bool {
        guard !draft.isSaving, !savingSequence, !organizationBusy else { return false }
        if draft.completed { return true }
        guard service.isConnected else {
            draft.errorMessage = "Reconnect to the library, then save this draft."
            return false
        }
        let name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let note = draft.note
        guard !name.isEmpty, name.unicodeScalars.count <= 120, note.unicodeScalars.count <= 10_000 else {
            draft.errorMessage = "Use a name of 1–120 characters and a note of at most 10,000 characters."
            return false
        }
        draft.isSaving = true
        savingSequence = true
        draft.errorMessage = nil
        defer { draft.isSaving = false; savingSequence = false }
        do {
            let dataID = try requireDraftLibrary(draft)
            if draft.editing == nil, draft.creationFields == nil {
                draft.creationFields = (name, note)
                draft.baselineName = name
                draft.baselineNote = note
            }
            draft.needsNameWrite = draft.needsNameWrite || name != draft.baselineName
            draft.needsNoteWrite = draft.needsNoteWrite || note != draft.baselineNote
            if draft.confirmed == nil {
                // Keep the identifier stable, but allow corrections after rejection.
                // The server leaves an existing creation untouched on replay.
                let created = try await client.createSequence(name: name, note: note,
                    sequenceID: draft.creationID, expectedDataID: dataID, folderID: draft.folderID, smartFilters: draft.smartFilters)
                guard created.id == draft.creationID else { throw LibraryError.invalidResponse }
                draft.confirmed = created
            }
            if draft.editing == nil, draft.confirmed?.folderId != draft.folderID {
                _ = try requireDraftLibrary(draft)
                draft.confirmed = try await client.moveSequence(id: draft.confirmed!.id,
                    to: draft.folderID, expectedDataID: dataID)
            }
            if draft.needsNameWrite || draft.needsNoteWrite || draft.smartFilters != draft.confirmed?.smartFilters {
                _ = try requireDraftLibrary(draft)
                let updated = try await client.updateSequence(id: draft.confirmed!.id,
                    name: draft.needsNameWrite ? name : nil, note: draft.needsNoteWrite ? note : nil,
                    expectedDataID: dataID, smartFilters: draft.smartFilters)
                guard updated.id == draft.confirmed!.id else { throw LibraryError.invalidResponse }
                draft.confirmed = updated
                if draft.needsNameWrite { draft.baselineName = name }
                if draft.needsNoteWrite { draft.baselineNote = note }
                draft.needsNameWrite = false
                draft.needsNoteWrite = false
            }
            // Keep the original ordered selection across dismissal and partial-save retries.
            // Replaying an accepted chunk is idempotent in the workspace store.
            var remaining = draft.adding[...]
            while !remaining.isEmpty {
                _ = try requireDraftLibrary(draft)
                var batch = Array(remaining.prefix(100))
                var expected = AnnotationExpectation(dataID: dataID, assets: try batch.map(AnnotationTarget.init(photo:)))
                while try client.sequenceAdditionSize(photoIDs: batch.map(\.id), expected: expected) > 64 * 1024 {
                    guard batch.count > 1 else { throw ServiceConnectionError("A photo reference exceeds the request size limit.") }
                    batch = Array(batch.prefix(batch.count / 2))
                    expected = AnnotationExpectation(dataID: dataID, assets: try batch.map(AnnotationTarget.init(photo:)))
                }
                let result = try await client.add(photoIDs: batch.map(\.id), to: draft.confirmed!.id, expected: expected).sequence
                guard result.id == draft.confirmed!.id else { throw LibraryError.invalidResponse }
                draft.confirmed = result
                remaining = remaining.dropFirst(batch.count)
            }
            let result = draft.confirmed!
            draft.completed = true
            if sequenceDrafts[draft.key]?.id == draft.id { sequenceDrafts.removeValue(forKey: draft.key) }
            if sequenceEditor?.id == draft.id { sequenceEditor = nil }
            if case .sequence(let id) = source, id == result.id {
                activeSequence = result
                if result.smartFilters != nil { navigate(to: source, preservingSelection: true) }
            }
            await refreshSequences()
            showNotice(draft.editing == nil ? "Created \(result.name)" : "Saved \(result.name)")
            return true
        } catch {
            draft.errorMessage = "Could not save this sequence. \(error.localizedDescription) The draft is kept while Latent is open."
            return false
        }
    }

    private func requireDraftLibrary(_ draft: SequenceDraft) throws -> String {
        try requireServiceConnection()
        guard let current = service.identity?.dataId, draft.endpoint == client.baseURL else {
            throw ServiceConnectionError("Reconnect to the library that owns this draft.")
        }
        if let expected = draft.dataID, expected != current {
            throw ServiceConnectionError("This draft belongs to another library. Reconnect there or discard this draft.")
        }
        if draft.dataID == nil, draft.editing != nil || !draft.adding.isEmpty {
            throw ServiceConnectionError("Reconnect and reopen the source sequence or photo before saving.")
        }
        draft.dataID = current
        return current
    }

    func moveSelected(by delta: Int) {
        guard service.isConnected, let sequence = activeSequence, let items = sequence.items,
              let index = items.firstIndex(where: { $0.asset?.id == selectedID }),
              items.indices.contains(index + delta), !isSaving else { return }
        var ids = items.map(\.id)
        ids.swapAt(index, index + delta)
        savingSequence = true
        Task {
            let read = beginPhotoRead()
            defer { finishPhotoRead(read) }
            defer { savingSequence = false }
            do {
                try requireServiceConnection()
                let updated = try await client.reorder(sequenceID: sequence.id, itemIDs: ids)
                if case .sequence(let id) = source, id == updated.id {
                    activeSequence = updated
                    photos = reconcilePhotoRead(updated.items?.compactMap(\.asset) ?? [], read: read)
                }
            } catch { present(error) }
        }
    }

    func canMoveSelected(by delta: Int) -> Bool {
        guard activeSequence?.smartFilters == nil else { return false }
        guard service.isConnected, let items = activeSequence?.items,
              let index = items.firstIndex(where: { $0.asset?.id == selectedID }) else { return false }
        return !isSaving && items.indices.contains(index + delta)
    }

    func removeSelectedFromSequence() {
        guard activeSequence?.smartFilters == nil else { return }
        guard service.isConnected, let sequence = activeSequence,
              let item = sequence.items?.first(where: { $0.asset?.id == selectedID }), !isSaving else { return }
        let following = photos.drop { $0.id != selectedID }.dropFirst().first?.id
        savingSequence = true
        Task {
            let read = beginPhotoRead()
            defer { finishPhotoRead(read) }
            defer { savingSequence = false }
            do {
                try requireServiceConnection()
                let updated = try await client.remove(itemID: item.id, from: sequence.id)
                if case .sequence(let id) = source, id == updated.id {
                    activeSequence = updated
                    photos = reconcilePhotoRead(updated.items?.compactMap(\.asset) ?? [], read: read)
                    total = updated.itemCount
                    let next = photos.firstIndex { $0.id == following } ?? photos.indices.last
                    selectedID = next.map { photos[$0].id }
                    selectionRequest = UUID()
                }
                await refreshSequences()
            } catch { present(error) }
        }
    }

    private func beginPhotoRead() -> UUID {
        let token = UUID()
        photoReads[token] = annotationRevision
        return token
    }

    private func finishPhotoRead(_ token: UUID) {
        photoReads.removeValue(forKey: token)
        let oldest = photoReads.values.min() ?? annotationRevision
        for (id, var fields) in acknowledgedAnnotations {
            if let rating = fields.rating, rating.revision <= oldest { fields.rating = nil }
            if let caption = fields.caption, caption.revision <= oldest { fields.caption = nil }
            if let flag = fields.flag, flag.revision <= oldest { fields.flag = nil }
            acknowledgedAnnotations[id] = fields.rating == nil && fields.caption == nil && fields.flag == nil ? nil : fields
        }
    }

    private func reconcilePhotoRead(_ photos: [Photo], read: UUID) -> [Photo] {
        let startedAt = photoReads[read] ?? annotationRevision
        return annotationQueue.overlay(photos.map { photo in
            guard let saved = acknowledgedAnnotations[photo.id], saved.target.matches(photo) else { return photo }
            var result = photo
            if let rating = saved.rating, rating.revision > startedAt { result.rating = rating.value }
            if let caption = saved.caption, caption.revision > startedAt { result.caption = caption.value }
            if let flag = saved.flag, flag.revision > startedAt { result.flag = flag.value }
            return result
        })
    }

    func refreshSequences() async {
        guard service.isConnected else { return }
        let dataID = service.identity?.dataId
        sequenceRevision += 1
        let requestRevision = sequenceRevision
        do {
            let result = try await client.sequenceLibrary()
            guard sequenceRevision == requestRevision, service.isConnected, service.identity?.dataId == dataID else { return }
            applySequenceLibrary(result, dataID: dataID)
        } catch {
            guard sequenceRevision == requestRevision, service.isConnected else { return }
            present(error)
        }
    }

    func showNotice(_ text: String) {
        noticeTask?.cancel()
        notice = text
        noticeTask = Task {
            try? await Task.sleep(for: .seconds(4))
            if !Task.isCancelled { notice = nil }
        }
    }

    private func requireServiceConnection() throws {
        guard service.isConnected else {
            throw ServiceConnectionError("Library disconnected. Retry the connection before continuing.")
        }
    }

    private func present(_ error: Error) {
        if error is CancellationError { return }
        if let urlError = error as? URLError, [.cannotConnectToHost, .networkConnectionLost].contains(urlError.code) {
            errorMessage = "The local library is unavailable. Start the library service, then retry."
        } else {
            errorMessage = error.localizedDescription
        }
    }
}

extension ProcessInfo {
    func argument(after flag: String) -> String? {
        guard let index = arguments.firstIndex(of: flag), arguments.indices.contains(index + 1) else { return nil }
        return arguments[index + 1]
    }
}

@MainActor enum PhotoFormatting {
    private static let dayParser: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()
    private static let shortFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "MMM d, yyyy"
        return formatter
    }()
    private static let fullFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .long
        return formatter
    }()
    private static let monthFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "LLLL"
        return formatter
    }()
    private static let dayOfMonthFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "d"
        return formatter
    }()

    static func month(_ value: String) -> String {
        guard let date = dayParser.date(from: "\(value)-01") else { return value }
        return monthFormatter.string(from: date)
    }

    static func dayOfMonth(_ value: String) -> String {
        guard let date = dayParser.date(from: value) else { return value }
        return dayOfMonthFormatter.string(from: date)
    }

    /// Every cell asks for this twice each time it appears, and a scroll shows the same few days.
    private static var days: [String: String] = [:]

    static func day(_ value: String?) -> String {
        guard let value else { return "Date unavailable" }
        if let known = days[value] { return known }
        guard let date = dayParser.date(from: value) else { return "Date unavailable" }
        let text = shortFormatter.string(from: date)
        days[value] = text
        return text
    }

    static func fullDay(_ value: String) -> String {
        guard let date = dayParser.date(from: value) else { return value }
        return fullFormatter.string(from: date)
    }

    static func archivePeriod(_ value: String) -> String {
        switch value.count {
        case 4: return value
        case 7: return "\(month(value)) \(value.prefix(4))"
        default: return fullDay(value)
        }
    }

    static func capture(_ photo: Photo) -> String {
        let day = day(photo.captureDay)
        guard let time = photo.captureAt?.split(separator: " ").last,
              time.contains(":") else { return day }
        return "\(day) · \(time.prefix(5))"
    }

    static func bytes(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
    }
}
