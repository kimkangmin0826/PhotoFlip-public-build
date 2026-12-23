import AVFoundation
import Photos
import SwiftUI
import UIKit

// Full screen, read-only viewing. Nothing here edits a photo; deleting goes through the library model.
struct PhotoViewer: View {
    @ObservedObject var library: PhotoLibraryModel
    // Oldest first, so that swiping left always moves to a newer photo.
    @State var ids: [String]
    @State var index: Int
    @State private var showsBar = true
    @State private var confirming = false
    @State private var failure: String?
    @Environment(\.dismiss) private var dismiss

    // Explicit: the private state would otherwise make the memberwise initializer private.
    init(library: PhotoLibraryModel, ids: [String], index: Int) {
        self.library = library
        _ids = State(initialValue: ids)
        _index = State(initialValue: index)
    }

    var body: some View {
        ZStack(alignment: .top) {
            Color.black.ignoresSafeArea()
            PhotoPager(ids: ids, index: $index, toggleBar: { showsBar.toggle() }, close: { dismiss() })
                .ignoresSafeArea()
                // A swipe during a deletion could leave another photo under the trash button.
                .allowsHitTesting(!library.deleting)
            if showsBar { bar }
        }
        .statusBarHidden(!showsBar)
        .preferredColorScheme(.dark)
        .alert(DeleteNotice.title(1), isPresented: $confirming) {
            Button("삭제", role: .destructive) { delete() }
            Button("취소", role: .cancel) {}
        } message: {
            Text(DeleteNotice.message)
        }
        .alert("삭제하지 못했어요", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("확인", role: .cancel) {}
        } message: {
            Text(failure ?? "")
        }
    }

    private var bar: some View {
        HStack {
            Button("닫기", systemImage: "chevron.left") { dismiss() }
            Spacer()
            Text("\(index + 1) / \(ids.count)").font(.subheadline.monospacedDigit())
                .accessibilityIdentifier("viewer-position")
            Spacer()
            Button("삭제", systemImage: "trash") { confirming = true }
                .disabled(library.working || library.deleting)
                .accessibilityIdentifier("viewer-delete")
        }
        .labelStyle(.iconOnly)
        .font(.title3)
        .buttonStyle(ViewerButton())
        .foregroundStyle(.white)
        .padding(.horizontal, 8)
        .background(Color.black.opacity(0.45).ignoresSafeArea(edges: .top))
    }

    private func delete() {
        guard ids.indices.contains(index) else { return }
        let id = ids[index]
        Task {
            switch await library.delete([id]) {
            case .deleted:
                guard let position = ids.firstIndex(of: id) else { return }
                var remaining = ids
                remaining.remove(at: position)
                if let next = ViewerOrder.index(afterRemoving: position, remaining: remaining.count) {
                    index = next
                    ids = remaining
                } else {
                    dismiss()
                }
            case .cancelled: break
            case .failed(let reason): failure = reason
            }
        }
    }
}

private struct ViewerButton: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.frame(minWidth: 44, minHeight: 44).opacity(configuration.isPressed ? 0.5 : 1)
    }
}

// UIPageViewController keeps only the neighbouring pages alive, which bounds memory.
private struct PhotoPager: UIViewControllerRepresentable {
    let ids: [String]
    @Binding var index: Int
    let toggleBar: () -> Void
    let close: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIViewController(context: Context) -> UIPageViewController {
        let pager = UIPageViewController(transitionStyle: .scroll, navigationOrientation: .horizontal,
                                         options: [.interPageSpacing: 20])
        pager.view.backgroundColor = .clear
        pager.dataSource = context.coordinator
        pager.delegate = context.coordinator
        if let page = context.coordinator.page(at: index) {
            pager.setViewControllers([page], direction: .forward, animated: false)
        }
        return pager
    }

    func updateUIViewController(_ pager: UIPageViewController, context: Context) {
        let changed = context.coordinator.pager.ids != ids
        context.coordinator.pager = self
        let shown = pager.viewControllers?.first as? PhotoPage
        guard changed || shown?.index != index, let page = context.coordinator.page(at: index) else { return }
        // Replacing without the pager's own animation also drops its cached neighbours.
        UIView.transition(with: pager.view, duration: 0.25, options: .transitionCrossDissolve) {
            pager.setViewControllers([page], direction: .forward, animated: false)
        }
    }

    @MainActor
    final class Coordinator: NSObject, UIPageViewControllerDataSource, UIPageViewControllerDelegate {
        var pager: PhotoPager

        init(_ pager: PhotoPager) { self.pager = pager }

        func page(at index: Int) -> PhotoPage? {
            guard pager.ids.indices.contains(index) else { return nil }
            let page = PhotoPage(id: pager.ids[index], index: index)
            page.toggleBar = { [weak self] in self?.pager.toggleBar() }
            page.close = { [weak self] in self?.pager.close() }
            return page
        }

        func pageViewController(_ controller: UIPageViewController,
                                viewControllerBefore current: UIViewController) -> UIViewController? {
            (current as? PhotoPage).flatMap { page(at: $0.index - 1) }
        }

        func pageViewController(_ controller: UIPageViewController,
                                viewControllerAfter current: UIViewController) -> UIViewController? {
            (current as? PhotoPage).flatMap { page(at: $0.index + 1) }
        }

        func pageViewController(_ controller: UIPageViewController, didFinishAnimating finished: Bool,
                                previousViewControllers: [UIViewController], transitionCompleted: Bool) {
            guard transitionCompleted, let page = controller.viewControllers?.first as? PhotoPage else { return }
            if let index = pager.ids.firstIndex(of: page.id) { pager.index = index }
        }
    }
}

// One photo with its own zoom. At minimum zoom it has nothing to scroll, so sideways swipes reach the pager.
final class PhotoPage: UIViewController, UIScrollViewDelegate, UIGestureRecognizerDelegate {
    let id: String
    let index: Int
    var toggleBar: () -> Void = {}
    var close: () -> Void = {}

    private let scroll = UIScrollView()
    private let imageView = UIImageView()
    private let spinner = UIActivityIndicatorView(style: .large)
    private let retry = UIButton(type: .system)
    private let dismissPan = UIPanGestureRecognizer()
    private var request: PHImageRequestID?
    private var large = false
    private var laidOut = CGSize.zero

    init(id: String, index: Int) {
        self.id = id
        self.index = index
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        scroll.delegate = self
        scroll.maximumZoomScale = 5
        scroll.showsHorizontalScrollIndicator = false
        scroll.showsVerticalScrollIndicator = false
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.frame = view.bounds
        scroll.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(scroll)

        imageView.contentMode = .scaleAspectFit
        imageView.isAccessibilityElement = true
        imageView.accessibilityLabel = "사진"
        imageView.accessibilityIdentifier = "viewer-photo"
        scroll.addSubview(imageView)

        spinner.color = .white
        spinner.hidesWhenStopped = true
        retry.setTitle("사진을 불러오지 못했어요. 네트워크를 확인하고 눌러서 다시 시도하세요.", for: .normal)
        retry.titleLabel?.numberOfLines = 0
        retry.titleLabel?.textAlignment = .center
        retry.tintColor = .white
        retry.isHidden = true
        retry.addTarget(self, action: #selector(reload), for: .touchUpInside)
        for centered in [spinner, retry] as [UIView] {
            centered.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(centered)
            NSLayoutConstraint.activate([
                centered.centerXAnchor.constraint(equalTo: view.centerXAnchor),
                centered.centerYAnchor.constraint(equalTo: view.centerYAnchor),
                centered.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, constant: -48)
            ])
        }

        let single = UITapGestureRecognizer(target: self, action: #selector(tap))
        let double = UITapGestureRecognizer(target: self, action: #selector(doubleTap))
        double.numberOfTapsRequired = 2
        single.require(toFail: double)
        view.addGestureRecognizer(single)
        view.addGestureRecognizer(double)

        dismissPan.addTarget(self, action: #selector(pull))
        dismissPan.maximumNumberOfTouches = 1
        dismissPan.delegate = self
        view.addGestureRecognizer(dismissPan)
        scroll.panGestureRecognizer.require(toFail: dismissPan)

        load(large: false)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        guard scroll.bounds.size != laidOut else { return }
        laidOut = scroll.bounds.size
        scroll.zoomScale = 1
        fit()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        scroll.zoomScale = 1
        // A page kept as a neighbour gives up its large image.
        if large { load(large: false) }
    }

    deinit {
        if let request { PHImageManager.default().cancelImageRequest(request) }
    }

    @objc private func reload() { load(large: large) }

    private func load(large wanted: Bool) {
        if let request { PHImageManager.default().cancelImageRequest(request) }
        large = wanted
        retry.isHidden = true
        if imageView.image == nil { spinner.startAnimating() }
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject else {
            fail()
            return
        }
        let screen = UIScreen.main.bounds.size
        let scale = UIScreen.main.scale
        // Only a zoomed page asks for more pixels than the screen has.
        let size = wanted ? CGSize(width: 4096, height: 4096)
            : CGSize(width: screen.width * scale, height: screen.height * scale)
        let options = PhotoRequests.imageOptions()
        options.deliveryMode = .opportunistic
        options.resizeMode = .exact
        request = PHImageManager.default().requestImage(for: asset, targetSize: size, contentMode: .aspectFit,
                                                        options: options) { [weak self] image, info in
            // Zooming cancels the earlier request; that is not a failure.
            if info?[PHImageCancelledKey] as? Bool == true { return }
            let failed = info?[PHImageErrorKey] != nil
            let degraded = info?[PHImageResultIsDegradedKey] as? Bool == true
            DispatchQueue.main.async {
                guard let self else { return }
                // A preview of the zoom request must not replace the sharper picture already shown.
                if let image, !degraded || self.imageView.image == nil {
                    self.imageView.image = image
                    if self.scroll.zoomScale == 1 { self.fit() }
                }
                if failed && !degraded { self.fail() }
                else if image != nil && !degraded {
                    self.spinner.stopAnimating()
                    self.retry.isHidden = true
                }
            }
        }
    }

    private func fail() {
        spinner.stopAnimating()
        retry.isHidden = false
    }

    private func fit() {
        guard let image = imageView.image, image.size.width > 0, image.size.height > 0,
              scroll.bounds.width > 0 else { return }
        let size = AVMakeRect(aspectRatio: image.size, insideRect: scroll.bounds).size
        imageView.frame = CGRect(origin: .zero, size: size)
        scroll.contentSize = size
        center()
    }

    private func center() {
        let x = max(0, (scroll.bounds.width - scroll.contentSize.width) / 2)
        let y = max(0, (scroll.bounds.height - scroll.contentSize.height) / 2)
        scroll.contentInset = UIEdgeInsets(top: y, left: x, bottom: y, right: x)
    }

    // Zooming before the first image arrives would leave the page black.
    func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView.image == nil ? nil : imageView }

    func scrollViewDidZoom(_ scrollView: UIScrollView) { center() }

    func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
        if scale > 1.2 && !large { load(large: true) }
    }

    @objc private func tap() { toggleBar() }

    @objc private func doubleTap(_ gesture: UITapGestureRecognizer) {
        if scroll.zoomScale > 1 {
            scroll.setZoomScale(1, animated: true)
        } else {
            let point = gesture.location(in: imageView)
            let size = CGSize(width: scroll.bounds.width / 2.5, height: scroll.bounds.height / 2.5)
            scroll.zoom(to: CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2,
                                   width: size.width, height: size.height), animated: true)
            if !large { load(large: true) }
        }
    }

    // Closing starts only from the unzoomed photo and a clearly downward move.
    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === dismissPan else { return true }
        let velocity = dismissPan.velocity(in: view)
        return scroll.zoomScale <= 1.01 && velocity.y > 0 && velocity.y > abs(velocity.x) * 1.5
    }

    @objc private func pull() {
        let distance = max(0, dismissPan.translation(in: view).y)
        switch dismissPan.state {
        case .changed:
            scroll.transform = CGAffineTransform(translationX: 0, y: distance)
        case .ended where distance > 120 || dismissPan.velocity(in: view).y > 800:
            close()
        case .ended, .cancelled, .failed:
            UIView.animate(withDuration: 0.2) { self.scroll.transform = .identity }
        default:
            break
        }
    }
}
