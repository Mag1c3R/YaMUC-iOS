import Foundation
import Network
import Observation

/// Whether the phone has a working internet connection now; without one the app opens the downloaded tracks.
@MainActor @Observable
final class Connectivity {
    private(set) var online = true
    /// The first answer from the system has come.
    private(set) var known = false
    @ObservationIgnored private let monitor = NWPathMonitor()

    init() {
        monitor.pathUpdateHandler = { [weak self] path in
            let ok = path.status == .satisfied
            Task { @MainActor in self?.online = ok; self?.known = true }
        }
        monitor.start(queue: DispatchQueue(label: "connectivity"))
    }

    /// Waits (briefly) for the system's first answer, then says whether the phone is online.
    func check() async -> Bool {
        for _ in 0..<20 where !known { try? await Task.sleep(nanoseconds: 50_000_000) }
        return online
    }
}
