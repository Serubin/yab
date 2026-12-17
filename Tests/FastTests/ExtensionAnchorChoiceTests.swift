import Testing
@testable import Fast

/// Which window and which button an extension's popup hangs from.
@Suite struct ExtensionAnchorChoiceTests {
    private typealias Candidate = ExtensionAnchorChoice.Candidate
    private typealias Home = ExtensionAnchorChoice.Home

    private func pin(_ window: Int, at arrived: Double, visible: Bool = true, id: String = "ext") -> Candidate {
        Candidate(id: id, window: window, visible: visible, arrived: arrived, isDoor: false)
    }
    private func door(_ window: Int, at arrived: Double, visible: Bool = true) -> Candidate {
        Candidate(id: "__menu", window: window, visible: visible, arrived: arrived, isDoor: true)
    }
    private func home(_ number: Int, usable: Bool = true, small: Bool = false, front: Bool = false) -> Home {
        Home(number: number, usable: usable, isSmall: small, isInFront: front)
    }

    @Test func ownButtonInTheWindowBeatsANewerOneElsewhere() {
        let here = pin(1, at: 1)
        #expect(ExtensionAnchorChoice.anchor(for: "ext", in: 1, among: [here, pin(2, at: 9)]) == here)
    }

    @Test func theNewestOfItsOwnButtonsInTheWindowWins() {
        let newer = pin(1, at: 5)
        #expect(ExtensionAnchorChoice.anchor(for: "ext", in: 1, among: [pin(1, at: 1), newer, door(1, at: 9)]) == newer)
    }

    @Test func theSlidersInTheWindowBeatItsButtonElsewhere() {
        let sliders = door(1, at: 1)
        #expect(ExtensionAnchorChoice.anchor(for: "ext", in: 1, among: [sliders, pin(2, at: 9), door(2, at: 10)]) == sliders)
    }

    @Test func nothingUsableInTheWindowIsNothingNotAnotherWindow() {
        let among = [pin(1, at: 1, visible: false), door(1, at: 2, visible: false), pin(2, at: 9), door(2, at: 10)]
        #expect(ExtensionAnchorChoice.anchor(for: "ext", in: 1, among: among) == nil)
    }

    @Test func aHiddenButtonIsSkipped() {
        let sliders = door(1, at: 1)
        #expect(ExtensionAnchorChoice.anchor(for: "ext", in: 1, among: [pin(1, at: 9, visible: false), sliders]) == sliders)
    }

    @Test func anotherExtensionsButtonIsNoStandIn() {
        #expect(ExtensionAnchorChoice.anchor(for: "ext", in: 1, among: [pin(1, at: 1, id: "other")]) == nil)
    }

    @Test func theClickedWindowIsTheTarget() {
        #expect(ExtensionAnchorChoice.targetWindow(event: 2, keyChain: [1], homes: [home(1), home(2)]) == 2)
    }

    @Test func aPopoverKeyHandsTheTargetToTheWindowItHangsFrom() {
        #expect(ExtensionAnchorChoice.targetWindow(event: nil, keyChain: [90, 2], homes: [home(1), home(2)]) == 2)
    }

    @Test func settingsKeyMeansTheFrontBrowserWindowNotTheNewest() {
        // Front to back: the older window 1 over the newer window 2.
        #expect(ExtensionAnchorChoice.targetWindow(event: nil, keyChain: [90], homes: [home(1, front: true), home(2)]) == 1)
    }

    @Test func aWindowInTheDockOrOnAnotherSpaceIsSkipped() {
        let homes = [home(2, usable: false, front: true), home(1)]
        #expect(ExtensionAnchorChoice.targetWindow(event: nil, keyChain: [], homes: homes) == 1)
    }

    @Test func noUsableWindowIsNoTarget() {
        #expect(ExtensionAnchorChoice.targetWindow(event: nil, keyChain: [90], homes: [home(1, usable: false)]) == nil)
    }

    @Test func aSmallWindowCountsOnlyInFront() {
        let behind = [home(7, small: true), home(1)]
        #expect(ExtensionAnchorChoice.targetWindow(event: nil, keyChain: [], homes: behind) == 1)
        let ahead = [home(7, small: true, front: true), home(1)]
        #expect(ExtensionAnchorChoice.targetWindow(event: nil, keyChain: [], homes: ahead) == 7)
    }
}
