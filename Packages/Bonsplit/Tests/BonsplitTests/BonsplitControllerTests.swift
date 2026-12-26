import Foundation
import XCTest
@testable import Bonsplit

final class BonsplitControllerTests: XCTestCase {
    @MainActor
    func testDirectionalFocusDoesNotSkipTheAdjacentPane() throws {
        let layouts: [(SplitOrientation, SplitOrientation, NavigationDirection, NavigationDirection)] = [
            (.horizontal, .vertical, .right, .left),
            (.vertical, .horizontal, .down, .up),
        ]

        for (axis, crossAxis, forward, backward) in layouts {
            let controller = BonsplitController()
            let first = try XCTUnwrap(controller.focusedPaneId)
            let middle = try XCTUnwrap(controller.splitPane(first, orientation: axis))
            let last = try XCTUnwrap(controller.splitPane(middle, orientation: axis))
            let otherMiddle = try XCTUnwrap(controller.splitPane(middle, orientation: crossAxis))
            let adjacentPanes = [middle, otherMiddle]

            controller.focusPane(first)
            controller.navigateFocus(direction: forward)
            XCTAssertTrue(adjacentPanes.contains(try XCTUnwrap(controller.focusedPaneId)))

            controller.focusPane(last)
            controller.navigateFocus(direction: backward)
            XCTAssertTrue(adjacentPanes.contains(try XCTUnwrap(controller.focusedPaneId)))
        }
    }

    @MainActor
    func testNaNDividerPositionPreservesGeometryAndTreeEncoding() throws {
        let (controller, splitID) = try makeHorizontalSplit()
        XCTAssertTrue(controller.setDividerPosition(0.25, forSplit: splitID))

        XCTAssertFalse(controller.setDividerPosition(.nan, forSplit: splitID, fromExternal: true))
        XCTAssertFalse(controller.setDividerPosition(.infinity, forSplit: splitID, fromExternal: true))
        XCTAssertFalse(controller.setDividerPosition(-.infinity, forSplit: splitID, fromExternal: true))

        let frames = controller.layoutSnapshot().panes.map(\.frame)
        XCTAssertEqual(frames.map(\.width), [25, 75])
        XCTAssertEqual(frames.reduce(0) { $0 + $1.width * $1.height }, 8_000)
        XCTAssertNoThrow(try JSONEncoder().encode(controller.treeSnapshot()))
        XCTAssertFalse(controller.internalController.isExternalUpdateInProgress)
    }

    @MainActor
    func testPinningNonClosableTabMovesItAfterUnpinnedTabs() throws {
        let controller = BonsplitController()
        let pane = try XCTUnwrap(controller.focusedPaneId)
        XCTAssertTrue(controller.closeTab(try XCTUnwrap(controller.allTabIds.first)))
        let toPin = try XCTUnwrap(controller.createTab(title: "Utility", isClosable: false))
        let regular = try XCTUnwrap(controller.createTab(title: "Regular"))

        controller.updateTab(toPin, isPinned: true)

        XCTAssertEqual(controller.tabs(inPane: pane).map(\.id), [regular, toPin])
        XCTAssertEqual(controller.tabs(inPane: pane).map(\.isPinned), [false, true])
    }

    @MainActor
    func testPinningClosableTabPlacesItBeforeAllNonClosablePinnedTabs() throws {
        let controller = BonsplitController()
        let pane = try XCTUnwrap(controller.focusedPaneId)
        let toPin = try XCTUnwrap(controller.allTabIds.first)
        let first = try XCTUnwrap(controller.createTab(title: "First utility", isClosable: false, isPinned: true))
        let second = try XCTUnwrap(controller.createTab(title: "Second utility", isClosable: false, isPinned: true))

        controller.updateTab(toPin, isPinned: true)

        XCTAssertEqual(controller.tabs(inPane: pane).map(\.id), [toPin, first, second])
        XCTAssertEqual(controller.tabs(inPane: pane).map(\.isPinned), [true, true, true])
    }

    @MainActor
    func testSettledGeometryIsDeliveredImmediatelyAfterDragUpdate() throws {
        let (controller, splitID) = try makeHorizontalSplit()
        let delegate = GeometryDelegate()
        controller.delegate = delegate

        XCTAssertTrue(controller.setDividerPosition(0.4, forSplit: splitID))
        controller.notifyGeometryChange(isDragging: true)
        let updated = controller.setDividerPosition(0.6, forSplit: splitID)
        controller.notifyGeometryChange(isDragging: false)

        XCTAssertTrue(updated)
        XCTAssertEqual(delegate.firstPaneWidths, [40, 60])
    }

    @MainActor
    private func makeHorizontalSplit() throws -> (BonsplitController, UUID) {
        let controller = BonsplitController()
        controller.setContainerFrame(CGRect(x: 0, y: 0, width: 100, height: 80))
        _ = try XCTUnwrap(controller.splitPane(orientation: .horizontal))
        return (controller, controller.internalController.rootNode.id)
    }

    private final class GeometryDelegate: BonsplitDelegate {
        var firstPaneWidths: [Double] = []

        func splitTabBar(_ controller: BonsplitController, shouldNotifyDuringDrag: Bool) -> Bool {
            true
        }

        func splitTabBar(_ controller: BonsplitController, didChangeGeometry snapshot: LayoutSnapshot) {
            if let width = snapshot.panes.first?.frame.width {
                firstPaneWidths.append(width)
            }
        }
    }
}
