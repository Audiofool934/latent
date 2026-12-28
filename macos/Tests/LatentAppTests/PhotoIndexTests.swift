import Foundation
import LatentCore
import Testing
@testable import LatentApp

@MainActor @Suite struct PhotoIndexTests {
    private func photos(_ ids: [Int]) throws -> [Photo] {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode([Photo].self, from: JSONSerialization.data(withJSONObject: ids.map { id in
            ["id": id, "name": "\(id).JPG", "remote_path": "/\(id)", "size_bytes": 1, "contact_url": "/c/\(id)",
             "preview_url": "/p/\(id)", "preview_available": true] as [String: Any]
        }))
    }

    @Test func findsPhotosAfterEveryKindOfChange() throws {
        let model = LibraryModel(client: try LibraryClient(baseURL: URL(string: "http://127.0.0.1:9")!), preferences: MemoryPreferences())
        #expect(model.position(of: 1) == nil)
        model.photos = try photos([4, 7, 9, 2])
        #expect([4, 7, 9, 2, 5].map(model.position(of:)) == [0, 1, 2, 3, nil])
        model.photos[2].rating = 5
        #expect(model.position(of: 9) == 2)
        model.photos.append(contentsOf: try photos([11]))
        #expect(model.position(of: 11) == 4)
        model.photos.remove(at: 0)
        #expect([4, 7, 11].map(model.position(of:)) == [nil, 0, 3])
        model.photos.reverse()
        #expect([11, 2, 9, 7].map(model.position(of:)) == [0, 1, 2, 3])

        // The selection keeps the order of the gallery.
        model.setSelection([7, 11, 9])
        #expect(model.selectedPhotos.map(\.id) == [11, 9, 7])
        #expect(model.selectedPhoto?.id == 11)
        model.photos = []
        #expect(model.selectedPhotos.isEmpty && model.selectedPhoto == nil)
    }

    @Test func loadsTheNeighboursInTheDirectionOfTravelFirst() throws {
        let list = try photos([1, 2, 3, 4, 5])
        #expect(PreviewPreloader.neighbours(of: 2, in: list, backwards: false).map(\.id) == [4, 5, 2])
        #expect(PreviewPreloader.neighbours(of: 2, in: list, backwards: true).map(\.id) == [2, 1, 4])
        #expect(PreviewPreloader.neighbours(of: 4, in: list, backwards: false).map(\.id) == [4])
        #expect(PreviewPreloader.neighbours(of: 0, in: list, backwards: true).map(\.id) == [2])
    }
}
