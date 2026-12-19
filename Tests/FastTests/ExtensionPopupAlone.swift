import Testing

/// For suites that open, close or take over `ExtensionPopup.shared`, the one
/// popup every window shares (opening Site Controls takes it over): `show`
/// closes whatever is up, so a test of one such suite takes the popup out
/// from under a test of another running beside it.
/// `.serialized` orders a suite's own tests only; a suite marked
/// `.extensionPopupAlone` runs while no other one so marked does.
struct ExtensionPopupAlone: SuiteTrait, TestScoping {
    typealias TestScopeProvider = ExtensionPopupAlone

    private static let turns = SpacesListAlone.Turns()

    // Not recursive: the scope is the whole suite's, once.
    func provideScope(for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void) async throws {
        try await Self.turns.take(function)
    }
}

extension Trait where Self == ExtensionPopupAlone {
    static var extensionPopupAlone: Self { Self() }
}
