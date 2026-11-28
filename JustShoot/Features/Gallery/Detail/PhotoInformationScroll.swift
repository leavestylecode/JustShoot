import SwiftUI
import UIKit

/// One vertical scroll view owns both the fixed-size horizontal pager and the self-sizing information.
struct PhotoInformationScroll<Page: View, Information: View>: UIViewControllerRepresentable {
    let dismisser: DragDismissController
    let browsing: Bool
    let page: Page
    let information: Information

    func makeUIViewController(context: Context) -> Controller {
        Controller(page: page, information: information, dismisser: dismisser)
    }

    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.page.rootView = page
        controller.information.rootView = information
        controller.scroll.isScrollEnabled = browsing
    }

    final class Controller: UIViewController, UIScrollViewDelegate {
        let scroll = PhotoInformationScrollView()
        let page: UIHostingController<Page>
        let information: UIHostingController<Information>
        let dismisser: DragDismissController
        private var startedAtPhoto = false
        private var minimumInformationHeight: NSLayoutConstraint?
        private var lastSize = CGSize.zero

        init(page: Page, information: Information, dismisser: DragDismissController) {
            self.page = UIHostingController(rootView: page)
            self.information = UIHostingController(rootView: information)
            self.dismisser = dismisser
            super.init(nibName: nil, bundle: nil)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        override func loadView() { view = scroll }

        override func viewDidLoad() {
            super.viewDidLoad()
            scroll.accessibilityIdentifier = "gallery.information.scroll"
            scroll.dismisser = dismisser
            dismisser.informationScroll = scroll
            scroll.backgroundColor = .clear
            scroll.contentInsetAdjustmentBehavior = .never
            scroll.showsVerticalScrollIndicator = false
            scroll.scrollsToTop = false
            scroll.delegate = self

            // Clip the moving page to its own header. The collection view always lays out full-size cells.
            let header = UIView()
            header.clipsToBounds = true
            header.translatesAutoresizingMaskIntoConstraints = false
            scroll.addSubview(header)
            for (child, parent) in [(page as UIViewController, header), (information, scroll as UIView)] {
                addChild(child)
                child.view.backgroundColor = .clear
                child.view.translatesAutoresizingMaskIntoConstraints = false
                parent.addSubview(child.view)
                child.didMove(toParent: self)
            }
            page.safeAreaRegions = []
            information.view.accessibilityElementsHidden = true
            information.safeAreaRegions = []
            information.sizingOptions = .intrinsicContentSize
            let content = scroll.contentLayoutGuide, frame = scroll.frameLayoutGuide
            let minimum = information.view.heightAnchor.constraint(greaterThanOrEqualToConstant: 0)
            minimumInformationHeight = minimum
            NSLayoutConstraint.activate([
                header.topAnchor.constraint(equalTo: content.topAnchor),
                header.leadingAnchor.constraint(equalTo: content.leadingAnchor),
                header.trailingAnchor.constraint(equalTo: content.trailingAnchor),
                header.widthAnchor.constraint(equalTo: frame.widthAnchor),
                header.heightAnchor.constraint(equalTo: frame.heightAnchor),
                page.view.topAnchor.constraint(equalTo: header.topAnchor),
                page.view.leadingAnchor.constraint(equalTo: header.leadingAnchor),
                page.view.widthAnchor.constraint(equalTo: header.widthAnchor),
                page.view.heightAnchor.constraint(equalTo: header.heightAnchor),
                information.view.topAnchor.constraint(equalTo: header.bottomAnchor),
                information.view.leadingAnchor.constraint(equalTo: content.leadingAnchor),
                information.view.trailingAnchor.constraint(equalTo: content.trailingAnchor),
                information.view.bottomAnchor.constraint(equalTo: content.bottomAnchor),
                minimum
            ])
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            if scroll.bounds.size != lastSize {
                let wasOpen = dismisser.showingInfo
                lastSize = scroll.bounds.size
                minimumInformationHeight?.constant = scroll.revealOffset
                if wasOpen { scroll.setContentOffset(CGPoint(x: 0, y: scroll.revealOffset), animated: false) }
            }
            positionPhoto()
        }

        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            positionPhoto()
            let visible = scroll.contentOffset.y > 1
            if visible != dismisser.showingInfo {
                information.view.accessibilityElementsHidden = !visible
                dismisser.informationDidScroll(visible: visible)
            }
            if !scroll.isTracking && !scroll.isDragging && !scroll.isDecelerating && !scroll.animatingReveal {
                settle()
            }
        }

        private func settle() {
            let phase: DragDismissController.InformationPhase = dismisser.showingInfo ? .information : .photo
            if dismisser.informationPhase != phase { dismisser.informationPhase = phase }
        }

        func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) { settle() }

        func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
            if !decelerate { settle() }
        }

        func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
            scroll.animatingReveal = false
            settle()
        }

        private func positionPhoto() {
            let offset = min(scroll.revealOffset, max(0, scroll.contentOffset.y))
            guard offset > 0, let viewport = dismisser.currentViewport else {
                page.view.transform = .identity
                return
            }
            let imageSize = viewport.contentView.bounds.size
            guard imageSize.width > 0, imageSize.height > 0 else { return }
            // Center-crop the same displayed image into the information header as the finger moves.
            let headerHeight = scroll.bounds.height - scroll.revealOffset
            let fill = max(scroll.bounds.width / imageSize.width, headerHeight / imageSize.height)
            let progress = offset / scroll.revealOffset
            let scale = UIAccessibility.isReduceMotionEnabled ? 1 : 1 + (fill - 1) * progress
            page.view.transform = CGAffineTransform(translationX: 0, y: offset / 2).scaledBy(x: scale, y: scale)
        }

        func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
            scroll.animatingReveal = false
            dismisser.informationPhase = .moving
            startedAtPhoto = scrollView.contentOffset.y <= 1
        }

        func scrollViewWillEndDragging(_ scrollView: UIScrollView, withVelocity velocity: CGPoint,
                                       targetContentOffset: UnsafeMutablePointer<CGPoint>) {
            let anchor = scroll.revealOffset
            guard anchor > 0 else { return }
            let target = targetContentOffset.pointee.y
            // A short swipe opens the header. A finger already past it keeps its native momentum.
            if startedAtPhoto && scrollView.contentOffset.y < anchor && target >= anchor {
                targetContentOffset.pointee.y = anchor
            } else if target < anchor {
                let opens = velocity.y > 0.2 || (velocity.y >= -0.2 && target > anchor / 2)
                targetContentOffset.pointee.y = opens ? anchor : 0
            }
        }
    }
}

final class PhotoInformationScrollView: UIScrollView {
    weak var dismisser: DragDismissController?
    fileprivate var animatingReveal = false
    var revealOffset: CGFloat { bounds.height - min(bounds.width, bounds.height * 0.55) }

    func reveal(_ visible: Bool) {
        let target = CGPoint(x: 0, y: visible ? revealOffset : 0)
        guard contentOffset != target else { return }
        animatingReveal = !UIAccessibility.isReduceMotionEnabled
        if animatingReveal { dismisser?.informationPhase = .moving }
        setContentOffset(target, animated: animatingReveal)
    }

    override func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
        guard gesture === panGestureRecognizer else { return super.gestureRecognizerShouldBegin(gesture) }
        let velocity = panGestureRecognizer.velocity(in: self)
        guard abs(velocity.y) > abs(velocity.x), contentOffset.y > 1 || velocity.y < 0 else { return false }
        if let viewport = dismisser?.currentViewport, viewport.zoomScale > viewport.minimumZoomScale + 0.01,
           contentOffset.y <= 1 { return false }
        return super.gestureRecognizerShouldBegin(gesture)
    }
}
