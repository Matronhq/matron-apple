import AppKit
import SwiftUI
import MatronDesignSystem
import MatronModels
import MatronViewModels

/// What the window's chat header currently shows. One per window, owned by
/// `MacChatHeaderAccessory`; `nil` draws nothing.
@Observable @MainActor
final class MacChatHeaderModel {
    var props: MacChatToolbarProps?
    /// What the header carries where the sidebar toolbar can't draw the
    /// window's Back/Forward: the Coordinator page and the other
    /// full-width entries, whose 72 pt sidebar has no toolbar room, and any
    /// entry with the sidebar collapsed; `nil` everywhere else.
    var coordinatorPage: MacCoordinatorPageChrome?
    /// The item open on the Decisions page, where no chat column publishes.
    var item: MacItemHeaderProps?
    /// Extra room at the bar's leading edge, so its first capsule clears the
    /// window's close/minimise/zoom buttons wherever the header starts under
    /// them (a 72 pt sidebar, or none) — `MacChatHeaderAccessory.leadingClearance`.
    var leadingClearance: CGFloat = 0
}

/// The Coordinator page's header extras: the window's Back/Forward and New
/// Chat (the sidebar toolbar has no room for them there), and Your
/// requests on the page's chat.
struct MacCoordinatorPageChrome {
    var navigation: MacNavigationActions
    var newChat: () -> Void
    /// The Coordinator chat while its column is on screen; `nil` hides
    /// Your requests (a jump would land off screen).
    var requestsChatVM: ChatViewModel?
    /// The user's journal settings, beside `requestsChatVM`: the display
    /// mode sets where the page's chat starts, Quiet or Everything.
    var userSettings: UserSettingsStore? = nil

    /// What the header draws from this; closures aren't comparable.
    struct DrawnState: Equatable {
        var present: Bool
        var canGoBack: Bool
        var canGoForward: Bool
        var requestsChat: ObjectIdentifier?
        var userSettings: ObjectIdentifier?

        init(_ chrome: MacCoordinatorPageChrome?) {
            present = chrome != nil
            canGoBack = chrome?.navigation.canGoBack ?? false
            canGoForward = chrome?.navigation.canGoForward ?? false
            requestsChat = chrome?.requestsChatVM.map(ObjectIdentifier.init)
            userSettings = chrome?.userSettings.map(ObjectIdentifier.init)
        }
    }
}

/// The capsule the system toolbar used to draw around each item. Each one
/// also reports its frame, so the space BETWEEN capsules can stay title bar
/// — see `MacChatHeaderHostingView`.
struct MacChatHeaderGlass: ViewModifier {
    func body(content: Content) -> some View {
        glass(content)
            .background {
                GeometryReader { geo in
                    Color.clear.preference(key: MacChatHeaderCapsuleFrames.self,
                                           value: [geo.frame(in: .named(MacChatHeaderBar.coordinateSpace))])
                }
            }
    }

    @ViewBuilder private func glass(_ content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content.glassEffect(.regular, in: .capsule)
        } else {
            content.background(.regularMaterial, in: Capsule())
        }
    }
}

struct MacChatHeaderCapsuleFrames: PreferenceKey {
    static let defaultValue: [CGRect] = []
    static func reduce(value: inout [CGRect], nextValue: () -> [CGRect]) {
        value.append(contentsOf: nextValue())
    }
}

/// Where the header's capsules are, in the bar's own (top-left) coordinates.
/// Plain storage, not observable: only hit testing reads it.
@MainActor
final class MacChatHeaderHitRegions {
    var capsules: [CGRect] = []

    func contains(_ point: CGPoint) -> Bool {
        capsules.contains { $0.contains(point) }
    }
}

/// The system toolbar fades its items while the window is inactive — text a
/// little, icons a lot (measured off the old toolbar: title 0 → 75, icons
/// → 176 on white). The capsules themselves stay.
struct MacChatHeaderInactiveDim: ViewModifier {
    let opacity: Double
    @Environment(\.controlActiveState) private var controlActiveState

    func body(content: Content) -> some View {
        content.opacity(controlActiveState == .inactive ? opacity : 1)
    }
}

/// The chat header row: `MacChatToolbar`'s clusters, laid out the way the
/// window toolbar placed them. Reads the model in its own body, so a room
/// switch or a status frame re-renders this row and nothing else.
struct MacChatHeaderBar: View {
    static let coordinateSpace = "MacChatHeaderBar"
    /// The gap between the bar's edges and its outer capsules.
    static let edgeInset: CGFloat = 8

    let model: MacChatHeaderModel
    let hitRegions: MacChatHeaderHitRegions

    var body: some View {
        bar
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background { if Self.drawsBacking(model) { MacChatHeaderBacking() } }
            .coordinateSpace(name: Self.coordinateSpace)
            .onPreferenceChange(MacChatHeaderCapsuleFrames.self) { frames in
                MainActor.assumeIsolated { hitRegions.capsules = frames }
            }
    }

    /// The title bar is clear (`MacChatHeaderAccessory.installed`), so a
    /// transcript scrolled under a chat's header needs something behind the
    /// capsules. Not behind an open item's lone ⋯: the item runs up to the
    /// top of the window there, and a backing would bring the band back.
    static func drawsBacking(_ model: MacChatHeaderModel) -> Bool {
        model.props != nil || (model.item == nil && model.coordinatorPage != nil)
    }

    @ViewBuilder private var bar: some View {
        if let props = model.props {
            barContent(props: props)
        } else if let item = model.item {
            // The item's own ⋯ never displaces the window's Back/Forward:
            // with the sidebar collapsed they have nowhere else to go.
            HStack(spacing: 0) {
                if let page = model.coordinatorPage {
                    MacCoordinatorPageHeaderCluster(chrome: page)
                        .buttonStyle(.borderless)
                        .padding(.leading, Self.edgeInset + model.leadingClearance)
                }
                MacItemHeaderBar(props: item)
            }
        } else if let page = model.coordinatorPage {
            // No chat column publishing (no Coordinator set yet, or Tasks /
            // a sub-chat taking over a narrow detail): the header still
            // carries the window's Back/Forward and New Chat, which have
            // nowhere else to go on the Coordinator page.
            HStack {
                MacCoordinatorPageHeaderCluster(chrome: page)
                Spacer()
            }
            .buttonStyle(.borderless)
            .padding(.horizontal, Self.edgeInset)
            .padding(.leading, model.leadingClearance)
        }
    }

    @ViewBuilder private func barContent(props: MacChatToolbarProps) -> some View {
        let toolbar = MacChatToolbar(props: props)
        let page = model.coordinatorPage
        // Each group sits in a stack so the layout always sees three
        // subviews — an empty cluster is otherwise no subview at all.
        MacChatHeaderLayout {
            // Clear of the traffic lights; only this group moves, so the
            // title stays centred on the bar.
            HStack(spacing: 10) {
                if let page { MacCoordinatorPageHeaderCluster(chrome: page) }
                toolbar.modelItem
            }
            .padding(.leading, model.leadingClearance)
            HStack(spacing: 0) { toolbar.titleItem }
            HStack(spacing: 10) {
                toolbar.missionChipItem
                // Fixed, so the chip is the one thing in this group that
                // narrows when the title needs the room.
                HStack(spacing: 10) {
                    toolbar.roomsItem
                    toolbar.usageItem
                    // Only with the page's chat on screen: the shell hands
                    // no view model while Tasks or a sub-chat replace the
                    // column.
                    if let chatVM = page?.requestsChatVM {
                        MacCoordinatorRequestsCapsule(chatVM: chatVM, userSettings: page?.userSettings)
                    }
                    toolbar.buttonsItem
                    toolbar.subagentsCapsule
                }
                .fixedSize(horizontal: true, vertical: false)
            }
        }
        .buttonStyle(.borderless)
        // Insets and capsule paddings are measured off the system toolbar
        // this replaced, so the header did not move when it changed hands.
        .padding(.horizontal, Self.edgeInset)
    }
}

/// The strip behind a chat's header: the timeline's own ground, solid where
/// the capsules sit and fading out at the bottom edge, so text scrolling up
/// under the clear title bar slides away instead of running between the
/// capsules. Drawn inside the accessory, so it is not a click target
/// (`MacChatHeaderHostingView` passes everything but capsules through).
struct MacChatHeaderBacking: View {
    var body: some View {
        LinearGradient(stops: [.init(color: .matronTimelineTop, location: 0),
                               .init(color: .matronTimelineTop, location: 0.7),
                               .init(color: .matronTimelineTop.opacity(0), location: 1)],
                       startPoint: .top, endPoint: .bottom)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// Back/Forward and New Chat as a header capsule: the Coordinator page's stand-in for the sidebar toolbar, which
/// has no room there.
struct MacCoordinatorPageHeaderCluster: View {
    let chrome: MacCoordinatorPageChrome

    var body: some View {
        HStack(spacing: 14) {
            Button { chrome.navigation.goBack() } label: { Image(systemName: "chevron.backward") }
                .disabled(!chrome.navigation.canGoBack)
                .help("Back")
                .accessibilityLabel("Back")
            Button { chrome.navigation.goForward() } label: { Image(systemName: "chevron.forward") }
                .disabled(!chrome.navigation.canGoForward)
                .help("Forward")
                .accessibilityLabel("Forward")
            Button { chrome.newChat() } label: { Image(systemName: "square.and.pencil") }
                .help("New chat")
                .accessibilityLabel("New chat")
        }
        .modifier(MacChatHeaderInactiveDim(opacity: 0.5))
        .padding(.horizontal, 12)
        .frame(height: MacChatToolbar.clusterHeight)
        .modifier(MacChatHeaderGlass())
    }
}

/// Quiet / Everything on the Coordinator page: quiet shows the user's
/// messages, the replies to them and the cards that need them, and folds
/// the rest (`ChatViewModel.quietView`). The page starts where the display
/// mode says (`UserSettingsStore.coordinatorShowsQuiet`); a click only
/// peeks, until the next launch or display mode change, and is never saved.
/// Sits in the Your requests capsule.
struct MacCoordinatorQuietButton: View {
    let chatVM: ChatViewModel
    let userSettings: UserSettingsStore?
    /// The switch where no settings are at hand (tests).
    @State private var fallbackQuiet = true

    private var quiet: Bool { userSettings?.coordinatorShowsQuiet ?? fallbackQuiet }

    private func setQuiet(_ value: Bool) {
        if let userSettings {
            userSettings.peekCoordinator(quiet: value)
        } else {
            fallbackQuiet = value
        }
    }

    var body: some View {
        Button { setQuiet(!quiet) } label: {
            Image(systemName: quiet ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
        }
        .help(quiet ? "Quiet view: background events are folded. Click to show everything."
                    : "Showing everything. Click for the quiet view.")
        .accessibilityLabel("Quiet view")
        .accessibilityValue(quiet ? "On" : "Off")
        // Keyed to the chat: a Coordinator switched while the page is up
        // gets the same view. A jump that leaves the quiet view (a
        // milestone) peeks at Everything here too.
        .task(id: ObjectIdentifier(chatVM)) {
            chatVM.quietView = quiet
            chatVM.onLeaveQuietView = { setQuiet(false) }
        }
        .onChange(of: quiet) { _, value in chatVM.quietView = value }
        // The same chat may also be open as an ordinary chat, which shows
        // everything; the page sets it again when it comes back.
        .onDisappear {
            chatVM.quietView = false
            chatVM.onLeaveQuietView = nil
        }
    }
}

/// Quiet view and Your requests on the Coordinator page, one capsule:
/// the quiet switch, and the user's own messages in the Coordinator chat,
/// each with its answers.
struct MacCoordinatorRequestsCapsule: View {
    let chatVM: ChatViewModel
    var userSettings: UserSettingsStore? = nil
    @State private var showingRequests = false

    var body: some View {
        HStack(spacing: 14) {
            MacCoordinatorQuietButton(chatVM: chatVM, userSettings: userSettings)
            Button { showingRequests = true } label: { Image(systemName: "clock.arrow.circlepath") }
                .help("Your requests")
                .accessibilityLabel("Your requests")
                .popover(isPresented: $showingRequests, arrowEdge: .bottom) {
                    MacCoordinatorRequestsPopover(chatVM: chatVM) { showingRequests = false }
                }
        }
            .modifier(MacChatHeaderInactiveDim(opacity: 0.5))
            .padding(.horizontal, 12)
            .frame(height: MacChatToolbar.clusterHeight)
            .modifier(MacChatHeaderGlass())
    }
}

/// The Your requests popover: the user's own messages in the Coordinator
/// chat, newest first. A pick shows that request's answers; Show in chat
/// closes the popover and jumps the transcript to the message.
struct MacCoordinatorRequestsPopover: View {
    let chatVM: ChatViewModel
    let onDone: () -> Void

    @State private var requests: [OwnMessageSummary]?

    var body: some View {
        OwnRequestsBrowser(
            requests: requests,
            loadAnswers: { await chatVM.answers(to: $0) },
            onShowInChat: { request in
                onDone()
                Task { await chatVM.jumpToMessage(seq: request.seq) }
            })
        // A Coordinator switched while the popover is open drops any open
        // request: its seq means nothing in the new chat.
        .id(ObjectIdentifier(chatVM))
        .frame(width: 380, height: 480)
        // Keyed to the chat: a Coordinator switched while the popover is
        // open must not keep the old chat's list, whose seqs would jump
        // the new transcript somewhere unrelated.
        .task(id: ObjectIdentifier(chatVM)) {
            requests = nil
            requests = await chatVM.ownRequests()
        }
    }
}

/// The bar fills the whole strip, but only its capsules are header: a click
/// between them has to reach the title bar underneath, or most of the window's
/// title bar stops dragging the window and zooming on double-click.
final class MacChatHeaderHostingView: NSHostingView<MacChatHeaderBar> {
    var hitRegions: MacChatHeaderHitRegions?

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        guard hit === self, let hitRegions else { return hit }
        var local = convert(point, from: superview)
        if !isFlipped { local.y = bounds.height - local.y }
        return hitRegions.contains(local) ? hit : nil
    }
}

/// Leading group, title, trailing group — the title centred in the bar while
/// it fits, otherwise squeezed into the gap between the other two, which is
/// how the system toolbar placed its `.principal` item. The title has the
/// room first: the trailing group narrows (its mission chip gives way, down
/// to number-only) before the title truncates.
struct MacChatHeaderLayout: Layout {
    var gap: CGFloat = 10

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let height = subviews.map { $0.sizeThatFits(.unspecified).height }.max() ?? 0
        return CGSize(width: proposal.width ?? 0, height: proposal.height ?? height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 3 else { return }
        let leading = subviews[0].sizeThatFits(.unspecified).width
        let ideal = subviews[1].sizeThatFits(.unspecified).width
        let trailingMin = subviews[2].sizeThatFits(ProposedViewSize(width: 0, height: nil)).width
        let offered = Self.trailingWidth(total: bounds.width, leading: leading, title: ideal, trailingMin: trailingMin,
                                         trailingIdeal: subviews[2].sizeThatFits(.unspecified).width, gap: gap)
        let trailingProposal = ProposedViewSize(width: offered, height: nil)
        // What it takes of the offer: the chip skips widths that would show
        // only a sliver of its name.
        let trailing = subviews[2].sizeThatFits(trailingProposal).width
        subviews[0].place(at: CGPoint(x: bounds.minX, y: bounds.midY), anchor: .leading, proposal: .unspecified)
        subviews[2].place(at: CGPoint(x: bounds.maxX, y: bounds.midY), anchor: .trailing, proposal: trailingProposal)
        let span = Self.titleSpan(bounds: bounds.minX...bounds.maxX, leading: leading, trailing: trailing,
                                  ideal: ideal, gap: gap)
        subviews[1].place(at: CGPoint(x: (span.lowerBound + span.upperBound) / 2, y: bounds.midY), anchor: .center,
                          proposal: ProposedViewSize(width: span.upperBound - span.lowerBound, height: nil))
    }

    /// How wide the trailing group is offered: whatever the title's ideal
    /// width leaves, between the group's narrowest and its ideal. Pure so
    /// the title-first rule is testable without rendering.
    static func trailingWidth(total: CGFloat, leading: CGFloat, title: CGFloat, trailingMin: CGFloat,
                              trailingIdeal: CGFloat, gap: CGFloat) -> CGFloat {
        let gaps = (leading > 0 ? gap : 0) + (trailingIdeal > 0 ? gap : 0)
        return min(max(total - leading - title - gaps, trailingMin), trailingIdeal)
    }

    /// Where the title goes. Pure so the centring rule is testable without
    /// rendering.
    static func titleSpan(bounds: ClosedRange<CGFloat>, leading: CGFloat, trailing: CGFloat,
                          ideal: CGFloat, gap: CGFloat) -> ClosedRange<CGFloat> {
        let lo = bounds.lowerBound + leading + (leading > 0 ? gap : 0)
        let hi = max(lo, bounds.upperBound - trailing - (trailing > 0 ? gap : 0))
        let width = min(ideal, hi - lo)
        let mid = (bounds.lowerBound + bounds.upperBound) / 2
        let centre = min(max(mid, lo + width / 2), hi - width / 2)
        return (centre - width / 2)...(centre + width / 2)
    }
}

/// The accessory's root view — never a click target itself, for the same
/// reason as `MacChatHeaderHostingView`.
private final class MacChatHeaderContainerView: NSView {
    var onLayout: (() -> Void)?

    override func layout() {
        super.layout()
        onLayout?()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit === self ? nil : hit
    }
}

/// The window's ONE chat-header accessory: a native title-bar accessory,
/// right-aligned and as wide as the chat column, hosting `MacChatHeaderBar`.
/// It is installed once per window and never removed — adding or removing an
/// accessory re-lays the title bar, which is the cost this exists to avoid —
/// only hidden while no chat column is on screen.
@MainActor
final class MacChatHeaderAccessory: NSTitlebarAccessoryViewController {
    /// The unified title bar + toolbar strip.
    static let height: CGFloat = 52
    /// From the zoom button to the first capsule: where the system toolbar
    /// puts its first item (measured on macOS 26, zoom button ends at 79 pt,
    /// first item starts at 92 pt).
    static let trafficLightGap: CGFloat = 13

    let model = MacChatHeaderModel()
    let hitRegions = MacChatHeaderHitRegions()
    private(set) var hostingView: MacChatHeaderHostingView?
    private var widthConstraint: NSLayoutConstraint?
    private var trailingConstraint: NSLayoutConstraint?
    /// The window this header belongs to. In full screen the title bar, and
    /// this accessory with it, moves to a separate window that has no zoom
    /// button of its own and posts no full-screen notifications.
    private weak var ownerWindow: NSWindow?
    private let hosts = NSHashTable<NSView>.weakObjects()

    static func existing(in window: NSWindow) -> MacChatHeaderAccessory? {
        window.titlebarAccessoryViewControllers.lazy.compactMap { $0 as? MacChatHeaderAccessory }.first
    }

    static func installed(in window: NSWindow, width: CGFloat) -> MacChatHeaderAccessory {
        if let existing = existing(in: window) { return existing }
        let accessory = MacChatHeaderAccessory(width: width)
        accessory.ownerWindow = window
        window.addTitlebarAccessoryViewController(accessory)
        // A clear title bar over every page, so an open Decisions item can
        // run up to the top of the window instead of sitting under an empty
        // band. Window-wide on purpose: macOS 26 does not redraw its light
        // scroll-edge strip once a window's title bar has been transparent,
        // so a Decisions-only switch left every later chat clear anyway.
        window.titlebarAppearsTransparent = true
        return accessory
    }

    private init(width: CGFloat) {
        super.init(nibName: nil, bundle: nil)
        let hosting = MacChatHeaderHostingView(rootView: MacChatHeaderBar(model: model, hitRegions: hitRegions))
        hosting.hitRegions = hitRegions
        hostingView = hosting
        // The bar fills whatever the accessory is; it must not size it.
        hosting.sizingOptions = []
        hosting.translatesAutoresizingMaskIntoConstraints = false
        let container = MacChatHeaderContainerView(frame: NSRect(x: 0, y: 0, width: width, height: Self.height))
        container.addSubview(hosting)
        let widthConstraint = container.widthAnchor.constraint(equalToConstant: width)
        let trailingConstraint = hosting.trailingAnchor.constraint(equalTo: container.trailingAnchor)
        NSLayoutConstraint.activate([
            hosting.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            trailingConstraint,
            hosting.topAnchor.constraint(equalTo: container.topAnchor),
            hosting.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            widthConstraint,
        ])
        self.widthConstraint = widthConstraint
        self.trailingConstraint = trailingConstraint
        layoutAttribute = .right
        view = container
        // Not inside the title bar's layout pass: the clearance re-renders
        // the bar, and AppKit skips a re-entrant layout (see the installer).
        container.onLayout = { [weak self] in
            DispatchQueue.main.async { self?.updateLeadingClearance() }
        }
        for name in [NSWindow.didResizeNotification, NSWindow.didEnterFullScreenNotification,
                     NSWindow.didExitFullScreenNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(windowGeometryChanged(_:)),
                                                   name: name, object: nil)
        }
    }

    @objc private func windowGeometryChanged(_ note: Notification) {
        guard let window = note.object as? NSWindow, window === ownerWindow || window === view.window else { return }
        // The title bar settles after the notification; read it once it has.
        DispatchQueue.main.async { [weak self] in self?.updateLeadingClearance() }
    }

    /// The header is as wide as the detail column, so on the full-width
    /// pages (a 72 pt sidebar) and with the sidebar collapsed it starts under
    /// the traffic lights. Measured off the real buttons on every layout, so
    /// it holds at any width, in full screen, and wherever macOS puts them.
    func updateLeadingClearance() {
        // In full screen the title bar moves to its own window, so each
        // frame is read through the window it is in.
        guard let window = ownerWindow ?? view.window, let hostingView, let hostWindow = hostingView.window else { return }
        // If full screen has moved the buttons into the title bar's own
        // window, ask that window for them.
        let zoom = window.standardWindowButton(.zoomButton) ?? hostWindow.standardWindowButton(.zoomButton)
        let zoomMaxX = zoom.flatMap { button -> CGFloat? in
            guard let buttonWindow = button.window else { return nil }
            return buttonWindow.convertToScreen(button.convert(button.bounds, to: nil)).maxX
        }
        let barMinX = hostWindow.convertToScreen(hostingView.convert(hostingView.bounds, to: nil)).minX
        let clearance = Self.leadingClearance(zoomMaxX: zoomMaxX, barMinX: barMinX)
        if abs(model.leadingClearance - clearance) > 0.5 { model.leadingClearance = clearance }
    }

    /// The extra leading room that puts the bar's first capsule
    /// `trafficLightGap` past the zoom button; none when the bar already
    /// starts clear of it, or the window has no zoom button.
    static func leadingClearance(zoomMaxX: CGFloat?, barMinX: CGFloat) -> CGFloat {
        guard let zoomMaxX else { return 0 }
        return max(0, (zoomMaxX + trafficLightGap - (barMinX + MacChatHeaderBar.edgeInset)).rounded(.up))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// The title bar sizes a `.right` accessory from its view's FRAME; the
    /// constraint alone leaves it at its install-time width.
    /// `trailingInset` is a panel beside the chat column (the markdown
    /// preview): the accessory spans it too, since it is pinned to the
    /// window's trailing edge, but the bar stops short of it.
    func setWidth(_ width: CGFloat, trailingInset: CGFloat = 0) {
        let inset = max(0, trailingInset)
        if trailingConstraint?.constant != -inset { trailingConstraint?.constant = -inset }
        let total = width + inset
        guard width > 0, abs(view.frame.width - total) > 0.5 else { return }
        widthConstraint?.constant = total
        view.setFrameSize(NSSize(width: total, height: view.frame.height))
        // A resize re-lays the title bar: see `MacDetailColumnLog`.
        MacDetailColumnLog.note("header width \(Int(total))")
    }

    func attach(_ host: NSView) {
        hosts.add(host)
        if isHidden { MacDetailColumnLog.note("header shown") }
        isHidden = false
    }

    /// The last host leaving (another tab replaced the split view) empties
    /// and hides the header rather than leaving the old chat's title up.
    func detach(_ host: NSView) {
        hosts.remove(host)
        guard hosts.allObjects.isEmpty else { return }
        model.props = nil
        model.item = nil
        isHidden = true
        MacDetailColumnLog.note("header hidden")
    }
}

/// A `MacChatHeaderHost`'s line to its window's accessory. The host can
/// publish before its tracker view has reached a window, so the latest props
/// are held here and handed over on attach.
@MainActor
final class MacChatHeaderLink {
    private var latest: MacChatToolbarProps?
    private var latestPage: MacCoordinatorPageChrome?
    private var latestItem: MacItemHeaderProps?
    weak var accessory: MacChatHeaderAccessory? {
        didSet {
            if let latest { accessory?.model.props = latest }
            accessory?.model.coordinatorPage = latestPage
            accessory?.model.item = latestItem
        }
    }

    func publishItem(_ item: MacItemHeaderProps?) {
        latestItem = item
        accessory?.model.item = item
    }

    func publishCoordinatorPage(_ page: MacCoordinatorPageChrome?) {
        latestPage = page
        accessory?.model.coordinatorPage = page
    }

    func publish(_ props: MacChatToolbarProps?) {
        latest = props
        accessory?.model.props = props
    }
}

/// Finds (or installs) the window's accessory from inside the SwiftUI tree and
/// keeps its width on the chat column's.
struct MacChatHeaderAccessoryInstaller: NSViewRepresentable {
    let link: MacChatHeaderLink
    let width: CGFloat
    var trailingInset: CGFloat = 0

    /// Every change here touches the title bar, which re-lays the window —
    /// and these callbacks arrive while the window's own hosting view is
    /// mid-render, where AppKit skips a re-entrant layout pass. So the tracker
    /// only notes what changed and reconciles on the next main-queue turn.
    final class Tracker: NSView {
        var link: MacChatHeaderLink?
        var width: CGFloat = 0 {
            didSet { if width != oldValue { scheduleSync() } }
        }
        var trailingInset: CGFloat = 0 {
            didSet { if trailingInset != oldValue { scheduleSync() } }
        }
        /// Set when SwiftUI is done with this view, whether or not AppKit has
        /// taken it out of the window yet.
        var dismantled = false {
            didSet { scheduleSync() }
        }
        private weak var attached: MacChatHeaderAccessory?
        private var syncScheduled = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            scheduleSync()
        }

        func scheduleSync() {
            guard !syncScheduled else { return }
            syncScheduled = true
            DispatchQueue.main.async { [self] in
                syncScheduled = false
                sync()
            }
        }

        private func sync() {
            guard let window, !dismantled else {
                attached?.detach(self)
                attached = nil
                return
            }
            if let attached, attached !== MacChatHeaderAccessory.existing(in: window) {
                attached.detach(self)
                self.attached = nil
            }
            let accessory = MacChatHeaderAccessory.installed(in: window, width: width)
            accessory.setWidth(width, trailingInset: trailingInset)
            guard attached == nil else { return }
            accessory.attach(self)
            attached = accessory
            link?.accessory = accessory
        }
    }

    func makeNSView(context: Context) -> Tracker {
        let tracker = Tracker()
        tracker.link = link
        tracker.width = width
        tracker.trailingInset = trailingInset
        return tracker
    }

    func updateNSView(_ tracker: Tracker, context: Context) {
        tracker.width = width
        tracker.trailingInset = trailingInset
    }

    static func dismantleNSView(_ tracker: Tracker, coordinator: ()) {
        tracker.dismantled = true
    }
}

/// Wraps the detail column: whatever chat column is mounted inside publishes
/// `MacChatToolbarPreference`, and this forwards it to the window's header
/// accessory. The link lives in this view's own `@State` on purpose: held by
/// `MacChatListView` instead, every title / badge / status change would
/// re-evaluate that whole root view, sidebar included.
struct MacChatHeaderHost<Content: View>: View {
    /// The Coordinator page's header extras, or `nil` when the sidebar
    /// toolbar carries Back/Forward (every entry but the full-width ones —
    /// `MacChatListView.showsNavColumnOnly`).
    var coordinatorPage: MacCoordinatorPageChrome? = nil
    @ViewBuilder let content: Content
    @State private var link = MacChatHeaderLink()
    /// A markdown panel beside this column (`MacMarkdownPreviewInspector`).
    @Environment(\.macHeaderTrailingInset) private var trailingInset

    var body: some View {
        let link = link
        let page = coordinatorPage
        content
            // Keyed on what's drawn; the closures only call back into the
            // shell's shared state, so an older copy acts the same.
            .onChange(of: MacCoordinatorPageChrome.DrawnState(page), initial: true) {
                link.publishCoordinatorPage(page)
            }
            .background {
                GeometryReader { geo in
                    MacChatHeaderAccessoryInstaller(link: link, width: geo.size.width, trailingInset: trailingInset)
                }
            }
            .onPreferenceChange(MacChatToolbarPreference.self) { props in
                MainActor.assumeIsolated { link.publish(props) }
            }
            .onPreferenceChange(MacItemHeaderPreference.self) { item in
                MainActor.assumeIsolated { link.publishItem(item) }
            }
    }
}
