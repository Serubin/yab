import Foundation

/// A setting change invalidates suspended work even after Off then On.
/// Tasks belong to this app, so disabling AI never cancels another window.
@MainActor
final class AIWork {
    let settings: SettingsStore
    var onDisable: (() -> Void)?
    var onEnable: (() -> Void)?
    private var work: [UUID: Task<Void, Never>] = [:]
    private var observer: NSObjectProtocol?

    init(settings: SettingsStore) {
        self.settings = settings
        observer = NotificationCenter.default.addObserver(forName: SettingsStore.aiChanged, object: settings, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.enabled { self.onEnable?() }
                else {
                    self.cancel()
                    self.onDisable?()
                }
            }
        }
    }

    isolated deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        for task in work.values { task.cancel() }
    }

    var enabled: Bool { settings.aiEnabled }

    func accepts(_ generation: UUID) -> Bool {
        enabled && settings.aiGeneration == generation && !Task.isCancelled
    }

    func run(_ operation: @escaping @MainActor (UUID) async -> Void) {
        guard enabled else { return }
        let id = UUID(), generation = settings.aiGeneration
        work[id] = Task { @MainActor [weak self] in
            guard let self, self.accepts(generation) else { return }
            await operation(generation)
            self.work.removeValue(forKey: id)
        }
    }

    func cancel() {
        for task in work.values { task.cancel() }
        work.removeAll()
    }
}
