import Foundation
import Network

/// Lightweight `NWPathMonitor` wrapper reporting meaningful local network changes
/// (e.g. Wi-Fi reconnect, interface switch, offline -> online) without firing on initial attach.
public final class NetworkPathWatcher: @unchecked Sendable {
    private struct Signature: Equatable {
        let isSatisfied: Bool
        let usesWifi: Bool
        let usesWired: Bool
        let usesCellular: Bool
        let isExpensive: Bool
    }

    private let queue = DispatchQueue(label: "com.lifeprism.network.path.watcher")
    private var monitor: NWPathMonitor?
    private var lastSignature: Signature?
    private let onChanged: @Sendable (Bool) -> Void

    public init(onChanged: @escaping @Sendable (Bool) -> Void) {
        self.onChanged = onChanged
    }

    deinit {
        monitor?.cancel()
    }

    public func start() {
        queue.async { [weak self] in
            guard let self = self, self.monitor == nil else { return }
            let mon = NWPathMonitor()
            mon.pathUpdateHandler = { [weak self] path in
                guard let self = self else { return }
                let sig = Signature(
                    isSatisfied: path.status == .satisfied,
                    usesWifi: path.usesInterfaceType(.wifi),
                    usesWired: path.usesInterfaceType(.wiredEthernet),
                    usesCellular: path.usesInterfaceType(.cellular),
                    isExpensive: path.isExpensive
                )
                let previous = self.lastSignature
                self.lastSignature = sig
                guard let prev = previous, prev != sig else { return }
                self.onChanged(sig.isSatisfied)
            }
            self.monitor = mon
            mon.start(queue: self.queue)
        }
    }

    public func stop() {
        queue.async { [weak self] in
            guard let self = self else { return }
            self.monitor?.cancel()
            self.monitor = nil
            self.lastSignature = nil
        }
    }
}
