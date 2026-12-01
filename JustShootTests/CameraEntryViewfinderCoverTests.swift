import XCTest
import UIKit
@testable import JustShoot

@MainActor
final class CameraEntryViewfinderCoverTests: XCTestCase {
    func testOpeningStrokeStartsClosedAndClearsPhoneAndTabletViewfinders() throws {
        for size in [CGSize(width: 390, height: 520), CGSize(width: 820, height: 615)] {
            let poses = AperturePose.poses(in: size, motion: .entry)
            let first = try XCTUnwrap(poses.first)
            let last = try XCTUnwrap(poses.last)
            XCTAssertEqual(first.time, 0)
            XCTAssertEqual(first.radius, 0)
            XCTAssertEqual(first.rotation, AperturePose.closed.rotation)
            XCTAssertEqual(last.time, 1)
            XCTAssertTrue(zip(poses, poses.dropFirst()).allSatisfy { $0.radius < $1.radius })
            for pose in [first, last] {
                let faces = (0..<AperturePose.bladeCount).map { pose.outline(for: $0, in: size).face }
                for x in stride(from: 1.0, to: size.width, by: 23) {
                    for y in stride(from: 1.0, to: size.height, by: 29) {
                        XCTAssertEqual(faces.contains { $0.contains(CGPoint(x: x, y: y)) }, pose.radius == 0)
                    }
                }
            }
        }
    }

    func testCoverHoldsClosedUntilReadyAndClosesAgainForRetry() throws {
        let view = CameraEntryIrisView(frame: CGRect(x: 0, y: 0, width: 320, height: 426))
        let iris = try XCTUnwrap(view.layer.sublayers?.first)
        func update(isOpen: Bool, animates: Bool = true) {
            view.update(isOpen: isOpen, animates: animates, style: .dark)
            view.layoutIfNeeded()
        }
        update(isOpen: false)
        XCTAssertEqual(view.layer.backgroundColor?.alpha, 1)
        XCTAssertEqual(iris.opacity, 1)
        XCTAssertNil(iris.animation(forKey: "entry_open"))

        update(isOpen: true)
        let opening = try XCTUnwrap(iris.animation(forKey: "entry_open"))
        XCTAssertEqual(opening.duration, CameraEntryIrisView.openingDuration)
        XCTAssertEqual(iris.opacity, 0)
        XCTAssertNil(view.layer.backgroundColor)

        update(isOpen: true)
        XCTAssertEqual(iris.animation(forKey: "entry_open")?.beginTime, opening.beginTime)

        update(isOpen: false)
        XCTAssertNil(iris.animation(forKey: "entry_open"))
        XCTAssertEqual(iris.opacity, 1)
        XCTAssertEqual(view.layer.backgroundColor?.alpha, 1)

        update(isOpen: true, animates: false)
        XCTAssertNil(iris.animation(forKey: "entry_open"))
        XCTAssertEqual(iris.opacity, 0)
        XCTAssertNil(view.layer.backgroundColor)
    }
}
