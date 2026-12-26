import Photos
import SwiftUI
import UIKit

// The grid is UIKit so that drag selection can own its gesture and scroll the list by itself.
struct PhotoGrid: UIViewRepresentable {
    let library: PhotoLibraryModel
    let days: [PhotoDay]
    let selected: Set<String>
    let version: Int
    let minimumTile: Double
    // false: viewing. A tap opens the photo and one finger scrolls.
    let selecting: Bool
    // Unsaved quarter turns by photo, previewed on its tile whether it is selected or not.
    let turns: [String: Int]
    let show: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UICollectionView { context.coordinator.makeView() }

    func updateUIView(_ view: UICollectionView, context: Context) { context.coordinator.update(self) }

    static func dismantleUIView(_ view: UICollectionView, coordinator: Coordinator) { coordinator.stop() }

    @MainActor
    final class Coordinator: NSObject, UICollectionViewDataSource, UICollectionViewDelegate, UIGestureRecognizerDelegate {
        private var grid: PhotoGrid
        private weak var view: UICollectionView?
        private let pan = UIPanGestureRecognizer()
        private var link: CADisplayLink?
        // The item the drag last reached; the selection is recomputed only when it changes.
        private var reached: Int?
        private var offsets: [Int] = []
        private var cell: UICollectionView.CellRegistration<UICollectionViewCell, PHAsset>!
        private var header: UICollectionView.SupplementaryRegistration<UICollectionViewCell>!
        private let edge: CGFloat = 90

        init(_ grid: PhotoGrid) {
            self.grid = grid
            super.init()
        }

        func makeView() -> UICollectionView {
            let view = UICollectionView(frame: .zero, collectionViewLayout: layout())
            view.backgroundColor = .clear
            view.accessibilityIdentifier = "photo-grid"
            // Prefetched cells are not in indexPathsForVisibleItems and would show a stale selection.
            view.isPrefetchingEnabled = false
            cell = UICollectionView.CellRegistration<UICollectionViewCell, PHAsset> { [unowned self] cell, _, asset in
                let selected = grid.selected.contains(asset.localIdentifier)
                cell.contentConfiguration = UIHostingConfiguration {
                    PhotoTile(asset: asset, selected: selected, turns: grid.turns[asset.localIdentifier] ?? 0, library: grid.library)
                        .id(asset.localIdentifier)
                }
                .margins(.all, 0)
                cell.accessibilityIdentifier = "photo-cell"
            }
            header = UICollectionView.SupplementaryRegistration<UICollectionViewCell>(elementKind: UICollectionView.elementKindSectionHeader) { [unowned self] cell, _, path in
                let day = grid.days[path.section].day
                cell.contentConfiguration = UIHostingConfiguration {
                    Group {
                        if let day { Text(day, format: .dateTime.year().month().day()) }
                        else { Text("촬영일 없음") }
                    }
                    .font(.headline)
                    .environment(\.locale, Locale(identifier: "ko_KR"))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityAddTraits(.isHeader)
                }
                .margins(.horizontal, 0)
                .margins(.vertical, 6)
            }
            view.dataSource = self
            view.delegate = self
            pan.addTarget(self, action: #selector(drag))
            pan.maximumNumberOfTouches = 1
            pan.delegate = self
            view.addGestureRecognizer(pan)
            view.panGestureRecognizer.require(toFail: pan)
            self.view = view
            index()
            configureScrolling()
            return view
        }

        func update(_ next: PhotoGrid) {
            let old = grid
            grid = next
            guard let view else { return }
            configureScrolling()
            if old.minimumTile != next.minimumTile { view.setCollectionViewLayout(layout(), animated: false) }
            if old.version != next.version {
                stop()
                index()
                view.reloadData()
            } else if old.selected != next.selected || old.turns != next.turns {
                view.reconfigureItems(at: view.indexPathsForVisibleItems)
            }
        }

        private func configureScrolling() {
            pan.isEnabled = grid.selecting
        }

        // As in Photos: a stroke that starts sideways selects, any other one scrolls with its momentum.
        // Once it has started it may go in every direction.
        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            let speed = pan.velocity(in: view)
            return abs(speed.x) > abs(speed.y)
        }

        private func index() {
            var total = 0
            offsets = grid.days.map { day in
                defer { total += day.assets.count }
                return total
            }
        }

        private func layout() -> UICollectionViewLayout {
            let minimum = grid.minimumTile
            return UICollectionViewCompositionalLayout { _, environment in
                let width = environment.container.effectiveContentSize.width - 16
                let columns = max(1, Int((width + 4) / (minimum + 4)))
                let side = max(1, floor((width - 4 * CGFloat(columns - 1)) / CGFloat(columns)))
                let item = NSCollectionLayoutItem(layoutSize: .init(widthDimension: .absolute(side), heightDimension: .absolute(side)))
                let row = NSCollectionLayoutGroup.horizontal(
                    layoutSize: .init(widthDimension: .fractionalWidth(1), heightDimension: .absolute(side)),
                    repeatingSubitem: item, count: columns)
                row.interItemSpacing = .fixed(4)
                let section = NSCollectionLayoutSection(group: row)
                section.interGroupSpacing = 4
                section.contentInsets = .init(top: 0, leading: 8, bottom: 10, trailing: 8)
                section.boundarySupplementaryItems = [NSCollectionLayoutBoundarySupplementaryItem(
                    layoutSize: .init(widthDimension: .fractionalWidth(1), heightDimension: .estimated(34)),
                    elementKind: UICollectionView.elementKindSectionHeader, alignment: .top)]
                return section
            }
        }

        func numberOfSections(in collectionView: UICollectionView) -> Int { grid.days.count }

        func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
            grid.days[section].assets.count
        }

        func collectionView(_ collectionView: UICollectionView, cellForItemAt path: IndexPath) -> UICollectionViewCell {
            collectionView.dequeueConfiguredReusableCell(using: cell, for: path, item: grid.days[path.section].assets[path.item])
        }

        func collectionView(_ collectionView: UICollectionView, viewForSupplementaryElementOfKind kind: String,
                            at path: IndexPath) -> UICollectionReusableView {
            collectionView.dequeueConfiguredReusableSupplementary(using: header, for: path)
        }

        func collectionView(_ collectionView: UICollectionView, didSelectItemAt path: IndexPath) {
            collectionView.deselectItem(at: path, animated: false)
            let id = grid.days[path.section].assets[path.item].localIdentifier
            if grid.selecting { grid.library.toggle(id) }
            else { grid.show(id) }
        }

        private func item(at point: CGPoint) -> Int? {
            guard let view else { return nil }
            let frames = view.indexPathsForVisibleItems.compactMap { path in
                view.layoutAttributesForItem(at: path).map { (index: offsets[path.section] + path.item, frame: $0.frame) }
            }
            return GridHit.index(at: point, in: frames)
        }

        @objc private func drag() {
            guard let view else { return }
            switch pan.state {
            case .began:
                let point = pan.location(in: view)
                let moved = pan.translation(in: view)
                guard let anchor = item(at: CGPoint(x: point.x - moved.x, y: point.y - moved.y)) else { return }
                grid.library.beginDrag(at: anchor)
                extend()
                link = CADisplayLink(target: self, selector: #selector(autoScroll))
                link?.add(to: .main, forMode: .common)
            case .changed:
                extend()
            default:
                stop()
            }
        }

        private func extend() {
            guard let view, let index = item(at: pan.location(in: view)), index != reached else { return }
            reached = index
            grid.library.updateDrag(to: index)
        }

        @objc private func autoScroll(_ link: CADisplayLink) {
            guard let view else { return stop() }
            let y = pan.location(in: view).y - view.contentOffset.y
            let above = max(0, edge - y)
            let below = max(0, y - (view.bounds.height - edge))
            let depth = min(1, max(above, below) / edge)
            guard depth > 0 else { return }
            // Faster the closer the finger is to the edge.
            let step = (80 + 1100 * depth * depth) * CGFloat(link.targetTimestamp - link.timestamp)
            let top = -view.adjustedContentInset.top
            let bottom = max(top, view.contentSize.height - view.bounds.height + view.adjustedContentInset.bottom)
            let target = min(bottom, max(top, view.contentOffset.y + (below > 0 ? step : -step)))
            guard target != view.contentOffset.y else { return }
            view.contentOffset.y = target
            view.layoutIfNeeded()
            extend()
        }

        func stop() {
            link?.invalidate()
            link = nil
            reached = nil
            grid.library.endDrag()
        }
    }
}
