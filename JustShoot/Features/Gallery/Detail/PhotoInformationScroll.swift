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
            let photoSurface = scroll.photoSurface
            photoSurface.translatesAutoresizingMaskIntoConstraints = false
            header.addSubview(photoSurface)
            scroll.pageView = page.view
            for (child, parent) in [(page as UIViewController, photoSurface), (information, scroll as UIView)] {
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
                photoSurface.topAnchor.constraint(equalTo: header.topAnchor),
                photoSurface.leadingAnchor.constraint(equalTo: header.leadingAnchor),
                photoSurface.widthAnchor.constraint(equalTo: header.widthAnchor),
                photoSurface.heightAnchor.constraint(equalTo: header.heightAnchor),
                page.view.topAnchor.constraint(equalTo: photoSurface.topAnchor),
                page.view.leadingAnchor.constraint(equalTo: photoSurface.leadingAnchor),
                page.view.widthAnchor.constraint(equalTo: photoSurface.widthAnchor),
                page.view.heightAnchor.constraint(equalTo: photoSurface.heightAnchor),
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
                scroll.photoSurface.transform = .identity
                return
            }
            let imageSize = viewport.contentView.bounds.size
            guard imageSize.width > 0, imageSize.height > 0 else { return }
            // Center-crop the same displayed image into the information header as the finger moves.
            let headerHeight = scroll.bounds.height - scroll.revealOffset
            let fill = max(scroll.bounds.width / imageSize.width, headerHeight / imageSize.height)
            let scale = UIAccessibility.isReduceMotionEnabled ? 1 : 1 + (fill - 1) * progress
            scroll.photoSurface.transform = CGAffineTransform(translationX: 0, y: offset / 2).scaledBy(x: scale, y: scale)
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
    fileprivate let photoSurface = UIView()
    fileprivate weak var pageView: UIView?

    private struct HeldPhoto {
        let id: UUID
        let frame: UIView
        var targetID: UUID?
        var fading = false
    }
    private var heldPhoto: HeldPhoto?
    private var replacementDeadline: Task<Void, Never>?

    func holdPhotoFrame(for id: UUID) {
        guard heldPhoto?.id != id, let pageView, pageView.window != nil, !pageView.bounds.isEmpty else { return }
        releasePhotoFrame()
        // The page can be invalidated before the index operation returns. Keep its composited frame.
        guard let frame = pageView.snapshotView(afterScreenUpdates: false) else { return }
        frame.frame = photoSurface.bounds
        frame.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        frame.isUserInteractionEnabled = false
        frame.accessibilityElementsHidden = true
        photoSurface.addSubview(frame)
        heldPhoto = HeldPhoto(id: id, frame: frame, targetID: id)
        pageView.alpha = 0
        dismisser?.replacingPhoto = true
    }

    func preparePhotoReplacement(removing id: UUID, selecting targetID: UUID?) {
        if heldPhoto?.targetID != id || heldPhoto?.fading == true { holdPhotoFrame(for: id) }
        heldPhoto?.targetID = targetID
        replacementDeadline?.cancel()
        replacementDeadline = nil
        guard heldPhoto != nil, let targetID else { return }
        // Show the pager's loading state if the next photo needs to download from iCloud.
        replacementDeadline = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            self?.revealReplacementPhoto(targetID, reduceMotion: UIAccessibility.isReduceMotionEnabled)
        }
    }

    func photoSelectionDidChange(to id: UUID?) {
        if let heldPhoto, heldPhoto.targetID != id { releasePhotoFrame() }
    }

    func cancelPhotoRemoval(for id: UUID) {
        if heldPhoto?.targetID == id { releasePhotoFrame() }
    }

    func revealReplacementPhoto(_ id: UUID, reduceMotion: Bool) {
        guard let heldPhoto, heldPhoto.targetID == id, heldPhoto.id != id, !heldPhoto.fading, let pageView else { return }
        replacementDeadline?.cancel()
        replacementDeadline = nil
        self.heldPhoto?.fading = true
        UIView.animate(withDuration: reduceMotion ? 0.12 : 0.22, delay: 0, options: [.curveEaseInOut, .allowUserInteraction]) {
            pageView.alpha = 1
            heldPhoto.frame.alpha = 0
        } completion: { [weak self] _ in
            if self?.heldPhoto?.frame === heldPhoto.frame { self?.releasePhotoFrame() }
        }
    }

    private func releasePhotoFrame() {
        guard let heldPhoto else { return }
        replacementDeadline?.cancel()
        replacementDeadline = nil
        heldPhoto.frame.removeFromSuperview()
        self.heldPhoto = nil
        pageView?.alpha = 1
        dismisser?.replacingPhoto = false
    }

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
        if window == nil {
            cancelReveal()
            releasePhotoFrame()
        }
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
