import Foundation
import LifePrismShared
import Network

public struct DiscoveredSyncHost: Sendable, Equatable, Identifiable {
    public var id: String { serviceName }
    public let serviceName: String
    public let hostInstanceId: String
    public let protocolVersion: Int64
    public let certFingerprint: String
    public let host: String
    public let port: UInt16

    public var baseURLString: String {
        if host.contains(":") && !host.hasPrefix("[") {
            return "https://[\(host)]:\(port)"
        }
        return "https://\(host):\(port)"
    }

    public init(
        serviceName: String,
        hostInstanceId: String,
        protocolVersion: Int64,
        certFingerprint: String,
        host: String,
        port: UInt16
    ) {
        self.serviceName = serviceName
        self.hostInstanceId = hostInstanceId
        self.protocolVersion = protocolVersion
        self.certFingerprint = certFingerprint
        self.host = host
        self.port = port
    }
}

public struct BonjourTXTMeta: Sendable, Equatable {
    public let hostInstanceId: String
    public let protocolVersion: Int64
    public let certFingerprint: String

    public init(hostInstanceId: String, protocolVersion: Int64, certFingerprint: String) {
        self.hostInstanceId = hostInstanceId
        self.protocolVersion = protocolVersion
        self.certFingerprint = certFingerprint
    }
}

/// Parse and strictly validate RFC 6763 TXT properties advertised by Windows `adapters/sync/mdns.py`.
/// Rejects ambiguous case-folded duplicate keys with conflicting values.
public func parseBonjourTXTRecord(_ entries: [(String, String)]) -> BonjourTXTMeta? {
    var normalized: [String: String] = [:]
    for (rawKey, val) in entries {
        let key = rawKey.lowercased()
        if let existing = normalized[key] {
            if !utf8Equal(existing, val) {
                return nil
            }
        } else {
            normalized[key] = val
        }
    }
    guard normalized["tls"] == "1" else { return nil }
    guard let rawVer = normalized["v"],
          !rawVer.isEmpty,
          rawVer.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }),
          let ver = Int64(rawVer),
          ver >= 1
    else { return nil }

    guard let rawId = normalized["id"],
          let checkedId = try? requireIdentifier(rawId, label: "id"),
          checkedId.utf8.allSatisfy({ $0 >= 33 && $0 <= 126 })
    else { return nil }

    guard let rawFp = normalized["fp"],
          let checkedFp = try? validateSha256(rawFp)
    else { return nil }

    return BonjourTXTMeta(
        hostInstanceId: checkedId,
        protocolVersion: ver,
        certFingerprint: checkedFp
    )
}

/// Discovers LifePrism Windows LAN Sync Hosts via Apple `Network.NWBrowser` (`_lifeprism-sync._tcp`).
public final class LanSyncBonjourBrowser: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.lifeprism.bonjour.browser")
    private var browser: NWBrowser?
    private var generation: UInt64 = 0
    private var failedRestartAttempts: Int = 0
    private var pendingConnections: [String: NWConnection] = [:]
    private var resolvedHosts: [String: DiscoveredSyncHost] = [:]
    private let onHostsChanged: @Sendable ([DiscoveredSyncHost]) -> Void
    private let onLog: @Sendable (String) -> Void

    public init(
        onHostsChanged: @escaping @Sendable ([DiscoveredSyncHost]) -> Void,
        onLog: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.onHostsChanged = onHostsChanged
        self.onLog = onLog
    }

    deinit {
        browser?.stateUpdateHandler = nil
        browser?.browseResultsChangedHandler = nil
        browser?.cancel()
        for (_, conn) in pendingConnections {
            conn.cancel()
        }
    }

    public func start() {
        queue.async { [weak self] in
            guard let self = self, self.browser == nil else { return }
            self.failedRestartAttempts = 0
            self.startLocked()
        }
    }

    /// Atomically recycle the underlying `NWBrowser` and in-flight resolve sockets without
    /// racing against a second `LanSyncBonjourBrowser` instance.
    public func restart(clearResolved: Bool = false) {
        queue.async { [weak self] in
            guard let self = self else { return }
            self.cancelAllPendingLocked()
            if clearResolved && !self.resolvedHosts.isEmpty {
                self.resolvedHosts.removeAll()
                self.emitSnapshot()
            }
            self.failedRestartAttempts = 0
            self.startLocked()
        }
    }

    public func stop() {
        queue.async { [weak self] in
            guard let self = self else { return }
            self.generation &+= 1
            self.teardownBrowserLocked()
            self.cancelAllPendingLocked()
            self.resolvedHosts.removeAll()
            self.emitSnapshot()
        }
    }

    public func invalidateHost(hostInstanceId: String) {
        queue.async { [weak self] in
            guard let self = self else { return }
            let staleNames = self.resolvedHosts
                .filter { utf8Equal($0.value.hostInstanceId, hostInstanceId) }
                .map { $0.key }
            for name in staleNames {
                self.resolvedHosts.removeValue(forKey: name)
            }
            self.cancelAllPendingLocked()
            if !staleNames.isEmpty {
                self.emitSnapshot()
            }
            // A failed direct probe can happen before Bonjour has produced a
            // resolved host entry. Restart discovery in both cases so the UI
            // can recover from a stale LAN address without being recreated.
            self.failedRestartAttempts = 0
            self.startLocked()
        }
    }

    private func teardownBrowserLocked() {
        browser?.stateUpdateHandler = nil
        browser?.browseResultsChangedHandler = nil
        browser?.cancel()
        browser = nil
    }

    private func cancelAllPendingLocked() {
        for (_, conn) in pendingConnections {
            conn.stateUpdateHandler = nil
            conn.cancel()
        }
        pendingConnections.removeAll()
    }

    private func startLocked() {
        generation &+= 1
        let activeGen = generation
        teardownBrowserLocked()

        let params = NWParameters()
        params.includePeerToPeer = false
        let descriptor = NWBrowser.Descriptor.bonjourWithTXTRecord(
            type: SyncProtocolConstants.mdnsServiceType,
            domain: nil
        )
        let nwBrowser = NWBrowser(for: descriptor, using: params)
        nwBrowser.stateUpdateHandler = { [weak self] state in
            guard let self = self, self.generation == activeGen else { return }
            switch state {
            case .ready:
                self.failedRestartAttempts = 0
                self.onLog("Bonjour browser ready for \(SyncProtocolConstants.mdnsServiceType)")
            case .failed(let err):
                self.onLog("Bonjour browser failed: \(err)")
                self.teardownBrowserLocked()
                self.scheduleFailedRestartLocked(expectedGen: activeGen)
            case .waiting(let err):
                self.onLog("Bonjour browser waiting (check iOS Local Network permission): \(err)")
            default:
                break
            }
        }
        nwBrowser.browseResultsChangedHandler = { [weak self] results, changes in
            guard let self = self, self.generation == activeGen else { return }
            self.handleResults(results, changes: changes, expectedGen: activeGen)
        }
        self.browser = nwBrowser
        nwBrowser.start(queue: self.queue)
    }

    private func scheduleFailedRestartLocked(expectedGen: UInt64) {
        let backoffSeconds: [TimeInterval] = [1.0, 3.0, 8.0]
        guard failedRestartAttempts < backoffSeconds.count else { return }
        let delay = backoffSeconds[failedRestartAttempts]
        failedRestartAttempts += 1
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self = self, self.generation == expectedGen, self.browser == nil else { return }
            self.onLog("Bonjour browser auto-restarting after failure (attempt \(self.failedRestartAttempts))")
            self.startLocked()
        }
    }

    private func handleResults(
        _ results: Set<NWBrowser.Result>,
        changes: Set<NWBrowser.Result.Change>,
        expectedGen: UInt64
    ) {
        var changedNames = Set<String>()
        for change in changes {
            switch change {
            case .added(let res):
                if case .service(let name, _, _, _) = res.endpoint {
                    changedNames.insert(name)
                }
            case .changed(_, let newRes, _):
                if case .service(let name, _, _, _) = newRes.endpoint {
                    changedNames.insert(name)
                }
            default:
                break
            }
        }

        var activeNames = Set<String>()
        for result in results {
            guard case .service(let name, _, _, _) = result.endpoint else { continue }
            guard case .bonjour(let txtRecord) = result.metadata else { continue }
            let pairs = txtRecord.dictionary.map { ($0.key, $0.value) }
            guard let meta = parseBonjourTXTRecord(pairs) else {
                onLog("Bonjour ignored malformed/ambiguous record '\(name)'")
                continue
            }
            if meta.protocolVersion != SyncProtocolConstants.protocolVersion {
                onLog("Bonjour host '\(name)' (\(meta.hostInstanceId)) advertises protocol v\(meta.protocolVersion) != v\(SyncProtocolConstants.protocolVersion)")
            }
            activeNames.insert(name)

            let endpointChanged = changedNames.contains(name)
            if !endpointChanged,
               let existing = resolvedHosts[name],
               utf8Equal(existing.hostInstanceId, meta.hostInstanceId),
               existing.protocolVersion == meta.protocolVersion,
               utf8Equal(existing.certFingerprint, meta.certFingerprint)
            {
                continue
            }
            if !endpointChanged && pendingConnections[name] != nil {
                continue
            }
            resolveService(name: name, endpoint: result.endpoint, meta: meta, expectedGen: expectedGen)
        }

        for existing in Array(resolvedHosts.keys) where !activeNames.contains(existing) {
            resolvedHosts.removeValue(forKey: existing)
        }
        for pending in Array(pendingConnections.keys) where !activeNames.contains(pending) {
            pendingConnections.removeValue(forKey: pending)?.cancel()
        }
        emitSnapshot()
    }

    private func resolveService(name: String, endpoint: NWEndpoint, meta: BonjourTXTMeta, expectedGen: UInt64) {
        pendingConnections[name]?.cancel()
        let params = NWParameters.tcp
        if let ipOptions = params.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options {
            ipOptions.version = .v4
        }
        let conn = NWConnection(to: endpoint, using: params)
        pendingConnections[name] = conn

        conn.stateUpdateHandler = { [weak self, weak conn] state in
            guard let self = self,
                  self.generation == expectedGen,
                  let conn = conn,
                  self.pendingConnections[name] === conn
            else { return }
            switch state {
            case .ready:
                if case .hostPort(let host, let port) = conn.currentPath?.remoteEndpoint {
                    let rawHost = Self.cleanHostString(host)
                    let portVal = port.rawValue
                    if !rawHost.isEmpty && portVal > 0 {
                        let discovered = DiscoveredSyncHost(
                            serviceName: name,
                            hostInstanceId: meta.hostInstanceId,
                            protocolVersion: meta.protocolVersion,
                            certFingerprint: meta.certFingerprint,
                            host: rawHost,
                            port: portVal
                        )
                        self.resolvedHosts[name] = discovered
                        self.onLog("Bonjour resolved \(meta.hostInstanceId) -> \(discovered.baseURLString)")
                        self.emitSnapshot()
                    }
                }
                self.pendingConnections.removeValue(forKey: name)
                conn.cancel()
            case .failed(let err):
                self.onLog("Bonjour resolve failed for '\(name)': \(err)")
                self.pendingConnections.removeValue(forKey: name)
                conn.cancel()
            default:
                break
            }
        }
        conn.start(queue: queue)

        queue.asyncAfter(deadline: .now() + 5.0) { [weak self, weak conn] in
            guard let self = self, self.generation == expectedGen, let conn = conn else { return }
            if self.pendingConnections[name] === conn {
                self.onLog("Bonjour resolve timed out for '\(name)' (check Windows Firewall TCP port)")
                self.pendingConnections.removeValue(forKey: name)
                conn.cancel()
            }
        }
    }

    private func emitSnapshot() {
        let sorted = resolvedHosts.values.sorted { utf8LessThan($0.serviceName, $1.serviceName) }
        onHostsChanged(sorted)
    }

    private static func cleanHostString(_ host: NWEndpoint.Host) -> String {
        switch host {
        case .ipv4(let addr):
            let raw = addr.debugDescription
            return raw.split(separator: "%", maxSplits: 1).first.map(String.init) ?? raw
        case .ipv6(let addr):
            let raw = addr.debugDescription
            return raw.split(separator: "%", maxSplits: 1).first.map(String.init) ?? raw
        case .name(let name, _):
            return name
        @unknown default:
            return ""
        }
    }
}
