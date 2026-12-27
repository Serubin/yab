import QuartzCore
import SwiftUI

/// All Tabs over the page, as Arc Search's gallery (TabGalleryLayout,
/// TabGalleryMotion): the cards on the space's own ground, each with its
/// site's icon over it and the focus card's title. The phone's bottom bar
/// has New Tab, spaces and Done, with Settings at the top; the tablet
/// retains its own controls. Swipe sideways to bring older
/// tabs to the focus, a card up to close it, tap one to open it. Pictures
/// only, never live pages: each card's last picture (TabStack.picture), and
/// a card that has none warms up under the ground (TabWarmup) and
/// cross-fades from its icon. While it is up it draws the stack's glass
/// circle too, under the cards, so they can come out of it and fly back in.
struct TabGalleryLayer: View {
    @Environment(AppModel.self) private var app
    @Environment(\.colorScheme) private var colorScheme
    private enum Hold: Equatable { case scroll(from: CGFloat), page(from: CGFloat), card(Tab.ID, from: CGFloat), none }
    /// A space's deck beside the shown one, while the spaces page.
    private struct SideDeck: Identifiable {
        let page: Int
        let gallery: TabStack.Gallery
        let tabs: [Tab]
        let layout: TabGalleryLayout
        let poses: [TabCardPose]
        var id: Space.ID { gallery.space }
    }
    @State private var hold: Hold?

    private typealias G = Metrics.TabGallery

    var body: some View {
        GeometryReader { geo in
            let stack = TabStack.of(app)
            ZStack {
                if TabOverviewPinch.enabled {
                    TabOverviewPinchHost(stack: stack)
                        .frame(width: 0, height: 0)
                }
                if let gallery = stack.gallery {
                    content(stack, gallery, geo.size)
                }
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(TabStack.of(app).gallery != nil)
    }

    /// The spaces as pages (Safari's tab groups): where among them All Tabs
    /// stands, in pages. The stack's own offset while a finger on the ground
    /// holds them or they glide home; the capsule's lens while a finger
    /// holds it or it travels; else the shown space's own place.
    private func pagePosition(_ stack: TabStack, current: Int) -> CGFloat {
        let driver = CardCapsuleDriver.foot
        let lens = driver.pose.f, offset = stack.pageOffset
        if offset != 0 { return CGFloat(current) + offset }
        return driver.touching || driver.moving ? lens : CGFloat(current)
    }

    private func galleryLayout(_ stack: TabStack, _ size: CGSize, count: Int) -> TabGalleryLayout {
        TabGalleryLayout(screen: size, count: count,
                         verticalControls: app.workspace.galleryVerticalControls, leadingRail: app.workspace.leadingRail,
                         circle: app.workspace.statusColumn ? stack.stackGeometry.circle : nil,
                         across: app.workspace.galleryAcross)
    }

    private func content(_ stack: TabStack, _ g: TabStack.Gallery, _ size: CGSize) -> some View {
        let tabs = stack.cards(of: g)
        let layout = galleryLayout(stack, size, count: tabs.count)
        let poses = tabs.enumerated().map { i, tab in stack.pose(i, of: tab, in: g, layout: layout) }
        let dark = TabGalleryGround.isDark(app)
        let at = g.phase == .open
        let phonePicker = !app.workspace.tabletControls && !app.browser.space.isPrivate && app.field.sheetAllowed
        // The computer tapped: the cards give way through a blur, in place, to the
        // spaces sidebar, whose own controls stand where these are.
        let leaving = stack.toSidebar
        let leaveBlur = leaving ? Metrics.NewTab.sidebarBlur : 0
        let leaveOpacity: Double = leaving ? 0 : 1
        let foot = phonePicker ? TabGalleryLayout(screen: size, count: 0, verticalControls: false) : layout
        let seated = stack.seatedCards(g, layout: layout)
        // Spaces as pages: every deck stands a screen from the next, in the
        // capsule's order, and they move as one under a finger on the ground
        // or with the capsule's lens. The decks in sight beside the shown one
        // are drawn as they will stand once theirs is the shown one.
        let pages = stack.galleryPages
        // The gallery's own deck, and the page All Tabs stands on: Chats, the
        // first, keeps the gallery's space for Done to go back to.
        let own = pages.firstIndex(of: g.space)
        let current = own == nil ? nil : stack.galleryOnChats && app.aiEnabled ? pages.firstIndex(of: NewTabPager.chatsPage) : own
        let pagePlace = phonePicker && at && !leaving ? current.map { pagePosition(stack, current: $0) } : nil
        let place = pagePlace ?? CGFloat(current ?? 0)
        let low = Int(place.rounded(.down)), between = place - CGFloat(low)
        let sides: [SideDeck] = pagePlace == nil ? [] : [low, low + 1].compactMap { page in
            guard page != own, pages.indices.contains(page), pages[page] != NewTabPager.chatsPage, abs(CGFloat(page) - place) < 1,
                  let deck = stack.restingGallery(pages[page]) else { return nil }
            let cards = stack.cards(of: deck)
            let layout = galleryLayout(stack, size, count: cards.count)
            return SideDeck(page: page, gallery: deck, tabs: cards, layout: layout,
                            poses: cards.enumerated().map { i, tab in stack.pose(i, of: tab, in: deck, layout: layout) })
        }
        // Cards run past the screen's edges, so two decks a screen apart lay
        // over each other as they turned (a phone, 2026-11-10). They stand
        // as far apart as it takes for one's last card to clear the next
        // one's first, and no nearer than a screen.
        let reach = { (page: Int) -> (min: CGFloat, max: CGFloat) in
            let rects = (page == own ? poses : sides.first { $0.page == page }?.poses ?? [])
                .filter { $0.opacity > 0.01 }.map(\.rect)
            return (min(0, rects.map(\.minX).min() ?? 0), max(size.width, rects.map(\.maxX).max() ?? 0))
        }
        let pitch = min(max(size.width, reach(low).max - reach(low + 1).min + G.deckGap), 2 * size.width)
        let shift = { (page: Int) -> CGFloat in
            page == low ? -between * pitch : page == low + 1 ? (1 - between) * pitch : CGFloat(page - low) * 2 * size.width
        }
        let paged = pagePlace == nil ? 0 : shift(own ?? 0)
        let chatsShown = app.aiEnabled && pagePlace != nil && pages.indices.contains(low) && pages[low] == NewTabPager.chatsPage
        // What the pages' own controls leave free, as the sidebar's Chats has it.
        let chatsTop = SpacePagesCard.capsuleTop + Metrics.NewTab.highest + Metrics.touch + 8
        // The circle shows + when there is no tab at all; one tab stands in it
        // as it will on the page's button, so nothing swaps as All Tabs goes.
        let plusInCircle = tabs.isEmpty
        let lone = tabs.count == 1 ? tabs.first : nil
        // Drawn again as pictures come (read from the disk, warmed up).
        _ = stack.pictures
        // Only the cards that can show draw a picture (TabGalleryLayout.draws).
        // Closing, the cards flying into the stack's circle and the one
        // growing show their pages too, wherever they stood.
        let images = tabs.enumerated().map { i, tab in
            let flies = g.phase == .closing && (g.roles[tab.id] ?? .other) != .other
            return flies || layout.draws(i, focus: g.focus) ? stack.picture(tab) : nil
        }
        // Closing, the card opened grows into the whole page: the circle, its
        // gear and its seated cards go over it (the chrome is over the page),
        // still under the cards flying in, which lay on it. Under it the
        // circle was hidden from its first frames until All Tabs was gone.
        let chosenZ = g.phase == .closing ? tabs.firstIndex { $0.id == g.chosen }.map { poses[$0].z } : nil
        let circleZ = { (z: Double) in chosenZ.map { $0 + (z + 3.5) / 4 } ?? z }
        return ZStack(alignment: .topLeading) {
            // Where cards with no picture load out of sight, under the ground.
            TabWarmupStageView(stack: stack)
                .frame(width: size.width, height: size.height)
                .position(x: size.width / 2, y: size.height / 2)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
                .zIndex(-20)
            // The ground: whole over the page's content area at once; under
            // the chrome's row it comes in over the first sixth of the way. It
            // came with the bar, and a plate dragged up left the page showing
            // there as a lighter band with a hard top edge, under the foot's
            // own controls, long after the card had lifted off it (2026-11-10).
            // The page's own ground, and between two one giving way to the
            // other as far as the decks have gone.
            ZStack {
                if pagePlace != nil, pages.indices.contains(low) {
                    ground(page: low, pages: pages)
                    if between > 0, pages.indices.contains(low + 1) {
                        ground(page: low + 1, pages: pages).opacity(Double(between))
                    }
                } else {
                    TabGalleryGround(space: app.browser.space, dark: colorScheme == .dark)
                }
            }
                .mask {
                    VStack(spacing: 0) {
                        Rectangle().frame(height: layout.content.maxY)
                        Rectangle().opacity(Double(min(1, g.bar * 6)))
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture { stack.chooseFront() }
                .accessibilityHidden(true)
                .zIndex(-10)
            circle(stack.stackGeometry.circle, offset: stack.circleOffset(g), plus: plusInCircle, lone: lone.flatMap(stack.picture),
                   hasLone: lone != nil, isPrivate: app.browser.space.isPrivate)
                .zIndex(circleZ(-3))
            ForEach(seated) { card in
                face(card.tab, pose: card.pose, image: stack.picture(card.tab), screen: size)
                    .opacity(card.pose.opacity)
                    .blur(radius: leaveBlur)
                    .opacity(leaveOpacity)
                    .rotationEffect(.degrees(Double(card.pose.angle)))
                    .position(x: card.pose.rect.midX, y: card.pose.rect.midY)
                    .offset(x: paged)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    .zIndex(circleZ(card.pose.z))
            }
            ForEach(Array(tabs.enumerated()), id: \.element.id) { i, tab in
                card(tab, pose: poses[i], image: images[i], screen: size, ink: dark ? Ink.onDark : Ink.primary,
                     stack: stack, tappable: g.phase != .closing)
                    .offset(x: paged)
                    .blur(radius: leaveBlur)
                    .opacity(leaveOpacity)
                    .zIndex(poses[i].z)
            }
            ForEach(sides) { side in
                ForEach(Array(side.tabs.enumerated()), id: \.element.id) { i, tab in
                    let pose = stack.pose(i, of: tab, in: side.gallery, layout: side.layout)
                    card(tab, pose: pose, image: side.layout.draws(i, focus: side.gallery.focus) ? stack.picture(tab) : nil,
                         screen: size, ink: dark ? Ink.onDark : Ink.primary, stack: stack, tappable: false)
                        .offset(x: shift(side.page))
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                        .zIndex(pose.z)
                }
            }
            // Chats, the page before the spaces: the chats themselves, as the
            // sidebar lists them, a page beside the first space's deck.
            if chatsShown {
                ChatsPage(top: chatsTop, bottomRoom: size.height - foot.plus.minY + 12)
                    .frame(width: size.width, height: size.height)
                    .position(x: size.width / 2, y: size.height / 2)
                    .offset(x: shift(0))
                    .allowsHitTesting(stack.galleryOnChats)
                    .accessibilityHidden(!stack.galleryOnChats)
                    .zIndex(5_000)
            }
            // Its target belongs to All Tabs as soon as the bar starts coming in.
            if phonePicker {
                // The sidebar's controls stand in these places and take over at once.
                let hand: CGFloat = leaving ? 0 : 1
                plus(stack, layout: foot, shown: TabGalleryTiming.swap(g.bar * hand), accessible: at && !leaving, rect: foot.chats)
                    .animation(nil, value: leaving)
                    .zIndex(10_000)
                // The spaces' own capsule, as their foot has it: the gallery's space under its lens.
                let spaces = app.browser.spaces.filter { !$0.isPrivate }
                let lensPage = current ?? 0
                // Its lens goes with the decks a finger on the ground moves.
                CardCapsule(names: (app.aiEnabled ? ["Chats"] : []) + spaces.map(\.name), current: lensPage, position: CGFloat(lensPage) + stack.pageOffset,
                            width: SpacesFootBar.capsuleWidth(foot), dark: false, bare: true, shared: .foot) { i in
                    if pages.indices.contains(i) {
                        if pages[i] == NewTabPager.chatsPage { stack.showGalleryChats(lens: CardCapsuleDriver.foot.pose.f) }
                        else { stack.selectGallerySpace(pages[i], lens: CardCapsuleDriver.foot.pose.f) }
                    }
                } sheetDrag: { _, _, _ in } about: {} settings: {}
                .opacity(Double(TabGalleryTiming.swap(g.bar * hand)))
                .blur(radius: TabGalleryTiming.swapBlur * (1 - TabGalleryTiming.swap(g.bar * hand)))
                .animation(nil, value: leaving)
                .position(x: SpacesFootBar.capsuleMidX(foot), y: foot.plus.midY)
                .allowsHitTesting(at && !leaving)
                .accessibilityHidden(!at || leaving)
                .accessibilityIdentifier("tabs.spaces")
                .zIndex(10_000)
                // Settings at the top left, the computer (the spaces sidebar) at the
                // top right: where the sidebar's Settings and dots stand.
                let sides = app.workspace.sides(ofSurface: size.width)
                chats(stack, layout: foot, shown: g.phase == .closing ? 0 : g.bar * hand, accessible: at && !leaving, ink: dark ? Ink.onDark : Ink.primary,
                      rect: SpacePagesCard.headButton(right: false, width: size.width, sides: sides))
                    .animation(nil, value: leaving)
                    .zIndex(10_000)
                sidebar(stack, shown: g.phase == .closing ? 0 : g.bar, accessible: at && !leaving, ink: dark ? Ink.onDark : Ink.primary,
                        rect: SpacePagesCard.headButton(right: true, width: size.width, sides: sides))
                    .blur(radius: leaveBlur)
                    .opacity(leaveOpacity)
                    .zIndex(10_000)
            } else {
                plus(stack, layout: layout, shown: g.bar, accessible: g.phase != .closing)
                    .zIndex(10_000)
                chats(stack, layout: layout, shown: g.bar, accessible: at, ink: dark ? Ink.onDark : Ink.primary)
                    .zIndex(10_000)
            }
            // Where the circle is: over its glass, under the cards flying into
            // it. Closing, its glass gives way to the circle's as the bar comes
            // back, its glyph is gone in 0.1 s, before the cards land.
            gear(stack, layout: foot, shown: phonePicker && leaving ? 0 : phonePicker ? TabGalleryTiming.swap(g.bar) : g.bar, accessible: at && !leaving, ink: dark ? Ink.onDark : Ink.primary,
                 glyph: g.phase == .closing ? Double(g.barFrom) * max(0, 1 - g.time / TabGalleryTiming.othersFade) : 1)
                .animation(nil, value: leaving)
                .zIndex(circleZ(-2.5))
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .contentShape(Rectangle())
        .simultaneousGesture(drag(stack, g, layout, stack.galleryOnChats ? [] : tabs, width: size.width, capsule: phonePicker && at && !leaving
            ? CGRect(x: (size.width - SpacesFootBar.capsuleWidth(foot)) / 2, y: foot.plus.midY - Metrics.Column.barHeight / 2,
                     width: SpacesFootBar.capsuleWidth(foot), height: Metrics.Column.barHeight) : nil))
        .environment(\.colorScheme, dark ? .dark : .light)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("tabs.gallery")
        .accessibilityAddTraits(.isModal)
        .accessibilityAction(.escape) { stack.chooseFront() }
    }

    /// A page's ground: the space's own, or Chats' quiet one as the sidebar has it.
    @ViewBuilder private func ground(page: Int, pages: [Space.ID]) -> some View {
        if let space = app.browser.space(pages[page]) {
            TabGalleryGround(space: space, dark: colorScheme == .dark)
        } else {
            SpacePagesBackground(spaces: [], pages: [NewTabPager.chatsPage], position: 0)
        }
    }

    /// + in its wide glass capsule, where the plate's middle is.
    private func plus(_ stack: TabStack, layout: TabGalleryLayout, shown: CGFloat, accessible: Bool, rect given: CGRect? = nil) -> some View {
        let rect = given ?? layout.plus
        return Button {
            stack.galleryNewTab(from: rect)
        } label: {
            Glyph(.plusMedium, size: Metrics.Chrome.spaceEmoji, color: Ink.primary)
                .frame(width: rect.width, height: rect.height)
                .contentShape(Capsule(style: .continuous))
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: Capsule(style: .continuous))
        .opacity(Double(shown))
        .position(x: rect.midX, y: rect.midY)
        .allowsHitTesting(accessible)
        .accessibilityLabel("New Tab")
        .accessibilityIdentifier("tabs.new")
        .accessibilityHidden(!accessible)
    }

    /// The computer at the top right: the spaces sidebar, keyboard down, as
    /// the plate's swipe up opens it, grown from the button over the cards.
    private func sidebar(_ stack: TabStack, shown: CGFloat, accessible: Bool, ink: Color, rect: CGRect) -> some View {
        Button {
            stack.gallerySidebar(from: rect)
        } label: {
            Glyph(mac: MacGlyph.yabLaptop, size: Metrics.Chrome.spaceEmoji, color: ink)
                .frame(width: rect.width, height: rect.height)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: Circle())
        .opacity(Double(shown))
        .position(x: rect.midX, y: rect.midY)
        .allowsHitTesting(accessible)
        .accessibilityLabel("Spaces")
        .accessibilityIdentifier("tabs.sidebar")
        .accessibilityHidden(!accessible)
    }

    /// Chats on their glass at the bar's left: the spaces open on their Chats
    /// page, grown from the button, over the cards (as New Tab from +).
    private func chats(_ stack: TabStack, layout: TabGalleryLayout, shown: CGFloat, accessible: Bool, ink: Color, rect given: CGRect? = nil) -> some View {
        let rect = given ?? layout.chats
        let settings = app.field.sheetAllowed
        return Button {
            if settings { stack.gallerySettings() } else if app.aiEnabled { stack.galleryChats(from: rect) }
        } label: {
            Glyph(settings ? SettingsFieldRow.glyph : .bubbles, size: Metrics.Chrome.spaceEmoji, color: ink)
                .frame(width: rect.width, height: rect.height)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: Circle())
        .opacity(Double(shown) * (settings || app.aiEnabled ? 1 : 0))
        .position(x: rect.midX, y: rect.midY)
        .allowsHitTesting(accessible && (settings || app.aiEnabled))
        .accessibilityLabel(settings ? "Settings" : "Chats")
        .accessibilityIdentifier(settings ? "tabs.settings" : "tabs.chats")
        .accessibilityHidden(!accessible || !settings && !app.aiEnabled)
    }

    /// Settings' gear on its glass, at the bar's right as Arc's is; Settings
    /// opens over All Tabs and closes back to it.
    private func gear(_ stack: TabStack, layout: TabGalleryLayout, shown: CGFloat, accessible: Bool, ink: Color, glyph: Double) -> some View {
        let rect = layout.gear
        let done = app.field.sheetAllowed
        return Button {
            if done { stack.chooseFront() } else { stack.gallerySettings() }
        } label: {
            Group {
                if done {
                    Image(systemName: "checkmark")
                        .font(.system(size: 19, weight: .semibold))
                        .foregroundStyle(.white)
                } else {
                    Glyph(SettingsFieldRow.glyph, size: Metrics.Chrome.spaceEmoji, color: ink)
                }
            }
            .opacity(shown > 0 ? min(1, glyph / Double(shown)) : 0)
            .frame(width: rect.width, height: rect.height)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .glassEffect(done ? .regular.tint(Color.accentColor).interactive() : .regular.interactive(), in: Circle())
        .opacity(Double(shown))
        .position(x: rect.midX, y: rect.midY)
        .allowsHitTesting(accessible)
        .accessibilityLabel(done ? "Done" : "Settings")
        .accessibilityIdentifier(done ? "tabs.done" : "tabs.settings")
        .accessibilityHidden(!accessible)
    }

    /// The stack's glass circle where the chrome's right button is (lent to
    /// All Tabs meanwhile, ChromePlusControl.lent): as much of it shows as of
    /// the chrome, and it comes up from below as All Tabs closes on the top
    /// card. The same glass as the button's, Private's dark one.
    private func circle(_ rect: CGRect, offset: CGFloat, plus: Bool, lone: UIImage?, hasLone: Bool, isPrivate: Bool) -> some View {
        typealias M = Metrics.TabStack
        return ZStack {
            Color.clear
            if plus { Glyph(.plusMedium, size: Metrics.Chrome.spaceEmoji, color: isPrivate ? Ink.onDark : Ink.primary) }
            if hasLone {
                // The lone tab's card, as the stack's button draws it (TabStackView).
                let shape = RoundedRectangle(cornerRadius: M.cardRadius, style: .continuous)
                Group {
                    if let lone {
                        Image(uiImage: lone).resizable().scaledToFill()
                    } else {
                        Color.white
                    }
                }
                .frame(width: M.cardWidth, height: M.cardHeight, alignment: .top)
                .clipShape(shape)
                .rotationEffect(.degrees(Double(M.frontTurn)))
                .offset(x: M.front.x, y: M.front.y)
            }
        }
        .frame(width: rect.width, height: rect.height)
        .glassEffect(isPrivate ? GlassTone.privateTab.glass(for: .dark) : .regular, in: Circle())
        .glassEffectTransition(.identity)
        // The iPad has no stack on its page: its All Tabs is in the sidebar.
        .opacity(app.workspace.tabletControls ? 0 : app.surfaces.chromeOpacity)
        .position(x: rect.midX, y: rect.midY + offset)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// A card's face: the page's content area under its veil, inside its
    /// corners, with the stack's rim and shadow as far as it wears them.
    private func face(_ tab: Tab, pose: TabCardPose, image: UIImage?, screen: CGSize) -> some View {
        typealias M = Metrics.TabStack
        let shape = RoundedRectangle(cornerRadius: pose.radius, style: .continuous)
        return picture(tab, pose: pose, image: image, screen: screen)
            .overlay { Color.black.opacity(pose.veil) }
            .frame(width: pose.rect.width, height: pose.rect.height)
            .clipShape(shape)
            .overlay {
                if pose.rim > 0.001 {
                    shape.strokeBorder(Color.white.opacity(Double(M.rimAlpha) * Double(pose.rim)), lineWidth: M.rim)
                }
            }
            .background {
                if pose.rim > 0.001 {
                    shape.fill(Color.black)
                        .shadow(color: .black.opacity(Double(M.shadowAlpha) * Double(pose.rim)),
                                radius: M.shadowRadius * pose.rim, y: M.shadowY * pose.rim)
                }
            }
    }

    @ViewBuilder private func picture(_ tab: Tab, pose: TabCardPose, image: UIImage?, screen: CGSize) -> some View {
        let stack = TabStack.of(app)
        let pair = stack.pairTabs(for: tab)
        if pair.count == 2 {
            HStack(spacing: 2) {
                ForEach(pair) { page in
                    TabPicture(tab: page, image: stack.picture(page), cropTop: pose.cropTop,
                               screen: CGSize(width: screen.width / 2, height: screen.height))
                        .frame(maxWidth: .infinity).clipped()
                }
            }
            .accessibilityIdentifier("tabs.split.preview")
        } else { TabPicture(tab: tab, image: image, cropTop: pose.cropTop, screen: screen) }
    }

    /// One card: its face turned as it is, its icon and (at the focus) its
    /// title over its top-left corner.
    private func card(_ tab: Tab, pose: TabCardPose, image: UIImage?, screen: CGSize, ink: Color, stack: TabStack,
                      tappable: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: pose.radius, style: .continuous)
        return face(tab, pose: pose, image: image, screen: screen)
            .contentShape(shape)
            .overlay(alignment: .topLeading) {
                label(tab, pose: pose, ink: ink)
            }
            .overlay(alignment: .bottom) {
                if !stack.pairTabs(for: tab).isEmpty {
                    Text("Split View").font(.system(size: 11, weight: .medium))
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(.regularMaterial, in: Capsule())
                        .padding(.bottom, 12).opacity(pose.rim)
                        .accessibilityHidden(true)
                }
            }
            .opacity(pose.opacity)
            .rotationEffect(.degrees(Double(pose.angle)))
            .position(x: pose.rect.midX, y: pose.rect.midY)
            .onTapGesture { if tappable { stack.choose(tab.id) } }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(stack.pairTabs(for: tab).isEmpty ? tab.title : "Split View, " + stack.pairTabs(for: tab).map(\.title).joined(separator: ", "))
            .accessibilityValue(value(tab, pictured: image != nil))
            .accessibilityAddTraits(.isButton)
            .accessibilityIdentifier("tabs.card.\(tab.id)")
            .accessibilityAction { stack.choose(tab.id) }
            .accessibilityAction(named: stack.pairTabs(for: tab).isEmpty ? "Close" : "Close Focused Page") { stack.closeCard(tab.id) }
    }

    /// Where the tab is; test runs also say what the card shows, its page's
    /// picture or the icon standing in (UITests/TabPicturesUITests).
    private func value(_ tab: Tab, pictured: Bool) -> String {
        let place = tab.id == app.browser.tab?.id ? "current" : tab.addressHost
        guard LaunchOptions.current.isTestRun else { return place }
        return place + (pictured ? ", picture" : ", icon")
    }

    /// The icon 18 in from the card's left edge and 8 over its top, the
    /// title after it; both follow the card's size as it grows and shrinks.
    private func label(_ tab: Tab, pose: TabCardPose, ink: Color) -> some View {
        let pair = TabStack.of(app).pairTabs(for: tab)
        return HStack(spacing: G.labelGap) {
            Favicon(icon: tab.icon, host: tab.host, size: G.labelIcon, url: tab.navigationURL, isPrivate: tab.isPrivate, mark: tab.customMark)
                .opacity(pose.icon)
            if pair.count == 2, let other = pair.first(where: { $0.id != tab.id }) {
                Favicon(icon: other.icon, host: other.host, size: G.labelIcon, url: other.navigationURL,
                        isPrivate: other.isPrivate, mark: other.customMark).opacity(pose.icon)
            }
            Text(pair.count == 2 ? pair.map(\.title).joined(separator: " + ") : tab.title)
                .font(.system(size: G.labelFont, weight: .semibold))
                .foregroundStyle(ink)
                .lineLimit(1)
                .frame(width: pose.titleWidth, alignment: .leading)
                .opacity(pose.title)
        }
        .frame(height: G.labelIcon)
        .fixedSize()
        // Scaled about its bottom-left corner, which then stands 8 (scaled)
        // over the card's top and 18 (scaled) in from its left edge.
        .scaleEffect(max(0.01, pose.labelScale), anchor: .bottomLeading)
        .offset(x: G.labelInset * pose.labelScale, y: -(G.labelIcon + G.labelRise * pose.labelScale))
        .allowsHitTesting(false)
    }

    /// Sideways on a card moves the cards, sideways on the ground beside
    /// them turns the spaces (where the foot has their capsule, which takes
    /// its own finger); up from a card takes it, to close it.
    private func drag(_ stack: TabStack, _ g: TabStack.Gallery, _ layout: TabGalleryLayout, _ tabs: [Tab],
                      width: CGFloat, capsule: CGRect?) -> some Gesture {
        DragGesture(minimumDistance: 8)
            .onChanged { value in
                guard g.phase == .open else { return }
                if hold == nil {
                    let t = value.translation
                    if abs(t.width) > abs(t.height) {
                        let onCard = tabs.indices.contains {
                            stack.pose($0, of: tabs[$0], in: g, layout: layout).rect.contains(value.startLocation)
                        }
                        if let capsule, !onCard {
                            hold = capsule.contains(value.startLocation) ? Hold.none : .page(from: stack.pageOffset)
                        } else { hold = .scroll(from: g.focus) }
                    }
                    else if let i = tabs.indices.reversed().first(where: {
                        stack.pose($0, of: tabs[$0], in: g, layout: layout).rect.contains(value.startLocation)
                    }), t.height < 0 || g.leaving.contains(tabs[i].id) || g.lifted == tabs[i].id {
                        let id = tabs[i].id
                        hold = .card(id, from: g.flightOffsets[id] ?? (g.lifted == id ? g.lift : 0))
                    } else { hold = Hold.none }
                }
                switch hold {
                case let .scroll(from)?: stack.scrollGallery(to: layout.resisted(from - value.translation.width / layout.step))
                case let .page(from)?: stack.pageGallery(by: from - value.translation.width / width)
                case let .card(id, from)?: stack.liftCard(id, by: from + value.translation.height)
                default: break
                }
            }
            .onEnded { value in
                switch hold {
                case let .scroll(from)?:
                    stack.settleScroll(TabGalleryLayout.settle(from: from, moved: from - value.translation.width / layout.step,
                                                               thrown: from - value.predictedEndTranslation.width / layout.step),
                                       velocity: -value.velocity.width)
                case let .page(from)?:
                    stack.settlePage(thrown: from - value.predictedEndTranslation.width / width, velocity: -value.velocity.width / width)
                case let .card(id, from)?: stack.releaseCard(id, dy: from + value.translation.height, velocity: value.velocity.height)
                default: break
                }
                hold = nil
            }
    }
}

/// All Tabs' ground: the space's own wash, as its card in the spaces has it
/// (SpacePagesCard: the tint, lighter at the top, darker in dark mode);
/// Private's dark one. Arc's is its theme's gradient.
struct TabGalleryGround: View {
    let space: Space
    let dark: Bool

    var body: some View {
        // The look's own color, the one picked on Color, not the pale wash.
        // Dark: the Mac's dark shade of the space, as its column wears it.
        let tint = space.isPrivate ? SpacePagesCard.privateWash
            : dark ? space.folderGround(dark: true) : space.look?.ground ?? space.tint
        let lighten = space.isPrivate ? 0 : dark ? 0.06 : 0.35
        let light = { (v: Int) in (Double(v) + (255 - Double(v)) * lighten) / 255 }
        ZStack {
            LinearGradient(colors: [Color(red: light(tint.r), green: light(tint.g), blue: light(tint.b)),
                                    Color(red: Double(tint.r) / 255, green: Double(tint.g) / 255, blue: Double(tint.b) / 255)],
                           startPoint: .top, endPoint: .bottom)
            if !space.isPrivate {
                LookGrainFill(amount: space.look?.grain ?? 0)
            }
        }
    }

    /// Light words over it, and a light status bar: Private's, or in dark mode.
    @MainActor static func isDark(_ app: AppModel) -> Bool {
        app.browser.space.isPrivate || AppAppearance.current == .dark
    }
}
