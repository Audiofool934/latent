import CoreGraphics
import Foundation
import Testing
@testable import LatentDevelop

struct DevelopCropTests {
    static let photos = [CGSize(width: 6000, height: 4000), CGSize(width: 4000, height: 6000), CGSize(width: 9504, height: 6336)]

    /// The corners of a crop as places in the photo, from first principles.
    private func corners(_ crop: DevelopCrop, in photo: CGSize) -> [CGPoint] {
        let r = crop.rectangle(in: photo), turn = -crop.angle * .pi / 180
        return [(r.minX, r.minY), (r.maxX, r.minY), (r.minX, r.maxY), (r.maxX, r.maxY)].map { x, y in
            CGPoint(x: photo.width / 2 + x * cos(turn) - y * sin(turn), y: photo.height / 2 + x * sin(turn) + y * cos(turn))
        }
    }

    private func isInside(_ crop: DevelopCrop, _ photo: CGSize) -> Bool {
        corners(crop, in: photo).allSatisfy {
            $0.x > -0.01 && $0.y > -0.01 && $0.x < photo.width + 0.01 && $0.y < photo.height + 0.01
        }
    }

    @Test(arguments: photos) func turningThePhotoNeverLeavesAnEmptyCorner(_ photo: CGSize) {
        for angle in stride(from: -45.0, through: 45, by: 2.5) {
            for start in [DevelopCrop.full, DevelopCrop(x: 0.1, y: 0.9, width: 0.2, height: 0.2),
                          DevelopCrop(x: 0.6, y: 0.3, width: 0.8, height: 0.5)] {
                var crop = start
                crop.angle = angle
                let fitted = crop.fitted(in: photo)
                #expect(isInside(fitted, photo))
                #expect(abs(fitted.ratio(in: photo) / crop.ratio(in: photo) - 1) < 1e-9)
                // A crop that fits is left alone, so saved settings do not creep.
                let again = fitted.fitted(in: photo)
                #expect(abs(again.x - fitted.x) < 1e-9 && abs(again.y - fitted.y) < 1e-9 && abs(again.width - fitted.width) < 1e-9)
            }
        }
    }

    @Test(arguments: photos) func noDragLeavesThePhoto(_ photo: CGSize) {
        var random = SystemRandomNumberGenerator()
        for angle in [-45.0, -12.3, 0, 0.1, 7, 45] {
            for ratio in [nil, 1, 1.5, 9.0 / 16] {
                var crop = DevelopCrop.full
                crop.angle = angle
                if let ratio { crop = crop.reshaped(to: ratio, in: photo) }
                crop = crop.fitted(in: photo)
                for _ in 0..<60 {
                    let distance = CGSize(width: .random(in: -5000...5000, using: &random), height: .random(in: -5000...5000, using: &random))
                    let handle = CropHandle.all.randomElement(using: &random)!
                    crop = Bool.random(using: &random) ? crop.moved(by: distance, in: photo)
                        : crop.resized(handle, by: distance, ratio: ratio, in: photo)
                    #expect(isInside(crop, photo))
                    #expect(crop.width >= 0.01 && crop.height >= 0.01 && crop.width <= 1 && crop.height <= 1)
                    if let ratio { #expect(abs(crop.ratio(in: photo) / ratio - 1) < 1e-6) }
                }
            }
        }
    }

    @Test func aHandleKeepsTheOppositeSideInPlace() {
        let photo = CGSize(width: 6000, height: 4000)
        let start = DevelopCrop(x: 0.5, y: 0.5, width: 0.5, height: 0.5, angle: 5)
        let before = start.rectangle(in: photo)
        let corner = start.resized(CropHandle(1, 1), by: CGSize(width: -300, height: 200), ratio: nil, in: photo).rectangle(in: photo)
        #expect(abs(corner.minX - before.minX) < 0.01 && abs(corner.minY - before.minY) < 0.01)
        #expect(abs(corner.width - 2700) < 0.01 && abs(corner.height - 2200) < 0.01)
        let edge = start.resized(CropHandle(-1, 0), by: CGSize(width: 600, height: 900), ratio: 1.5, in: photo).rectangle(in: photo)
        #expect(abs(edge.maxX - before.maxX) < 0.01 && abs(edge.midY - before.midY) < 0.01)
        #expect(abs(edge.width - 2400) < 0.01 && abs(edge.height - 1600) < 0.01)
    }

    @Test func aCornerDraggedPastOneEdgeStillFollowsAlongIt() {
        let photo = CGSize(width: 6000, height: 4000)
        let start = DevelopCrop(x: 0.5, y: 0.5, width: 0.5, height: 0.5)
        let r = start.resized(CropHandle(1, 1), by: CGSize(width: 9000, height: 400), ratio: nil, in: photo).rectangle(in: photo)
        #expect(abs(r.maxX - 3000) < 0.01 && abs(r.height - 2400) < 0.01)
    }

    @Test func finishedSizesAreWholePixelsInsideThePhoto() {
        let photo = CGSize(width: 6000, height: 4000)
        #expect(DevelopCrop.full.pixelSize(in: photo) == photo)
        #expect(DevelopCrop.full.reshaped(to: 1, in: photo).pixelSize(in: photo) == CGSize(width: 4000, height: 4000))
        #expect(DevelopCrop(x: 0.25, y: 0.5, width: 0.3, height: 0.1).pixelSize(in: photo) == CGSize(width: 1800, height: 400))
        // Lower-left origin: this crop starts 900 pixels from the left and ends 1800 above the bottom.
        let t = DevelopCrop(x: 0.25, y: 0.5, width: 0.2, height: 0.1).transform(in: photo)
        #expect(t == CGAffineTransform(translationX: -900, y: -1800))
    }

    @Test func theCropToolShowsTheWholeTurnedPhoto() {
        let photo = CGSize(width: 4000, height: 6000), viewport = CGSize(width: 900, height: 700)
        for angle in [-45.0, -3, 0, 20] {
            let stage = CropStage(photoSize: photo, angle: angle, viewport: viewport, inset: 10)
            var crop = DevelopCrop.full
            crop.angle = angle
            let r = stage.frame(of: crop.fitted(in: photo))
            #expect(r.minX >= 9.9 && r.minY >= 9.9 && r.maxX <= 890.1 && r.maxY <= 690.1)
            #expect(abs(stage.photoFrame.midX - 450) < 1e-6 && abs(stage.photoFrame.midY - 350) < 1e-6)
        }
    }
}
