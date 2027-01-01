import Foundation
import LifePrismAdapters
import LifePrismShared
import SyncContext

public struct MobileS3Settings: Codable, Sendable {
    public var endpoint = ""
    public var region = ""
    public var bucket = ""
    public var prefix = ""
    public var accessKey = ""
    public var secretKey = ""
    public var automatic = true
    fileprivate var deviceSeed: Data?
    fileprivate var rdk: Data?
    fileprivate var adminPublic: Data?
    fileprivate var slot: String?
    fileprivate var vault: String?
    public init() {}

    fileprivate func config() throws -> S3Config {
        try S3Config(endpoint: endpoint, region: region, bucket: bucket, prefix: prefix)
    }

    fileprivate func matchesDestination(_ destination: S3Config) throws -> Bool {
        guard !endpoint.isEmpty else { return false }
        return try computeBucketFingerprint(config()) == computeBucketFingerprint(destination)
    }

    func applyingManualSettings(_ input: Self) throws -> Self {
        let destination = try input.config()
        let sameDestination = try matchesDestination(destination)
        guard sameDestination || slot == nil else {
            throw SyncCoreError.validation(code: "S3_BUCKET_SWITCH_REQUIRES_RESET", detail: "已绑定的设备不能更换存储位置")
        }
        let reuse = input.accessKey.isEmpty && input.secretKey.isEmpty
        guard !reuse || sameDestination else {
            throw SyncCoreError.validation(code: "INVALID_S3_CREDENTIALS", detail: "请为新的存储位置填写访问凭据")
        }
        let credentials = try S3Credentials(
            accessKeyId: reuse ? accessKey : input.accessKey,
            secretAccessKey: reuse ? secretKey : input.secretKey
        )
        // Only the existing binding may supply vault material. Never take it from the UI.
        var value = sameDestination ? self : Self()
        value.automatic = automatic
        value.endpoint = destination.endpoint
        value.region = destination.region
        value.bucket = destination.bucket
        value.prefix = destination.prefix
        value.accessKey = credentials.accessKeyId
        value.secretKey = credentials.secretAccessKey
        return value
    }

    fileprivate func client(capabilities: S3CapabilityReport? = nil) throws -> S3Client {
        try S3Client(config: config(), credentials: S3Credentials(accessKeyId: accessKey, secretAccessKey: secretKey),
                     capabilities: capabilities)
    }
}

public struct MobileS3Status: Sendable, Equatable {
    public let ready, automatic, paused, writable: Bool
    public let bucket: String
    public let activity: SyncActivity
    public let failureCode: String?
    public let haltReason: String?
    public let hasAccessKeys, hasDecryptionGrant, hasWriteGrant, canRetryGrant: Bool
    public let storageWarning: String?
    public let pending: Int
    public let pushed: Int64
    public let backup, restore, freeze: String
    public let verified: String?
    public let missing, corrupt: Int
}

public enum MobileS3Action: Sendable, Equatable {
    case probe, join, restore, sync, pull, verify, retire, unfreeze, complete, rejoin, backup
}

public actor MobileObjectStorage {
    private weak var owner: AppContainer?
    private var policy = AutoSyncCoordinator()
    private var running = false
    private var saved: MobileS3Settings?
    private var lastAttempt: (vault: String, activity: SyncActivity, code: String?)?
    private let account: String

    init(container: AppContainer) {
        owner = container
        account = container.instanceId
    }
    private var invalid: SyncCoreError { .validation(code: "S3_NOT_READY", detail: "请检查对象存储配置") }

    private var pendingAccount: String { account + ".pending-grant" }

    private func pendingGrant() throws -> MobileS3Settings? {
        guard let data = try S3ConnectionKeychain.read(account: pendingAccount) else { return nil }
        return try JSONDecoder().decode(MobileS3Settings.self, from: data)
    }

    private func finishGrant(_ candidate: MobileS3Settings) throws {
        var active = candidate
        active.rdk = nil
        active.deviceSeed = nil
        try save(active)
        try S3ConnectionKeychain.remove(account: pendingAccount)
    }

    private func load() throws -> MobileS3Settings {
        if let saved { return saved }
        // A crash after the SQLite commit but before keychain promotion is recoverable.
        if let app = owner, let candidate = try pendingGrant(), let slot = candidate.slot,
           let state = try app.s3StateStore.getState(), state.initState == .ready,
           state.vaultId == candidate.vault, state.localSlotId == slot,
           try computeBucketFingerprint(candidate.config()) == state.bucketFingerprint {
            try finishGrant(candidate)
            if let saved { return saved }
        }
        guard let bytes = try S3ConnectionKeychain.read(account: account) else { return MobileS3Settings() }
        let settings = try JSONDecoder().decode(MobileS3Settings.self, from: bytes)
        saved = settings
        return settings
    }
    private func save(_ value: MobileS3Settings) throws {
        try S3ConnectionKeychain.write(JSONEncoder().encode(value), account: account)
        saved = value
        policy.reset()
    }

    public func settings() throws -> MobileS3Settings {
        var value = try load()
        value.secretKey = ""
        value.accessKey = ""
        value.rdk = nil
        value.deviceSeed = nil
        return value
    }

    func transferClient(vault: String) throws -> S3Client {
        guard let app = owner, let state = try app.s3StateStore.getState(),
              state.vaultId == vault, state.initState == .ready, state.remoteHaltReason == nil,
              !state.readOnlyRestoreOnly, state.handoverFreezeState == .none else { throw invalid }
        let config = try load()
        guard try computeBucketFingerprint(config.config()) == state.bucketFingerprint else { throw invalid }
        return try config.client(capabilities: Self.storedProbe(state))
    }

    public func retirementTicket() throws -> String? {
        guard let state = try owner?.s3StateStore.getState(), state.handoverFreezeState == .frozenForRetirement,
              state.remoteHaltReason == nil else { return nil }
        return state.handoverFreezeTicketJson
    }

    public func setAutomatic(_ enabled: Bool) throws {
        guard !running else { throw invalid }
        var settings = try load()
        settings.automatic = enabled
        try save(settings)
    }

    public func configure(_ input: MobileS3Settings) throws {
        guard let app = owner, !running else { throw invalid }
        let value = try load().applyingManualSettings(input)
        let cfg = try value.config()
        if let state = try app.s3StateStore.getState(), state.initState != .unconfigured,
           try computeBucketFingerprint(cfg) != state.bucketFingerprint { throw invalid }
        let client = try value.client()
        defer { client.close() }
        _ = try app.buildObjectSyncEngine(store: client).configureBucket(cfg)
        try save(value)
        try? S3ConnectionKeychain.remove(account: pendingAccount)
    }

    private func lan(_ app: AppContainer) throws -> (PairedHostCredential, HttpSyncClient) {
        guard let peer = try app.credentialStore.load(),
              peer.clientInstanceId == nil || peer.clientInstanceId == app.instanceId else { throw invalid }
        return (peer, try HttpSyncClient(baseURLString: peer.baseUrl, pinnedCertFingerprint: peer.pinnedCertFingerprint,
                                        bearerToken: peer.bearerToken))
    }

    public func preview() async throws -> S3ConfigOffer? {
        guard let app = owner else { throw invalid }
        let (peer, client) = try lan(app)
        defer { client.close() }
        let data = try await client.s3Transfer(.pending)
        let offer = try JSONDecoder().decode(S3ConfigOffer?.self, from: data)
        _ = try offer?.challenge(peer: peer.peerId, host: peer.hostInstanceId, mobile: app.instanceId)
        return offer
    }

    public func respond(_ offer: S3ConfigOffer, accept: Bool) async throws {
        guard let app = owner, !running else { throw invalid }
        running = true
        defer { running = false }
        let (peer, client) = try lan(app)
        defer { client.close() }
        let grant = ["grant_id": offer.grant_id]
        let challenge = try offer.challenge(peer: peer.peerId, host: peer.hostInstanceId, mobile: app.instanceId)
        if !accept {
            _ = try await client.s3Transfer(.decline, fields: grant)
            return
        }
        let state = try app.s3StateStore.getState()
        let cfg = try S3Config(endpoint: offer.endpoint, region: offer.region, bucket: offer.bucket, prefix: offer.prefix)
        if offer.fullAccess, let state, state.initState != .unconfigured {
            guard state.initState == .ready, state.vaultId != offer.vault_id,
                  state.handoverFreezeState == .none, try app.syncOutbox.listPending(destinationKey: "s3:" + (state.vaultId ?? "")).isEmpty
            else { throw SyncCoreError.conflict(code: "S3_CHANGE_BUSY", detail: "Finish current sync first") }
        } else if let state, state.initState != .unconfigured {
            guard !offer.decryption, state.vaultId == offer.vault_id,
                  try computeBucketFingerprint(cfg) == state.bucketFingerprint else { throw invalid }
        }
        let pair = try app.s3Crypto.generateEd25519Keypair()
        let signature = try app.s3Crypto.ed25519Sign(seed32B: pair.seed32B, message: challenge)
        let data = try await client.s3Transfer(.claim, fields: ["grant_id": offer.grant_id,
            "public_key": pair.pubkey32B.base64EncodedString(), "signature": signature.base64EncodedString()])
        let delivery = try S3ConfigDelivery.decode(data, for: offer)
        var value = try load()
        if try !value.matchesDestination(cfg) || (value.vault != nil && value.vault != offer.vault_id) {
            let automatic = value.automatic
            value = MobileS3Settings()
            value.automatic = automatic
        }
        value.endpoint = offer.endpoint
        value.region = offer.region
        value.bucket = offer.bucket
        value.prefix = offer.prefix
        value.vault = offer.vault_id
        if let key = delivery.access_key_id, let secret = delivery.secret_access_key {
            _ = try S3Credentials(accessKeyId: key, secretAccessKey: secret)
            value.accessKey = key
            value.secretKey = secret
        }
        if offer.decryption {
            guard delivery.rdk != nil, delivery.admin_public_key != nil,
                  (delivery.slot_id != nil) == offer.write else {
                throw SyncCoreError.validation(code: "INVALID_S3_TRANSFER", detail: "解密授权范围与电脑声明不一致")
            }
            value.slot = delivery.slot_id
            value.rdk = delivery.rdk
            value.adminPublic = delivery.admin_public_key
            value.deviceSeed = offer.write ? pair.seed32B : nil
        }
        if offer.fullAccess {
            // Preserve the old connection until all checks and the atomic join succeed.
            try S3ConnectionKeychain.write(JSONEncoder().encode(value), account: pendingAccount)
            _ = try? await client.s3Transfer(.confirm, fields: grant)
            try await joinGrant(value, app: app)
        } else {
            try save(value)
            _ = try await client.s3Transfer(.confirm, fields: grant)
        }
    }

    public func retryGrant() async throws {
        guard let app = owner, !running else { throw invalid }
        running = true
        defer { running = false }
        guard let candidate = try pendingGrant() else {
            if let state = try app.s3StateStore.getState(), state.initState == .ready,
               (try app.s3StateStore.getRestoreState()?.phase ?? .idle) != .idle {
                let client = try load().client(capabilities: Self.storedProbe(state))
                defer { client.close() }
                _ = try await app.buildObjectSyncEngine(store: client).restoreFromSnapshot()
                return
            }
            throw invalid
        }
        try await joinGrant(candidate, app: app)
    }

    private func joinGrant(_ value: MobileS3Settings, app: AppContainer) async throws {
        guard let slot = value.slot, let vault = value.vault, let seed = value.deviceSeed,
              let rdk = value.rdk, let admin = value.adminPublic else { throw invalid }
        let cfg = try value.config()
        let client = try value.client()
        defer { client.close() }
        let report = await client.probeCapabilities()
        guard report.writable, !report.readOnlyRestoreOnly else {
            let code = report.failedChecks.first { $0.hasPrefix("S3_") } ?? "S3_PROBE_FAILED"
            throw SyncCoreError.validation(code: code, detail: "Storage probe failed")
        }
        let engine = app.buildObjectSyncEngine(store: client)
        let previous = try app.s3StateStore.getState() ?? engine.configureBucket(cfg)
        let seq = try app.db.currentSyncSeq()
        let receipt = seq == 0 ? nil : try app.safetyBackup.create()
        if previous.vaultId != vault || previous.localSlotId != slot {
            let destination = S3MobileJoin(config: cfg, report: report, expectedVault: vault,
                previous: previous, sequence: seq)
            _ = try await engine.joinExistingVault(localRole: .mobileClient, localSlotId: slot,
                deviceSeed32B: seed, preUnwrappedRdk32B: rdk, expectedAdminPubkey32B: admin,
                restoreMode: seq == 0, preMergeReceipt: receipt, invitation: destination)
        }
        saved = nil
        try finishGrant(value)
        if let old = previous.keyRef, previous.vaultId != vault { try? app.s3KeyStore.delete(keyRef: old) }
        if (try app.s3StateStore.getRestoreState()?.phase ?? .idle) != .idle {
            let reader = try value.client(capabilities: report)
            defer { reader.close() }
            _ = try await app.buildObjectSyncEngine(store: reader).restoreFromSnapshot()
        }
    }

    static func storedProbe(_ state: S3SyncStateRecord?) throws -> S3CapabilityReport? {
        guard let state, state.probeConfigRevision == state.configRevision,
              state.probeBucketFingerprint == state.bucketFingerprint,
              let text = state.capabilityReportJson else { return nil }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let report = try? decoder.decode(S3CapabilityReport.self, from: Data(text.utf8)) else {
            throw SyncCoreError.validation(code: "S3_PROBE_STALE", detail: "Please probe storage again")
        }
        return report
    }

    static func warning(_ report: S3CapabilityReport?) -> String? {
        guard let report, report.writable else { return nil }
        var risks: [String] = []
        if !report.putIfNoneMatchSupported || !report.concurrentCreateRaceSafe ||
            !report.putIfMatchSupported || !report.multipartIfNoneMatchSupported {
            risks.append("防覆盖能力有限，同时写入同一文件时可能丢失更改。")
        }
        if !report.rangeIfMatchSupported { risks.append("分段读取不可用，附件下载可能失败。") }
        if report.failedChecks.contains("multipart_unavailable") { risks.append("大附件可能无法上传。") }
        return risks.isEmpty ? nil : risks.joined()
    }

    private func pendingCount(_ app: AppContainer, vault: String) throws -> Int {
        try app.db.inRead {
            try app.db.queryOne("SELECT COUNT(*) FROM sync_publish_outbox WHERE destination_key=?",
                                params: [.text("s3:" + vault)]) { Int($0.int64(0)) } ?? 0
        }
    }

    public func status() throws -> MobileS3Status {
        guard let app = owner else { throw invalid }
        let state = try app.s3StateStore.getState()
        let vault = state?.vaultId ?? ""
        let check = try app.s3StateStore.getLatestBackupVerification(vaultId: vault)
        let attempt = lastAttempt?.vault == vault ? lastAttempt : nil
        let activity = state?.vaultId.flatMap { id in
            attempt?.activity ?? (try? app.syncActivity.load(.cloud(vaultID: id)))
        } ?? SyncActivity()
        let settings = try load()
        return MobileS3Status(ready: state?.initState == .ready, automatic: settings.automatic,
            paused: policy.paused || state?.remoteHaltReason != nil,
            writable: state?.readOnlyRestoreOnly == false && state?.localSlotId != nil,
            bucket: settings.bucket, activity: activity, failureCode: attempt?.code,
            haltReason: state?.remoteHaltReason,
            hasAccessKeys: !settings.accessKey.isEmpty && !settings.secretKey.isEmpty,
            hasDecryptionGrant: settings.rdk != nil,
            hasWriteGrant: settings.slot != nil && settings.rdk != nil && settings.deviceSeed != nil,
            canRetryGrant: try pendingGrant() != nil,
            storageWarning: Self.warning(try? Self.storedProbe(state)),
            pending: try pendingCount(app, vault: vault), pushed: state?.localLastPushedSeq ?? 0,
            backup: state?.backupStatus.rawValue ?? "unconfigured",
            restore: try app.s3StateStore.getRestoreState()?.phase.rawValue ?? "idle",
            freeze: state?.handoverFreezeState.rawValue ?? "none", verified: check?.verifiedAt,
            missing: check?.missingBlobCount ?? 0, corrupt: check?.corruptBlobCount ?? 0)
    }

    public func networkRecovered() { if !policy.paused { policy.reset() } }

    /// Returns true only when an automatic attempt ran, never for an idle queue check.
    @discardableResult
    public func poll(active: Bool, onStart: @MainActor @Sendable () -> Void = {}) async -> Bool {
        guard let app = owner, !running, !Task.isCancelled,
              let st = try? app.s3StateStore.getState(), st.initState == .ready,
              let vault = st.vaultId, st.localSlotId != nil, !st.readOnlyRestoreOnly,
              st.remoteHaltReason == nil, st.handoverFreezeState == .none,
              (try? load().automatic) == true,
              let version = try? app.db.inRead({
                  try app.db.queryOne("SELECT COALESCE(MAX(sync_seq),0) FROM sync_publish_outbox WHERE destination_key=?",
                                      params: [.text("s3:" + vault)]) { $0.int64(0) } ?? 0
              }) else { return false }
        let now = ProcessInfo.processInfo.systemUptime
        guard let work = policy.next(now: now, active: active, pending: version) else { return false }
        do {
            _ = try await perform(work == .sync ? .sync : .pull, automatic: true, onStart: onStart)
            policy.completed(work, now: ProcessInfo.processInfo.systemUptime)
        } catch {
            if Task.isCancelled { return true }
            var transient = error is URLError
            if let problem = error as? SyncCoreError {
                if case .network(let status, _, _) = problem {
                    transient = status == nil || (status ?? 0) >= 500 || status == 429
                }
                if ["SYNC_BUSY","S3_TRANSPORT_ERROR","S3_AMBIGUOUS_WRITE"].contains(problem.code) { transient = true }
            }
            policy.failed(work, now: ProcessInfo.processInfo.systemUptime, transient: transient)
        }
        return true
    }

    @discardableResult
    public func perform(_ action: MobileS3Action, recovery: String = "", passphrase: String = "",
                        automatic: Bool = false, onStart: @MainActor @Sendable () -> Void = {}) async throws -> String {
        guard let app = owner, !running else { throw invalid }
        running = true
        defer { running = false }
        if !automatic { policy.reset() }
        if action == .backup { return try app.safetyBackup.create().backupId }
        let state = try app.s3StateStore.getState()
        let tracking = action == .sync || action == .pull
        if tracking && automatic { await onStart() }
        var pull: S3PullReport?
        var failure: Error?
        defer {
            if tracking, state?.initState == .ready, let vault = state?.vaultId {
                let outcome: SyncActivity.Outcome
                if Task.isCancelled || failure is CancellationError { outcome = .cancelled }
                else if let pull, let pending = try? pendingCount(app, vault: vault) {
                    outcome = .cloud(pull, pending: pending)
                } else { outcome = .failed }
                let target = SyncActivityStore.Target.cloud(vaultID: vault)
                let date = Date()
                // A display preference must never change the protocol result or retry policy.
                var activity: SyncActivity
                do { activity = try app.syncActivity.record(outcome, for: target, at: date) }
                catch {
                    activity = (lastAttempt?.vault == vault ? lastAttempt?.activity : nil)
                        ?? (try? app.syncActivity.load(target)) ?? SyncActivity()
                    activity.record(outcome, at: date)
                }
                lastAttempt = (vault, activity, (failure as? SyncCoreError)?.code)
            }
        }
        do {
            return try await execute(action, app: app, state: state, recovery: recovery,
                                     passphrase: passphrase, pull: &pull)
        } catch {
            failure = error
            throw error
        }
    }

    private func execute(_ action: MobileS3Action, app: AppContainer, state: S3SyncStateRecord?,
                         recovery: String, passphrase: String, pull: inout S3PullReport?) async throws -> String {
        var settings = try load()
        let cfg = try settings.config()
        let fingerprint = try computeBucketFingerprint(cfg)
        if let state, state.initState != .unconfigured, fingerprint != state.bucketFingerprint {
            throw SyncCoreError.validation(code: "S3_BUCKET_SWITCH_REQUIRES_RESET", detail: "Bound bucket changed")
        }
        let probing = action == .probe || action == .join
        let previous = probing ? nil : try Self.storedProbe(state)
        let client = try settings.client(capabilities: previous?.writable == true ? previous : nil)
        defer { client.close() }
        let engine = app.buildObjectSyncEngine(store: client)
        if action == .join && settings.rdk == nil && recovery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw SyncCoreError.validation(code: "MISSING_VAULT_CREDENTIALS", detail: "Missing recovery key or write grant")
        }
        if probing {
            if state == nil || state?.bucketFingerprint != fingerprint {
                _ = try engine.configureBucket(cfg)
            }
            let (report, _) = try await engine.probeAndRecordCapabilities(config: cfg)
            if !report.writable && (action == .probe || settings.slot != nil) {
                let code = report.failedChecks.first { $0.hasPrefix("S3_") } ?? "S3_PROBE_FAILED"
                throw SyncCoreError.validation(code: code, detail: "Storage probe failed")
            }
            if action == .probe { return Self.warning(report) == nil ? "读写检测通过" : "基础读写通过，可以继续使用。" }
        }
        let password = passphrase.isEmpty ? nil : passphrase
        try Task.checkCancellation()
        switch action {
        case .join:
            let key = settings.rdk == nil ? try app.s3Crypto.parseRecoveryKey(recovery.trimmingCharacters(in: .whitespacesAndNewlines)) : nil
            let empty = try app.db.currentSyncSeq() == 0
            let receipt = empty ? nil : try app.safetyBackup.create()
            _ = try await engine.joinExistingVault(localRole: .mobileClient, localSlotId: settings.slot,
                deviceSeed32B: settings.deviceSeed, rk16B: key, passphrase: password,
                preUnwrappedRdk32B: settings.rdk, expectedAdminPubkey32B: settings.adminPublic,
                readOnlyRestoreOnly: settings.slot == nil, restoreMode: empty, preMergeReceipt: receipt)
            settings.rdk = nil
            settings.deviceSeed = nil
            try save(settings)
            try await app.syncCoordinator.setS3Enabled(true)
            if empty { _ = try await engine.restoreFromSnapshot() }
            return settings.slot == nil ? "已加入保险库，仅可读取和恢复。" : "已加入保险库，可以双向同步。"
        case .restore: _ = try await engine.restoreFromSnapshot()
        case .sync: pull = try await engine.syncOnce().pull
        case .pull: pull = try await engine.pullRemoteChanges()
        case .verify: _ = try await engine.verifyBackupCompleteness()
        case .retire:
            let ticket = try await engine.prepareMobileRetirement()
            return String(decoding: try ticket.toCanonicalBytes(), as: UTF8.self)
        case .unfreeze: try await engine.cancelRetirementFreeze(rk16B: app.s3Crypto.parseRecoveryKey(recovery), passphrase: password)
        case .complete:
            guard try await engine.completeRetirementFreezeIfRetired() else { return "主电脑尚未确认退服" }
        case .rejoin: _ = try await engine.rejoinAfterHistoricalDivergence(preMergeReceipt: app.safetyBackup.create())
        case .backup, .probe: break
        }
        return "操作完成"
    }
}
