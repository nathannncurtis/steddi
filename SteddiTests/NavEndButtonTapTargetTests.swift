import Testing
import SwiftUI
import UIKit
@testable import Steddi

@MainActor
@Suite("In-nav End button tap target")
struct NavEndButtonTapTargetTests {

    private func laidOutSize<V: View>(_ view: V) -> CGSize {
        let host = UIHostingController(rootView: view)
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        return host.sizeThatFits(in: CGSize(width: 400, height: 900))
    }

    @Test("End is a full-size target in both layouts", arguments: [14.0, 16.0])
    func endMeetsMinimumTapTarget(padding: Double) {
        let size = laidOutSize(NavEndButton(hasArrived: false, horizontalPadding: padding, onEnd: {}).fixedSize())
        #expect(size.width >= 60)
        #expect(size.height >= 48)
    }

    @Test("End keeps its size when it becomes Done")
    func sizeIsSteady() {
        let end = laidOutSize(NavEndButton(hasArrived: false, onEnd: {}).fixedSize())
        let done = laidOutSize(NavEndButton(hasArrived: true, onEnd: {}).fixedSize())
        #expect(abs(end.width - done.width) < 8)
    }
}
