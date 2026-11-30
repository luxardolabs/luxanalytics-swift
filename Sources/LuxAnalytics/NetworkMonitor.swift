import Foundation

#if canImport(Network)
import Network
#endif

/// Monitors network connectivity status
actor NetworkMonitor {
    static let shared = NetworkMonitor()

    #if canImport(Network)
    private let monitor = NWPathMonitor()
    #endif

    private var _isConnected = true
    private var _isExpensive = false

    var isConnected: Bool {
        return _isConnected
    }

    var isExpensive: Bool {
        return _isExpensive
    }

    private init() {
        #if canImport(Network)
        Task {
            await startMonitoring()
        }
        #endif
    }

    #if canImport(Network)
    /// Iterating `NWPathMonitor` (an `AsyncSequence` from iOS 17) starts it and
    /// delivers each path change, with no dispatch queue.
    private func startMonitoring() async {
        for await path in monitor {
            updateStatus(path: path)
        }
    }

    private func updateStatus(path: NWPath) {
        _isConnected = path.status == .satisfied
        _isExpensive = path.isExpensive
    }
    #endif

    func waitForConnectivity() async {
        guard !_isConnected else { return }

        // Wait up to 30 seconds for connectivity
        for _ in 0..<30 {
            if _isConnected { return }
            try? await Task.sleep(nanoseconds: 1_000_000_000)  // 1 second
        }
    }
}
