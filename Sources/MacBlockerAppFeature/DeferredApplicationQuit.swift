#if os(macOS)
import AppKit

/// Owns AppKit's one deferred reply. Confirmation runs before starting any
/// shutdown; repeated Quit requests cannot confirm or start cleanup again.
@MainActor
final class DeferredApplicationQuit {
    private(set) var task: Task<Void, Never>?
    func request(confirm: () -> Bool, prepare: @escaping () async -> Bool = { true },
                 shutdown: @escaping () async -> Void,
                 reply: @escaping (Bool) -> Void) -> NSApplication.TerminateReply {
        if task != nil { return .terminateLater }
        guard confirm() else { return .terminateCancel }
        task = Task { @MainActor in
            guard await prepare() else {
                task = nil
                reply(false)
                return
            }
            await shutdown()
            reply(true)
        }
        return .terminateLater
    }
}
#endif
