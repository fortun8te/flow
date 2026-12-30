import AppKit
import SwiftUI

/// What Draw has so far, at the top of the screen for as long as it is on: how to draw until there is a drawing, then
/// every picture with its number. A click shows one large, with Copy, Open and Remove; Copy All takes every one. More
/// than fit in the strip open as a grid.
@MainActor
final class DrawTray: ObservableObject {
    struct Item: Identifiable {
        let id: UUID
        var image: NSImage?
        var failed = false
    }

    struct Actions {
        var remove: (UUID) -> Void = { _ in }
        var retry: (UUID) -> Void = { _ in }
        var copy: ([UUID]) -> Void = { _ in }
        var open: (UUID) -> Void = { _ in }
        var large: (UUID) async -> NSImage? = { _ in nil }
    }

    @Published fileprivate(set) var items: [Item] = []
    @Published fileprivate(set) var words: String?
    @Published fileprivate(set) var resting = false
    @Published fileprivate(set) var pasted = false
    @Published fileprivate(set) var spread = false
    @Published fileprivate(set) var shown: UUID?
    @Published fileprivate(set) var large: NSImage?
    @Published fileprivate(set) var copied = false
    fileprivate var actions = Actions()
    private var panel: NSPanel?
    private var quiet: DispatchWorkItem?
    private var hovered = false
    private static let hint = "Hold Left Shift and Draw"

    var windowID: CGWindowID? { panel.flatMap { $0.windowNumber > 0 ? CGWindowID($0.windowNumber) : nil } }
    var frame: CGRect? { panel?.frame }

    func start(_ actions: Actions) {
        self.actions = actions
        items = []
        reset()
        words = Self.hint
        open()
    }

    /// The pictures went in. They stay in reach for a moment, longer while the pointer is on them.
    func finish(_ pictures: [Item], actions: Actions, for seconds: TimeInterval = 7) {
        guard !pictures.isEmpty else { return }
        self.actions = actions
        items = pictures
        reset()
        words = nil
        pasted = true
        open()
        closeLater(seconds)
    }

    private func reset() { resting = false; pasted = false; spread = false; shown = nil; large = nil; copied = false }

    /// Test pictures only.
    func preview(_ pictures: [NSImage?], spread: Bool = false, shown: Int? = nil, pasted: Bool = false) {
        items = pictures.map { Item(id: UUID(), image: $0, failed: $0 == nil) }
        words = items.isEmpty ? Self.hint : nil
        self.spread = spread
        self.pasted = pasted
        if let shown { self.shown = items[shown].id; large = items[shown].image }
    }

    func add(_ id: UUID) {
        quiet?.cancel()
        words = nil
        resting = false
        shown = nil
        if let at = items.firstIndex(where: { $0.id == id }) { items[at].failed = false } else { items.append(Item(id: id)) }
        place()
    }

    func picture(_ image: NSImage, for id: UUID) {
        guard let at = items.firstIndex(where: { $0.id == id }) else { return }
        items[at].image = image
        items[at].failed = false
    }

    /// It stays, with its number and a way to try again.
    func fail(_ id: UUID) {
        guard let at = items.firstIndex(where: { $0.id == id }) else { return }
        items[at].failed = true
        place()
    }

    func remove(_ id: UUID) {
        items.removeAll { $0.id == id }
        if shown == id { shown = nil; large = nil }
        if items.isEmpty { words = Self.hint; spread = false }
        place()
    }

    /// A short answer that makes way for the pictures again.
    func say(_ line: String?, resting: Bool = false) {
        quiet?.cancel()
        self.resting = resting
        words = line
        place()
        guard line != nil else { return }
        let done = DispatchWorkItem { [weak self] in
            guard let self else { return }
            words = items.isEmpty ? Self.hint : nil
            place()
        }
        quiet = done
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6, execute: done)
    }

    func wait(_ line: String, for seconds: TimeInterval) {
        items = []
        reset()
        words = line
        open()
        closeLater(seconds)
    }

    private func closeLater(_ seconds: TimeInterval) {
        quiet?.cancel()
        let done = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if hovered || shown != nil || spread { closeLater(3); if !hovered { shown = nil; spread = false; place() } } else { close() }
        }
        quiet = done
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: done)
    }

    fileprivate func toggleSpread() { spread.toggle(); shown = nil; large = nil; place() }

    fileprivate func show(_ id: UUID) {
        guard shown != id else { shown = nil; large = nil; place(); return }
        guard let item = items.first(where: { $0.id == id }), item.image != nil else { return }
        shown = id
        large = item.image
        place()
        Task { [weak self] in
            guard let self, let sharp = await self.actions.large(id), self.shown == id else { return }
            self.large = sharp
        }
    }

    fileprivate func step(_ by: Int) {
        let there = items.filter { $0.image != nil }
        guard let shown, let at = there.firstIndex(where: { $0.id == shown }), there.indices.contains(at + by) else { return }
        show(there[at + by].id)
    }

    fileprivate func copy(_ ids: [UUID]) {
        actions.copy(ids)
        copied = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { [weak self] in self?.copied = false }
    }

    fileprivate func hover(_ on: Bool) { hovered = on }

    func dim(_ on: Bool) {
        guard let panel else { return }
        panel.ignoresMouseEvents = on
        NSAnimationContext.runAnimationGroup { $0.duration = 0.12; panel.animator().alphaValue = on ? 0.25 : 1 }
    }

    func close() {
        quiet?.cancel()
        panel?.close()
        panel = nil
        items = []
        words = nil
        hovered = false
        reset()
    }

    private func open() {
        if panel == nil {
            let new = NSPanel(contentRect: CGRect(x: 0, y: 0, width: 200, height: 40), styleMask: [.borderless, .nonactivatingPanel],
                              backing: .buffered, defer: false)
            new.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
            new.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            new.backgroundColor = .clear
            new.isOpaque = false
            new.hasShadow = false
            new.isReleasedWhenClosed = false
            new.contentView = DrawTrayHost(rootView: DrawTrayView(tray: self))
            panel = new
        }
        panel?.alphaValue = 1
        panel?.ignoresMouseEvents = false
        place()
        if let words, let panel { NSAccessibility.post(element: panel, notification: .announcementRequested, userInfo: [.announcement: words]) }
    }

    private func place() {
        guard let panel, let view = panel.contentView else { return }
        let mouse = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }) ?? NSScreen.main else { return }
        view.layoutSubtreeIfNeeded()
        let size = view.fittingSize
        panel.setFrame(CGRect(x: (screen.frame.midX - size.width / 2).rounded(), y: screen.visibleFrame.maxY - size.height - 2,
                              width: size.width, height: size.height), display: true)
        panel.orderFrontRegardless()
    }
}

/// The first click counts: the tray never becomes the active window.
private final class DrawTrayHost: NSHostingView<DrawTrayView> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

struct DrawTrayView: View {
    @ObservedObject var tray: DrawTray
    /// The newest ones in the strip; the rest is one click away.
    static let most = 6
    static let columns = 6

    var body: some View {
        VStack(spacing: 8) {
            strip
            if tray.spread { grid }
            if let shown = tray.shown, let at = tray.items.firstIndex(where: { $0.id == shown }) { one(tray.items[at], number: at + 1) }
        }
        .opacity(tray.resting ? 0.7 : 1)
        .padding(6)
        .background(Color(white: 0.07, opacity: 0.97), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(.white.opacity(0.14), lineWidth: 0.75))
        .shadow(color: .black.opacity(0.35), radius: 8, y: 3)
        .onHover { tray.hover($0) }
        .padding(12)
        .fixedSize()
        .environment(\.colorScheme, .dark)
    }

    private var strip: some View {
        HStack(spacing: 6) {
            if let words = tray.words {
                Text(words).font(.system(size: 13, weight: .medium)).foregroundStyle(.white.opacity(0.95)).padding(.horizontal, 9).fixedSize()
            }
            if !tray.items.isEmpty {
                if tray.pasted || tray.spread {
                    Text(title).font(.system(size: 13, weight: .medium)).monospacedDigit().foregroundStyle(.white.opacity(0.95)).padding(.horizontal, 7).fixedSize()
                }
                if tray.spread { Spacer(minLength: 0) } else {
                    ForEach(Array(tray.items.enumerated()).suffix(Self.most), id: \.element.id) { at, item in
                        DrawThumb(tray: tray, number: at + 1, item: item, size: CGSize(width: 56, height: 36))
                    }
                }
                let hidden = tray.items.count - Self.most
                if hidden > 0 { TrayButton(tray.spread ? "Show Less" : "+\(hidden)", help: "Show Every Drawing") { tray.toggleSpread() } }
                if tray.items.contains(where: { $0.image != nil }) {
                    TrayButton(tray.copied ? "Copied" : tray.items.count == 1 ? "Copy" : "Copy All", help: "Copy Every Drawing") { tray.copy(tray.items.map(\.id)) }
                }
            }
        }
        .frame(minHeight: 36)
        .frame(width: tray.spread ? CGFloat(Self.columns) * 110 - 6 : nil)
    }

    private var title: String {
        let n = tray.items.count
        return "\(n) \(n == 1 ? "Drawing" : "Drawings")\(tray.pasted ? " Pasted" : "")"
    }

    private var grid: some View {
        let rows = (tray.items.count + Self.columns - 1) / Self.columns
        let cells = LazyVGrid(columns: Array(repeating: GridItem(.fixed(104), spacing: 6), count: Self.columns), spacing: 6) {
            ForEach(Array(tray.items.enumerated()), id: \.element.id) { at, item in
                DrawThumb(tray: tray, number: at + 1, item: item, size: CGSize(width: 104, height: 68))
            }
        }
        let shownRows = tray.shown == nil ? 5 : 2
        return Group {
            if rows > shownRows { ScrollView { cells }.frame(height: CGFloat(shownRows) * 74 + 24) } else { cells }
        }.frame(width: CGFloat(Self.columns) * 110 - 6)
    }

    private func one(_ item: DrawTray.Item, number: Int) -> some View {
        VStack(spacing: 8) {
            if let image = tray.large ?? item.image {
                Image(nsImage: image).resizable().interpolation(.high).scaledToFit()
                    .frame(width: 654, height: 400)
                    .background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
            }
            HStack(spacing: 6) {
                Text("Drawing \(number)").font(.system(size: 13, weight: .medium)).monospacedDigit().foregroundStyle(.white.opacity(0.95)).padding(.leading, 7)
                Spacer(minLength: 0)
                TrayButton("‹", help: "Previous Drawing") { tray.step(-1) }
                TrayButton("›", help: "Next Drawing") { tray.step(1) }
                TrayButton("Copy", help: "Copy Drawing \(number)") { tray.copy([item.id]) }
                TrayButton("Open", help: "Open Drawing \(number) in Preview") { tray.actions.open(item.id) }
                if !tray.pasted { TrayButton("Remove", help: "Remove Drawing \(number)") { tray.actions.remove(item.id) } }
                TrayButton("Close", help: "Close") { tray.show(item.id) }
            }.frame(width: 654)
        }
    }
}

private struct TrayButton: View {
    let title: String
    let help: String
    let action: () -> Void
    @State private var hover = false

    init(_ title: String, help: String, action: @escaping () -> Void) { self.title = title; self.help = help; self.action = action }

    var body: some View {
        Button(action: action) {
            Text(title).font(.system(size: 12, weight: .medium)).monospacedDigit().foregroundStyle(.white.opacity(0.95))
                .padding(.horizontal, 10).frame(minWidth: 28, minHeight: 28)
                .background(.white.opacity(hover ? 0.2 : 0.11), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain).fixedSize().onHover { hover = $0 }.help(help).accessibilityLabel(help)
    }
}

private struct DrawThumb: View {
    let tray: DrawTray
    let number: Int
    let item: DrawTray.Item
    let size: CGSize
    @State private var hover = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        Button { item.failed ? tray.actions.retry(item.id) : tray.show(item.id) } label: {
            ZStack {
                shape.fill(.white.opacity(0.08))
                if let image = item.image { Image(nsImage: image).resizable().interpolation(.high).scaledToFill() }
                if item.failed {
                    Color.black.opacity(0.55)
                    Text("Retry").font(.system(size: 11, weight: .semibold)).foregroundStyle(.white).padding(.top, 8)
                }
            }
            .frame(width: size.width, height: size.height).clipShape(shape)
            .overlay(shape.strokeBorder(.white.opacity(tray.shown == item.id ? 0.9 : hover ? 0.5 : 0.14), lineWidth: tray.shown == item.id ? 1.5 : 0.75))
            .overlay(alignment: .topLeading) {
                Text("\(number)").font(.system(size: 10, weight: .bold)).monospacedDigit().foregroundStyle(.white)
                    .padding(.horizontal, 4).frame(minWidth: 15, minHeight: 15)
                    // A filled ring: a hairline stroke this small shows its corners.
                    .background { Capsule().fill(Color(white: 0.36)).overlay(Capsule().fill(Color(white: 0.08)).padding(0.5)) }
                    .padding(2)
            }
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .overlay(alignment: .topTrailing) {
            // Taking one out is a small button of its own: a click on the picture used to throw it away.
            if hover, !tray.pasted {
                Button { tray.actions.remove(item.id) } label: {
                    Image(systemName: "xmark").font(.system(size: 8, weight: .bold)).foregroundStyle(.white)
                        .frame(width: 17, height: 17).background(.black.opacity(0.8), in: Circle())
                }
                .buttonStyle(.plain).padding(2).help("Remove Drawing \(number)")
            }
        }
        .onHover { hover = $0 }
        .help(item.failed ? "Take Drawing \(number) Again" : "Show Drawing \(number)")
        .accessibilityLabel(item.failed ? "Take Drawing \(number) Again" : "Show Drawing \(number)")
    }
}
