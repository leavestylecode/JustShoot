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
        private var pendingSnap: (visible: Bool, velocity: CGFloat)?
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
            information.view.alpha = 0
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
                let wasOpen = scroll.revealDestination ?? dismisser.showingInfo
                lastSize = scroll.bounds.size
                minimumInformationHeight?.constant = scroll.revealOffset
                scroll.reveal(wasOpen, animated: false)
            }
            positionPhoto()
        }

        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            positionPhoto()
            // Once the closing spring crosses zero, its small return shouldn't toggle the controls again.
            let visible = scroll.contentOffset.y > 1 && (scroll.revealDestination != false || dismisser.showingInfo)
            if visible != dismisser.showingInfo {
                information.view.accessibilityElementsHidden = !visible
                dismisser.informationDidScroll(visible: visible)
            }
            if !scroll.isTracking && !scroll.isDragging && !scroll.isDecelerating && scroll.revealDestination == nil {
                settle()
            }
        }

        private func settle() {
            let phase: DragDismissController.InformationPhase = dismisser.showingInfo ? .information : .photo
            if dismisser.informationPhase != phase { dismisser.informationPhase = phase }
        }

        func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
            if scroll.revealDestination == nil { settle() }
        }

        func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
            if let snap = pendingSnap {
                pendingSnap = nil
                scroll.reveal(snap.visible, releaseVelocity: snap.velocity)
            } else if !decelerate { settle() }
        }

        private func positionPhoto() {
            let offset = min(scroll.revealOffset, max(0, scroll.contentOffset.y))
            let progress = scroll.revealOffset > 0 ? offset / scroll.revealOffset : 0
            if dismisser.informationProgress != progress {
                dismisser.informationProgress = progress
            }
            information.view.alpha = progress * progress * (3 - 2 * progress)
            guard offset > 0, let viewport = dismisser.currentViewport else {
                page.view.transform = .identity
                return
            }
            let imageSize = viewport.contentView.bounds.size
            guard imageSize.width > 0, imageSize.height > 0 else { return }
            // Center-crop the same displayed image into the information header as the finger moves.
            let headerHeight = scroll.bounds.height - scroll.revealOffset
            let fill = max(scroll.bounds.width / imageSize.width, headerHeight / imageSize.height)
            let scale = UIAccessibility.isReduceMotionEnabled ? 1 : 1 + (fill - 1) * progress
            page.view.transform = CGAffineTransform(translationX: 0, y: offset / 2).scaledBy(x: scale, y: scale)
        }

        func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
            scroll.cancelReveal()
            pendingSnap = nil
            dismisser.informationPhase = .moving
            startedAtPhoto = scrollView.contentOffset.y <= 1
        }

        func scrollViewWillEndDragging(_ scrollView: UIScrollView, withVelocity velocity: CGPoint,
                                       targetContentOffset: UnsafeMutablePointer<CGPoint>) {
            let anchor = scroll.revealOffset
            guard anchor > 0 else { return }
            let target = targetContentOffset.pointee.y
            // A short swipe opens the header. A finger already past it keeps its native momentum.
            let release = scrollView.contentOffset.y
            guard target < anchor || (startedAtPhoto && release < anchor) else { return }
            let opens = velocity.y > 0.2 || (velocity.y >= -0.2 && target > anchor / 2)
            // UIScrollView reports points per millisecond; Spring expects points per second.
            pendingSnap = (opens, velocity.y * 1_000)
            targetContentOffset.pointee.y = release
        }
    }
}

final class PhotoInformationScrollView: UIScrollView {
    weak var dismisser: DragDismissController?
    private struct Reveal {
        let visible: Bool
        let from: CGFloat
        let to: CGFloat
        let velocity: CGFloat
        let start: CFTimeInterval
        let spring: Spring
    }
    // A tap picks up quickly and eases into place. A released drag carries momentum
    // through the detent and settles back, as in Photos.
    private static let buttonSpring = Spring(response: 0.33, dampingRatio: 1.0)
    private static let releaseSpring = Spring(response: 0.215, dampingRatio: 0.78)
    private var motion: Reveal?
    private var displayLink: CADisplayLink?
    var revealDestination: Bool? { motion?.visible }
    var revealOffset: CGFloat { bounds.height - min(bounds.width, bounds.height * 0.55) }

    func reveal(_ visible: Bool, animated: Bool = true, releaseVelocity: CGFloat? = nil) {
        let now = CACurrentMediaTime()
        let inheritedVelocity = motion.map {
            $0.spring.velocity(fromValue: $0.from, toValue: $0.to, initialVelocity: $0.velocity, time: now - $0.start)
        }
        cancelReveal()
        if isDecelerating {
            if #available(iOS 17.4, *) { stopScrollingAndZooming() }
            else { setContentOffset(contentOffset, animated: false) }
        }
        let target = visible ? revealOffset : 0
        guard animated, window != nil, !UIAccessibility.isReduceMotionEnabled, abs(target - contentOffset.y) > 0.5 else {
            contentOffset.y = target
            dismisser?.informationPhase = visible ? .information : .photo
            return
        }
        let limit = abs(target - contentOffset.y) * 12
        // Limit a flick near the detent. A retargeted animation already has a continuous velocity.
        let velocity = inheritedVelocity ?? min(limit, max(-limit, releaseVelocity ?? 0))
        motion = Reveal(visible: visible, from: contentOffset.y, to: target,
            velocity: velocity, start: now,
            spring: releaseVelocity == nil ? Self.buttonSpring : Self.releaseSpring)
        dismisser?.informationPhase = .moving
        let link = CADisplayLink(target: self, selector: #selector(advanceReveal))
        if let maximum = window?.windowScene?.screen.maximumFramesPerSecond {
            let rate = Float(maximum)
            link.preferredFrameRateRange = .init(minimum: min(60, rate), maximum: rate, preferred: rate)
        }
        displayLink = link
        link.add(to: .main, forMode: .common)
    }

    @objc private func advanceReveal(_ link: CADisplayLink) {
        guard let motion else { return }
        let time = link.targetTimestamp - motion.start
        if time >= motion.spring.settlingDuration {
            reveal(motion.visible, animated: false)
        } else {
            contentOffset.y = motion.spring.value(fromValue: motion.from, toValue: motion.to,
                initialVelocity: motion.velocity, time: time)
        }
    }

    fileprivate func cancelReveal() {
        displayLink?.invalidate()
        displayLink = nil
        motion = nil
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { cancelReveal() }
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
