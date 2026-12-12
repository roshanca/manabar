import CFNetwork
import Darwin
import Foundation
import OSLog

private let agyLogger = Logger(subsystem: "com.roshan.manabar", category: "antigravity")

/// Antigravity model quota via the official `agy usage --json` subcommand.
///
/// Safety design:
/// - Never reads, parses, or touches Google OAuth tokens or Keychain entries.
/// - Runs only the dedicated `agy usage --json` subcommand (never falls back
///   to headless prompt mode `-p`, so it can never dispatch an LLM request).
/// - Single-flight deduplication with waiter-scoped cancellation, monotonic
///   cooldown + jitter on automatic refreshes, restart-persisted attempt
///   throttling, a 60s hard floor shared by manual Refresh and Settings Apply,
///   and exponential backoff on failures.
/// - Disables CLI auto-update, applies best-effort browser-launch mitigation
///   via PATH `open` + `BROWSER` stubs, runs in an empty `0700` working
///   directory, enforces bounded pipe reads with a unified timeout/reap
///   lifecycle, and terminates the child's entire process group before reaping.
struct AntigravityProvider: UsageProvider {
    let id = ProviderID.antigravity

    func fetchUsage() async throws -> ProviderSnapshot {
        try await fetchUsage(trigger: .automatic)
    }

    func fetchUsage(trigger: RefreshTrigger) async throws -> ProviderSnapshot {
        try await AntigravityUsageService.shared.fetch(trigger: trigger)
    }

    /// Resolves the `agy` binary path without executing anything.
    /// An explicit custom path in Settings is authoritative (no silent fallback).
    /// Requires an absolute path pointing to an executable non-directory file.
    static func discoverCLIPath(customPath: String? = nil) -> String? {
        if let custom = customPath?.trimmingCharacters(in: .whitespacesAndNewlines),
           !custom.isEmpty {
            let expanded = (custom as NSString).expandingTildeInPath
            return isExecutableRegularFile(atPath: expanded) ? expanded : nil
        }

        let fm = FileManager.default
        var candidates: [String] = []

        if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
            for dir in pathEnv.split(separator: ":") {
                let dirStr = String(dir)
                guard dirStr.hasPrefix("/") else { continue }
                candidates.append(dirStr + "/agy")
            }
        }
        let home = fm.homeDirectoryForCurrentUser.path(percentEncoded: false)
        candidates += [
            "/opt/homebrew/bin/agy",
            "/usr/local/bin/agy",
            "\(home)/.local/bin/agy",
            "\(home)/.antigravity/bin/agy",
            "\(home)/bin/agy",
        ]

        var seen: Set<String> = []
        for path in candidates where seen.insert(path).inserted {
            if isExecutableRegularFile(atPath: path) {
                return path
            }
        }
        return nil
    }

    static func isExecutableRegularFile(atPath path: String) -> Bool {
        guard path.hasPrefix("/") else { return false }
        var isDirectory: ObjCBool = false
        let fm = FileManager.default
        guard fm.fileExists(atPath: path, isDirectory: &isDirectory),
              !isDirectory.boolValue else { return false }
        return fm.isExecutableFile(atPath: path)
    }

    /// Validates an optional proxy URL entered in Settings. Rejects embedded
    /// credentials (`user:pass@`) so secrets are never stored in UserDefaults.
    static func validateProxyURL(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              ["http", "https", "socks5", "socks5h"].contains(scheme),
              let host = components.host, !host.isEmpty else {
            return "Proxy URL must be http://, https://, socks5://, or socks5h:// with a host."
        }
        if components.user != nil || components.password != nil {
            return "Proxy URLs with embedded credentials are not supported (avoids plaintext storage)."
        }
        return nil
    }
}

/// Internal probe error wrappers so `AntigravityUsageService` can distinguish
/// pre-spawn failures (which must not consume the 60s hard floor) and explicit
/// server rate limits (e.g. structured HTTP/gRPC 429) without inferring them
/// from user-facing error text.
fileprivate enum AntigravityProbeError: Error, Sendable {
    case preSpawn(ProviderFailure)
    case rateLimited(ProviderFailure)
}

/// Synchronizes `posix_spawn` with last-waiter cancellation so a cancelled run
/// either never spawns a child or synchronously exposes its exact spawn instant
/// before `inFlight` is cleared.
fileprivate final class AntigravitySpawnGate: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var spawnedAt: (monotonic: ContinuousClock.Instant, wall: Date)?

    var spawnTime: (monotonic: ContinuousClock.Instant, wall: Date)? {
        lock.lock()
        defer { lock.unlock() }
        return spawnedAt
    }

    func cancelAndReadSpawnTime() -> (monotonic: ContinuousClock.Instant, wall: Date)? {
        lock.lock()
        defer { lock.unlock() }
        cancelled = true
        return spawnedAt
    }

    func runSpawn(_ body: () -> Int32) throws -> Int32 {
        lock.lock()
        defer { lock.unlock() }
        if cancelled || Task.isCancelled {
            throw CancellationError()
        }
        let status = body()
        if status == 0 {
            spawnedAt = (ContinuousClock.now, Date())
        }
        return status
    }
}

// MARK: - Cooldown, Backoff & Single-Flight Coordinator

actor AntigravityUsageService {
    static let shared = AntigravityUsageService()

    struct Config: Sendable {
        let cooldownSeconds: TimeInterval
        let customCLIPath: String
        let customProxyURL: String
    }

    private enum BackoffState {
        case none
        case active(until: ContinuousClock.Instant,
                    failure: ProviderFailure,
                    isRateLimited: Bool,
                    consecutiveTransient: Int)
    }

    private struct InFlightRun {
        let id: UUID
        let generation: UInt64
        let spawnGate: AntigravitySpawnGate
        let task: Task<ProviderSnapshot, Error>
        var registeredWaiters: Set<UUID>
        var waiters: [UUID: CheckedContinuation<ProviderSnapshot, Error>]
    }

    private enum AcquireResult {
        case cached(ProviderSnapshot)
        case join(runID: UUID, waiterID: UUID)
    }

    private static let persistedAttemptKey = "antigravityLastAttemptAt"
    private static let manualHardFloorSeconds: TimeInterval = 60
    private static let autoJitterMaxSeconds: TimeInterval = 60
    private static let configFailureBackoffSeconds: TimeInterval = 30 * 60
    private static let transientBackoffSchedule: [TimeInterval] = [15 * 60, 30 * 60, 60 * 60]

    private let clock = ContinuousClock()
    private var cachedSnapshot: ProviderSnapshot?
    /// Tracks whether the most recent completed (non-cancelled) probe failed,
    /// independent of whether non-rate-limit backoff was cleared by Apply.
    private var lastOutcomeFailure: ProviderFailure?
    private var lastOutcomeWasRateLimited = false
    private var configGeneration: UInt64 = 0
    /// True after Settings Apply changed CLI path / proxy until a probe on the
    /// new generation completes, so `.automatic` won't wait 15–60m after the
    /// 60s hard floor expires and `.settingsApply` won't return stale cache.
    private var needsConfigVerification = false
    private var lastAttemptMonotonic: ContinuousClock.Instant?
    private var currentAutoJitterSeconds: TimeInterval = 0
    private var persistedLastAttemptWall: Date?
    private var backoff: BackoffState = .none
    private var inFlight: InFlightRun?
    private var cancelledBeforeAttach: Set<UUID> = []
    private var pendingOutcomes: [UUID: Result<ProviderSnapshot, Error>] = [:]

    init() {
        if let saved = UserDefaults.standard.object(forKey: Self.persistedAttemptKey) as? Date {
            let now = Date()
            persistedLastAttemptWall = saved <= now ? saved : now
        }
    }

    /// Advances the config generation, marks the new config as needing
    /// verification, and clears non-rate-limit backoff and stale non-rate-limit
    /// errors (such as old proxy timeout or missing CLI path). Always preserves
    /// `lastAttemptMonotonic` / `persistedLastAttemptWall` and active server
    /// rate-limit (`429`) backoff.
    func invalidateForConfigChange() {
        configGeneration &+= 1
        needsConfigVerification = true
        if case .active(_, _, let isRateLimited, _) = backoff, !isRateLimited {
            backoff = .none
        }
        if lastOutcomeFailure != nil && !lastOutcomeWasRateLimited {
            lastOutcomeFailure = nil
        }
    }

    private func recordSpawnedAttempt(monotonic: ContinuousClock.Instant, wall: Date) {
        if let existing = lastAttemptMonotonic, monotonic <= existing { return }
        lastAttemptMonotonic = monotonic
        persistedLastAttemptWall = wall
        UserDefaults.standard.set(wall, forKey: Self.persistedAttemptKey)
    }

    /// Remaining seconds until the 60s hard floor allows a `.settingsApply`
    /// probe, or `nil` when no config verification is waiting on the floor.
    func pendingConfigVerificationDelay() -> TimeInterval? {
        guard needsConfigVerification else { return nil }
        let nowMonotonic = clock.now
        if case .active(let until, _, let isRateLimited, _) = backoff,
           isRateLimited, nowMonotonic < until {
            return nil
        }
        guard let sinceAttempt = elapsedSinceLastAttempt(nowMonotonic: nowMonotonic, nowWall: Date()),
              sinceAttempt < Self.manualHardFloorSeconds else { return nil }
        return max(Self.manualHardFloorSeconds - sinceAttempt, 0)
    }

    func fetch(trigger: RefreshTrigger) async throws -> ProviderSnapshot {
        // Read MainActor settings BEFORE entering the synchronous actor decision
        // section so two callers cannot race across an `await` suspension point.
        let config = await MainActor.run {
            let s = AppSettings.shared
            return Config(
                cooldownSeconds: s.antigravityCooldown.seconds,
                customCLIPath: s.antigravityCLIPath,
                customProxyURL: s.antigravityProxyURL)
        }

        switch try acquireOrReuseRun(trigger: trigger, config: config) {
        case .cached(let snapshot):
            return snapshot
        case .join(let runID, let waiterID):
            return try await awaitRun(runID: runID, waiterID: waiterID)
        }
    }

    /// Synchronous (zero-`await`) actor critical section: single-flight check,
    /// cooldown/backoff evaluation, pre-spawn validation, and task registration
    /// happen atomically.
    private func acquireOrReuseRun(trigger: RefreshTrigger,
                                   config: Config) throws -> AcquireResult {
        if var existing = inFlight {
            let waiterID = UUID()
            existing.registeredWaiters.insert(waiterID)
            inFlight = existing
            return .join(runID: existing.id, waiterID: waiterID)
        }

        let nowMonotonic = clock.now
        let nowWall = Date()
        let sinceAttempt = elapsedSinceLastAttempt(nowMonotonic: nowMonotonic, nowWall: nowWall)

        switch trigger {
        case .automatic:
            if config.cooldownSeconds <= 0 {
                if let failure = lastOutcomeFailure { throw failure }
                if let cached = cachedSnapshot { return .cached(cached) }
                throw ProviderFailure.notConfigured(
                    "Antigravity is set to manual refresh — click Refresh to check.")
            }
            if case .active(let until, let failure, _, _) = backoff, nowMonotonic < until {
                throw failure
            }
            if needsConfigVerification {
                if let sinceAttempt, sinceAttempt < Self.manualHardFloorSeconds {
                    throw ProviderFailure.transient(
                        "Antigravity settings updated — waiting for 60s cooldown before re-checking.")
                }
            } else if let sinceAttempt,
                      sinceAttempt < config.cooldownSeconds + currentAutoJitterSeconds {
                if let failure = lastOutcomeFailure { throw failure }
                if let cached = cachedSnapshot { return .cached(cached) }
                throw ProviderFailure.transient(
                    "Antigravity cooling down after a recent check — click Refresh to check now.")
            }

        case .settingsApply:
            // Never bypass active server rate-limit backoff (e.g. 429).
            if case .active(let until, let failure, let isRateLimited, _) = backoff,
               isRateLimited,
               nowMonotonic < until {
                throw failure
            }
            if let sinceAttempt, sinceAttempt < Self.manualHardFloorSeconds {
                if needsConfigVerification {
                    throw ProviderFailure.transient(
                        "Antigravity settings updated — waiting for 60s cooldown before re-checking.")
                }
                if let failure = lastOutcomeFailure { throw failure }
                if let cached = cachedSnapshot { return .cached(cached) }
                throw ProviderFailure.transient(
                    "Antigravity was checked less than a minute ago — please wait before retrying.")
            }

        case .manual:
            // Respect server rate-limit backoff on manual Refresh too.
            if case .active(let until, let failure, let isRateLimited, _) = backoff,
               isRateLimited,
               nowMonotonic < until {
                throw failure
            }
            if let sinceAttempt, sinceAttempt < Self.manualHardFloorSeconds {
                if let failure = lastOutcomeFailure { throw failure }
                if needsConfigVerification {
                    throw ProviderFailure.transient(
                        "Antigravity settings updated — waiting for 60s cooldown before re-checking.")
                }
                if let cached = cachedSnapshot { return .cached(cached) }
                throw ProviderFailure.transient(
                    "Antigravity was checked less than a minute ago — please wait before retrying.")
            }
        }

        // Pre-spawn config validation: do NOT consume the 60s hard floor when
        // no subprocess is launched (so fixing a missing path works immediately).
        // Automatic retries are still bounded by configFailureBackoffSeconds.
        if let proxyValidationError = AntigravityProvider.validateProxyURL(config.customProxyURL) {
            let failure = ProviderFailure.notConfigured(proxyValidationError)
            lastOutcomeFailure = failure
            lastOutcomeWasRateLimited = false
            needsConfigVerification = false
            recordFailure(failure, isRateLimited: false, config: config, now: nowMonotonic)
            throw failure
        }
        guard let cliPath = AntigravityProvider.discoverCLIPath(customPath: config.customCLIPath) else {
            let failure: ProviderFailure
            if !config.customCLIPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                failure = .notConfigured(
                    "Configured Antigravity CLI path is missing or not an executable file.")
            } else {
                failure = .notConfigured(
                    "Antigravity CLI (`agy`) not found — install it or set the path in Settings.")
            }
            lastOutcomeFailure = failure
            lastOutcomeWasRateLimited = false
            needsConfigVerification = false
            recordFailure(failure, isRateLimited: false, config: config, now: nowMonotonic)
            throw failure
        }

        let runID = UUID()
        let waiterID = UUID()
        let generation = configGeneration
        let spawnGate = AntigravitySpawnGate()

        let task = Task<ProviderSnapshot, Error> {
            try await Self.runProbe(executablePath: cliPath, config: config, spawnGate: spawnGate)
        }
        inFlight = InFlightRun(
            id: runID,
            generation: generation,
            spawnGate: spawnGate,
            task: task,
            registeredWaiters: [waiterID],
            waiters: [:])

        // Single completion handler owned by the service so state updates and
        // waiter fan-out happen once even with concurrent callers.
        Task { [weak self] in
            let outcome: Result<ProviderSnapshot, Error>
            do {
                outcome = .success(try await task.value)
            } catch {
                outcome = .failure(error)
            }
            await self?.finishRun(runID: runID, generation: generation, config: config, outcome: outcome)
        }

        return .join(runID: runID, waiterID: waiterID)
    }

    private func awaitRun(runID: UUID, waiterID: UUID) async throws -> ProviderSnapshot {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                self.attachWaiter(runID: runID, waiterID: waiterID, continuation: continuation)
            }
        } onCancel: {
            Task {
                await self.cancelWaiter(runID: runID, waiterID: waiterID)
            }
        }
    }

    private func attachWaiter(runID: UUID,
                              waiterID: UUID,
                              continuation: CheckedContinuation<ProviderSnapshot, Error>) {
        if cancelledBeforeAttach.remove(waiterID) != nil {
            continuation.resume(throwing: CancellationError())
            return
        }
        if let outcome = pendingOutcomes.removeValue(forKey: waiterID) {
            continuation.resume(with: outcome)
            return
        }
        guard var current = inFlight,
              current.id == runID,
              current.registeredWaiters.contains(waiterID) else {
            continuation.resume(throwing: CancellationError())
            return
        }
        current.waiters[waiterID] = continuation
        inFlight = current
    }

    private func cancelWaiter(runID: UUID, waiterID: UUID) {
        if pendingOutcomes.removeValue(forKey: waiterID) != nil {
            return
        }
        guard var current = inFlight, current.id == runID else { return }
        guard current.registeredWaiters.remove(waiterID) != nil else { return }

        if let continuation = current.waiters.removeValue(forKey: waiterID) {
            continuation.resume(throwing: CancellationError())
        } else {
            cancelledBeforeAttach.insert(waiterID)
        }

        if current.registeredWaiters.isEmpty {
            // Atomically prevent an unstarted spawn OR record an already-spawned
            // child BEFORE clearing `inFlight` so a replacement refresh cannot
            // bypass the 60s hard floor.
            if let spawned = current.spawnGate.cancelAndReadSpawnTime() {
                recordSpawnedAttempt(monotonic: spawned.monotonic, wall: spawned.wall)
            }
            // Detach from `inFlight` BEFORE cancelling so no new caller can
            // join a cancelling probe.
            inFlight = nil
            current.task.cancel()
        } else {
            inFlight = current
        }
    }

    private func finishRun(runID: UUID,
                           generation: UInt64,
                           config: Config,
                           outcome: Result<ProviderSnapshot, Error>) {
        // Only an active run may commit shared state or notify waiters. If the
        // last waiter cancelled and detached `inFlight`, ignore late completions.
        guard let current = inFlight, current.id == runID else { return }
        inFlight = nil

        let nowMonotonic = clock.now
        let isCurrentConfig = (generation == configGeneration)

        if let spawned = current.spawnGate.spawnTime {
            recordSpawnedAttempt(monotonic: spawned.monotonic, wall: spawned.wall)
        }

        var waiterOutcome = outcome
        switch outcome {
        case .success(let snapshot):
            if !isCurrentConfig {
                // Settings Apply superseded this probe's config while it was
                // running: discard the obsolete snapshot so it cannot overwrite
                // cache/UI or clear pending verification for the new config.
                waiterOutcome = .failure(CancellationError())
                break
            }
            cachedSnapshot = snapshot
            lastOutcomeFailure = nil
            lastOutcomeWasRateLimited = false
            currentAutoJitterSeconds = Double.random(in: 0...Self.autoJitterMaxSeconds)
            backoff = .none
            needsConfigVerification = false

        case .failure(let error):
            if error is CancellationError {
                // Explicit cancellation is not a backend failure and must not
                // poison future refreshes with failure backoff.
                break
            }
            let failure: ProviderFailure
            let isRateLimited: Bool
            if case let probeError as AntigravityProbeError = error {
                switch probeError {
                case .preSpawn(let underlying):
                    failure = underlying
                    isRateLimited = false
                case .rateLimited(let underlying):
                    failure = underlying
                    isRateLimited = true
                }
            } else if let providerFailure = error as? ProviderFailure {
                failure = providerFailure
                isRateLimited = false
            } else {
                failure = .transient("Antigravity could not be refreshed.")
                isRateLimited = false
            }

            waiterOutcome = .failure(failure)

            if !isCurrentConfig && !isRateLimited {
                // Settings Apply already superseded this probe's config (e.g.
                // old proxy timed out or failed): do not surface the obsolete
                // failure to UI waiters or attach backoff to the new config.
                waiterOutcome = .failure(CancellationError())
                break
            }
            lastOutcomeFailure = failure
            lastOutcomeWasRateLimited = isRateLimited
            if isCurrentConfig {
                needsConfigVerification = false
            }
            recordFailure(failure, isRateLimited: isRateLimited, config: config, now: nowMonotonic)
        }

        for waiterID in current.registeredWaiters {
            if let continuation = current.waiters[waiterID] {
                continuation.resume(with: waiterOutcome)
            } else {
                pendingOutcomes[waiterID] = waiterOutcome
            }
        }
    }

    private static func isLongConfigBackoff(_ failure: ProviderFailure) -> Bool {
        switch failure {
        case .notConfigured, .authExpired:
            return true
        case .transient(let msg):
            return msg.localizedCaseInsensitiveContains("location")
        }
    }

    private func recordFailure(_ failure: ProviderFailure,
                               isRateLimited: Bool,
                               config: Config,
                               now: ContinuousClock.Instant) {
        let prevTransient: Int
        if case .active(_, _, _, let count) = backoff {
            prevTransient = count
        } else {
            prevTransient = 0
        }

        let delay: TimeInterval
        let nextTransient: Int
        if !isRateLimited && Self.isLongConfigBackoff(failure) {
            delay = max(config.cooldownSeconds, Self.configFailureBackoffSeconds)
            nextTransient = 0
        } else {
            let idx = min(prevTransient, Self.transientBackoffSchedule.count - 1)
            delay = max(config.cooldownSeconds, Self.transientBackoffSchedule[idx])
            nextTransient = prevTransient + 1
        }
        backoff = .active(until: now.advanced(by: .seconds(delay)),
                          failure: failure,
                          isRateLimited: isRateLimited,
                          consecutiveTransient: nextTransient)
        agyLogger.info("backoff active for \(Int(delay))s after failure (rateLimited=\(isRateLimited))")
    }

    private func elapsedSinceLastAttempt(nowMonotonic: ContinuousClock.Instant,
                                         nowWall: Date) -> TimeInterval? {
        if let last = lastAttemptMonotonic {
            return Self.durationSeconds(nowMonotonic - last)
        }
        if let wall = persistedLastAttemptWall {
            let delta = nowWall.timeIntervalSince(wall)
            return delta >= 0 ? delta : nil
        }
        return nil
    }

    private static func durationSeconds(_ duration: Duration) -> TimeInterval {
        let (seconds, attoseconds) = duration.components
        return TimeInterval(seconds) + TimeInterval(attoseconds) / 1e18
    }

    private static func decorateLocationErrorIfPACOnly(_ failure: ProviderFailure,
                                                       customProxyURL: String) -> ProviderFailure {
        if case .transient(let msg) = failure,
           msg.localizedCaseInsensitiveContains("location"),
           customProxyURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           AntigravityCLI.isPACOnlySystemProxy() {
            return .transient(
                "Antigravity unavailable in this location — PAC system proxy isn't inherited; set Proxy URL in Settings.")
        }
        return failure
    }

    private static func runProbe(
        executablePath cliPath: String,
        config: Config,
        spawnGate: AntigravitySpawnGate? = nil
    ) async throws -> ProviderSnapshot {
        let result = try await AntigravityCLI.runUsageJSON(
            executablePath: cliPath,
            customProxyURL: config.customProxyURL,
            spawnGate: spawnGate)

        guard !result.timedOut else {
            throw ProviderFailure.transient("Antigravity CLI timed out; will retry later.")
        }
        guard !result.stdoutOverflowed else {
            throw ProviderFailure.transient("Antigravity CLI output exceeded safety limit.")
        }

        let stderrText = String(data: result.stderr, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let stdoutText = String(data: result.stdout, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        if result.exitCode != 0 {
            let classified = AntigravityUsageParser.classifyError(stdout: stdoutText, stderr: stderrText)
            if classified.isRateLimited {
                throw AntigravityProbeError.rateLimited(classified.failure)
            }
            throw decorateLocationErrorIfPACOnly(classified.failure, customProxyURL: config.customProxyURL)
        }

        guard !result.stdout.isEmpty else {
            let classified = AntigravityUsageParser.classifyError(stdout: stdoutText, stderr: stderrText)
            if classified.isRateLimited {
                throw AntigravityProbeError.rateLimited(classified.failure)
            }
            throw decorateLocationErrorIfPACOnly(classified.failure, customProxyURL: config.customProxyURL)
        }

        do {
            return try AntigravityUsageParser.parse(jsonData: result.stdout, fetchedAt: Date())
        } catch let failure as ProviderFailure {
            throw decorateLocationErrorIfPACOnly(failure, customProxyURL: config.customProxyURL)
        }
    }
}

// MARK: - JSON Parser

enum AntigravityUsageParser {
    static let geminiGroupID = "gemini"
    static let claudeGPTGroupID = "claudeGPT"

    private static let allowedErrorStatuses: Set<String> = [
        "ERROR", "CANCELED", "INTERRUPTED", "INVALID", "WAITING", "RUNNING",
    ]

    /// Accepts both JSON numbers and proto3 numeric strings (e.g. `"500"`).
    private struct FlexibleDouble: Decodable {
        let value: Double

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let double = try? container.decode(Double.self) {
                value = double
            } else if let string = try? container.decode(String.self),
                      let double = Double(string) {
                value = double
            } else {
                throw DecodingError.typeMismatch(
                    Double.self,
                    .init(codingPath: decoder.codingPath,
                          debugDescription: "Expected number or numeric string"))
            }
        }
    }

    /// Accepts either a plain error string or a structured
    /// `{ code / status / message / shortError / error }` object.
    private struct FlexibleErrorText: Decodable {
        let text: String
        let code: Int?
        let status: String?

        var isRateLimited: Bool {
            if code == 429 { return true }
            if let status {
                let normalized = status.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
                if normalized == "RESOURCE_EXHAUSTED" || normalized == "TOO_MANY_REQUESTS" {
                    return true
                }
            }
            return false
        }

        private enum CodingKeys: String, CodingKey {
            case message, shortError, error, code, status
        }

        init(from decoder: Decoder) throws {
            if let single = try? decoder.singleValueContainer(),
               let string = try? single.decode(String.self) {
                text = string
                code = nil
                status = nil
                return
            }
            if let keyed = try? decoder.container(keyedBy: CodingKeys.self) {
                text = (try? keyed.decode(String.self, forKey: .message))
                    ?? (try? keyed.decode(String.self, forKey: .shortError))
                    ?? (try? keyed.decode(String.self, forKey: .error))
                    ?? ""
                if let intCode = try? keyed.decode(Int.self, forKey: .code) {
                    code = intCode
                    status = try? keyed.decode(String.self, forKey: .status)
                } else if let strCode = try? keyed.decode(String.self, forKey: .code) {
                    code = Int(strCode.trimmingCharacters(in: .whitespacesAndNewlines))
                    status = (try? keyed.decode(String.self, forKey: .status)) ?? strCode
                } else {
                    code = nil
                    status = try? keyed.decode(String.self, forKey: .status)
                }
                return
            }
            text = ""
            code = nil
            status = nil
        }
    }

    private struct Envelope: Decodable {
        struct Command: Decodable {
            let name: String?
            let data: UsageData?
        }
        struct UsageData: Decodable {
            let groups: [Group]?
        }
        struct Group: Decodable {
            let name: String?
            let buckets: [Bucket]?
        }
        struct Bucket: Decodable {
            let id: String?
            let name: String?
            let window: String?
            let remainingFraction: FlexibleDouble?
            let remainingAmount: FlexibleDouble?
            let resetTime: String?
            let disabled: Bool?
        }

        let status: String?
        let error: FlexibleErrorText?
        let command: Command?
        let groups: [Group]?
    }

    private enum GroupFamily: Int {
        case gemini = 0
        case claudeGPT = 1
        case other = 2

        var groupID: String? {
            switch self {
            case .gemini: AntigravityUsageParser.geminiGroupID
            case .claudeGPT: AntigravityUsageParser.claudeGPTGroupID
            case .other: nil
            }
        }
    }

    private struct RankedMetric {
        let familyRank: Int
        let windowRank: Int
        let metric: QuotaMetric
    }

    static func parse(jsonData: Data, fetchedAt: Date = Date()) throws -> ProviderSnapshot {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase

        let envelope: Envelope
        do {
            envelope = try decoder.decode(Envelope.self, from: jsonData)
        } catch {
            let text = String(data: jsonData, encoding: .utf8) ?? ""
            if let classified = maybeClassifyKnownText(text) {
                if classified.isRateLimited {
                    throw AntigravityProbeError.rateLimited(classified.failure)
                }
                throw classified.failure
            }
            throw ProviderFailure.transient("Could not parse Antigravity usage response.")
        }

        if let classified = classifyStructuredJSON(data: jsonData) {
            if classified.isRateLimited {
                throw AntigravityProbeError.rateLimited(classified.failure)
            }
            throw classified.failure
        }

        if let rawStatus = envelope.status?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawStatus.isEmpty,
           rawStatus.uppercased() != "SUCCESS" {
            let upper = rawStatus.uppercased()
            if Self.allowedErrorStatuses.contains(upper) {
                throw ProviderFailure.transient("Antigravity CLI reported status \(upper).")
            }
            throw ProviderFailure.transient("Antigravity CLI returned an unexpected status.")
        }

        if let commandName = envelope.command?.name,
           !commandName.isEmpty,
           commandName.lowercased() != "usage" {
            throw ProviderFailure.transient("Unexpected Antigravity CLI command response.")
        }

        let groups = envelope.command?.data?.groups ?? envelope.groups ?? []
        var rankedMetrics: [RankedMetric] = []
        var extras: [ExtraInfo] = []
        var seenMetricIDs: Set<String> = []
        var seenExtraIDs: Set<String> = []

        func uniqueID(_ base: String, groupIndex: Int, bucketIndex: Int, in seen: inout Set<String>) -> String {
            if seen.insert(base).inserted { return base }
            var candidate = "\(base)-\(groupIndex)-\(bucketIndex)"
            var suffix = 2
            while !seen.insert(candidate).inserted {
                candidate = "\(base)-\(groupIndex)-\(bucketIndex)-\(suffix)"
                suffix += 1
            }
            return candidate
        }

        for (groupIndex, group) in groups.enumerated() {
            let groupName = group.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let family = classifyGroup(name: groupName, buckets: group.buckets ?? [])

            for (index, bucket) in (group.buckets ?? []).enumerated() {
                if bucket.disabled == true { continue }

                let rawID = (bucket.id?.isEmpty == false)
                    ? bucket.id!
                    : "\(groupName.lowercased())-\(bucket.window ?? "bucket")-\(index)"
                let kind = classifyWindow(bucket.window, bucketID: rawID)

                if let remaining = bucket.remainingFraction?.value, remaining.isFinite {
                    let usedRatio = min(max(1.0 - remaining, 0.0), 1.0)
                    let resetDate = parseResetDate(bucket.resetTime)
                    let title = metricTitle(
                        family: family,
                        groupName: groupName,
                        kind: kind,
                        fallbackName: bucket.name)
                    let metricID = uniqueID(
                        "antigravity.\(rawID)",
                        groupIndex: groupIndex,
                        bucketIndex: index,
                        in: &seenMetricIDs)

                    let metric = QuotaMetric(
                        id: metricID,
                        kind: kind,
                        title: title,
                        usedRatio: usedRatio,
                        resetDate: resetDate,
                        windowSeconds: kind?.defaultWindowSeconds,
                        group: family.groupID)

                    let windowRank: Int = switch kind {
                    case .session: 0
                    case .weekly: 1
                    case nil: 2
                    }
                    rankedMetrics.append(RankedMetric(
                        familyRank: family.rawValue,
                        windowRank: windowRank,
                        metric: metric))
                } else if let amount = bucket.remainingAmount?.value, amount.isFinite {
                    let label = metricTitle(
                        family: family,
                        groupName: groupName,
                        kind: kind,
                        fallbackName: bucket.name)
                    let extraID = uniqueID(
                        "antigravity.amount.\(rawID)",
                        groupIndex: groupIndex,
                        bucketIndex: index,
                        in: &seenExtraIDs)
                    extras.append(ExtraInfo(
                        id: extraID,
                        label: label,
                        value: "\(Self.formatAmount(amount)) left"))
                }
            }
        }

        rankedMetrics.sort { lhs, rhs in
            if lhs.familyRank != rhs.familyRank { return lhs.familyRank < rhs.familyRank }
            if lhs.windowRank != rhs.windowRank { return lhs.windowRank < rhs.windowRank }
            return lhs.metric.id < rhs.metric.id
        }

        let metrics = rankedMetrics.map(\.metric)
        guard !metrics.isEmpty || !extras.isEmpty else {
            throw ProviderFailure.transient("Antigravity usage response had no quota buckets.")
        }

        extras.append(ExtraInfo(
            id: "antigravity.checked",
            label: "Last checked",
            value: Self.clockString(fetchedAt)))

        return ProviderSnapshot(
            providerID: .antigravity,
            planName: nil,
            metrics: metrics,
            extras: extras,
            fetchedAt: fetchedAt)
    }

    struct ClassifiedFailure: Sendable {
        let failure: ProviderFailure
        let isRateLimited: Bool
    }

    static func classifyError(stdout: String, stderr: String) -> ClassifiedFailure {
        var firstNonRateLimit: ClassifiedFailure?
        for stream in [stdout, stderr] where !stream.isEmpty {
            if let data = stream.data(using: .utf8),
               let structured = classifyStructuredJSON(data: data) {
                if structured.isRateLimited { return structured }
                if firstNonRateLimit == nil { firstNonRateLimit = structured }
            }
        }
        let combined = "\(stderr)\n\(stdout)"
        if let classified = maybeClassifyKnownText(combined) {
            if classified.isRateLimited { return classified }
            if firstNonRateLimit == nil { firstNonRateLimit = classified }
        }
        if let firstNonRateLimit {
            return firstNonRateLimit
        }
        return ClassifiedFailure(
            failure: .transient("Antigravity CLI failed — run `agy usage` in a terminal to check."),
            isRateLimited: false)
    }

    private static func classifyStructuredJSON(data: Data) -> ClassifiedFailure? {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase

        var candidates: [FlexibleErrorText] = []
        if let envelope = try? decoder.decode(Envelope.self, from: data),
           let nested = envelope.error {
            candidates.append(nested)
        }
        if let topLevel = try? decoder.decode(FlexibleErrorText.self, from: data) {
            candidates.append(topLevel)
        }

        if candidates.contains(where: \.isRateLimited) {
            return ClassifiedFailure(
                failure: .transient("Antigravity rate limited the check; backing off automatically."),
                isRateLimited: true)
        }
        var firstNonRateLimit: ClassifiedFailure?
        for candidate in candidates {
            if let classified = maybeClassifyKnownText(candidate.text) {
                if classified.isRateLimited { return classified }
                if firstNonRateLimit == nil { firstNonRateLimit = classified }
            }
        }
        return firstNonRateLimit
    }

    /// Formats arbitrary finite `remaining_amount` values without trapping on
    /// values outside `Int` bounds (e.g. `1e20`) and preserving decimals cleanly.
    static func formatAmount(_ amount: Double) -> String {
        let clamped = max(amount, 0)
        if clamped == 0 { return "0" }
        let rounded = clamped.rounded()
        if abs(clamped - rounded) < 1e-6, let exactInt = Int64(exactly: rounded) {
            return String(exactInt)
        }
        if clamped >= 1e15 {
            return String(format: "%.2e", clamped)
        }
        return clamped.formatted(.number.grouping(.never).precision(.fractionLength(0...2)))
    }

    private static func maybeClassifyKnownText(_ text: String) -> ClassifiedFailure? {
        let lower = text.lowercased()
        if lower.contains("unknown command") || lower.contains("unknown flag")
            || lower.contains("flag provided but not defined") {
            return ClassifiedFailure(
                failure: .notConfigured(
                    "Antigravity CLI is outdated — run `agy update` to enable `agy usage --json`."),
                isRateLimited: false)
        }
        if lower.contains("not currently available in your location")
            || lower.contains("eligibility check failed") {
            return ClassifiedFailure(
                failure: .transient(
                    "Antigravity unavailable in this location — check your proxy or account region."),
                isRateLimited: false)
        }
        if lower.contains("authentication required")
            || lower.contains("not signed in")
            || lower.contains("not authenticated")
            || lower.contains("please sign in")
            || lower.contains("invalid_grant")
            || lower.contains("unauthorized") {
            return ClassifiedFailure(
                failure: .authExpired(
                    "Antigravity CLI not signed in — run `agy` in a terminal to log in."),
                isRateLimited: false)
        }
        if lower.contains("http 429")
            || lower.contains("code 429")
            || lower.contains("status 429")
            || lower.contains("(429)")
            || lower.contains("too many requests")
            || lower.contains("rate limit")
            || lower.contains("resource_exhausted") {
            return ClassifiedFailure(
                failure: .transient("Antigravity rate limited the check; backing off automatically."),
                isRateLimited: true)
        }
        return nil
    }

    /// Epoch-zero (`1970-01-01T00:00:00Z`) is returned for untouched buckets whose
    /// window has not started yet; treat it as nil so the UI omits the countdown
    /// and pace tick rather than claiming "resetting now".
    private static func parseResetDate(_ raw: String?) -> Date? {
        guard let raw, !raw.isEmpty,
              let date = DateParsing.parse(raw),
              date.timeIntervalSince1970 > 0 else { return nil }
        return date
    }

    private static func classifyGroup(name: String, buckets: [Envelope.Bucket]) -> GroupFamily {
        let lower = name.lowercased()
        if lower.contains("gemini")
            || buckets.contains(where: { ($0.id ?? "").lowercased().hasPrefix("gemini") }) {
            return .gemini
        }
        if lower.contains("claude") || lower.contains("gpt")
            || buckets.contains(where: { ($0.id ?? "").lowercased().hasPrefix("3p") }) {
            return .claudeGPT
        }
        return .other
    }

    private static func classifyWindow(_ window: String?, bucketID: String) -> MetricKind? {
        let w = (window ?? "").lowercased()
        let id = bucketID.lowercased()
        if w == "5h" || w == "five_hour" || w == "session" || id.hasSuffix("-5h") {
            return .session
        }
        if w == "weekly" || w == "7d" || w == "week" || id.hasSuffix("-weekly") {
            return .weekly
        }
        return nil
    }

    /// Short labels sized to fit cleanly inside QuotaRowView's 92pt label column.
    private static func metricTitle(family: GroupFamily, groupName: String,
                                    kind: MetricKind?, fallbackName: String?) -> String {
        switch (family, kind) {
        case (.gemini, .session): return "Gemini 5h"
        case (.gemini, .weekly): return "Gemini weekly"
        case (.claudeGPT, .session): return "Claude/GPT 5h"
        case (.claudeGPT, .weekly): return "Claude/GPT 7d"
        default:
            let prefix = groupName.isEmpty ? "Quota" : groupName
            switch kind {
            case .session: return "\(prefix) 5h"
            case .weekly: return "\(prefix) 7d"
            case nil: return fallbackName ?? prefix
            }
        }
    }

    private static func clockString(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: date)
    }
}

// MARK: - Sandboxed Subprocess Runner

enum AntigravityCLI {
    struct RunResult: Sendable {
        let exitCode: Int32
        let stdout: Data
        let stderr: Data
        let timedOut: Bool
        let stdoutOverflowed: Bool
    }

    static let defaultTimeoutSeconds: TimeInterval = 25
    private static let maxStdoutBytes = 1_048_576 // 1 MiB
    private static let maxStderrBytes = 65_536    // 64 KiB
    private static let postExitDrainGraceMs = 300
    private static let normalExitTermToKillGraceMs = 150
    private static let termToKillGraceMs = 400
    private static let killToReaderStopGraceMs = 300

    /// Launches `agy usage --json` in its own process group with:
    /// - `AGY_CLI_DISABLE_AUTO_UPDATE=true`
    /// - private empty working directory (`0700`)
    /// - best-effort browser-launch mitigation via PATH `open` + `BROWSER` stubs
    ///   (covers CLIs that invoke `open` via PATH or honor `BROWSER`; cannot
    ///   intercept direct LaunchServices calls if a future CLI uses them)
    /// - static macOS HTTP/HTTPS/SOCKS system proxies (or validated Settings override)
    /// - bounded poll-based pipe reads, stdin `/dev/null`, and unified lifecycle
    ///   teardown that kills the process group before reaping `pid`.
    fileprivate static func runUsageJSON(
        executablePath: String,
        customProxyURL: String,
        timeoutSeconds: TimeInterval = defaultTimeoutSeconds,
        spawnGate: AntigravitySpawnGate? = nil
    ) async throws -> RunResult {
        try Task.checkCancellation()
        if let err = AntigravityProvider.validateProxyURL(customProxyURL) {
            throw AntigravityProbeError.preSpawn(.notConfigured(err))
        }

        let probeDir: URL
        do {
            probeDir = try makeProbeDirectory()
        } catch {
            throw AntigravityProbeError.preSpawn(
                .transient("Failed to prepare temporary directory for Antigravity CLI."))
        }
        defer { try? FileManager.default.removeItem(at: probeDir) }

        let env = buildEnvironment(probeDir: probeDir, customProxyURL: customProxyURL)
        return try await spawnAndCollect(
            executablePath: executablePath,
            arguments: [executablePath, "usage", "--json"],
            environment: env,
            workingDirectory: probeDir.path(percentEncoded: false),
            timeoutSeconds: timeoutSeconds,
            spawnGate: spawnGate)
    }

    private static func makeProbeDirectory() throws -> URL {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory
            .appending(path: "manabar-agy-\(UUID().uuidString)", directoryHint: .isDirectory)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        do {
            let stubBody = Data("#!/bin/sh\nexit 1\n".utf8)
            for name in ["open", "block-browser"] {
                let stubURL = dir.appending(path: name)
                try stubBody.write(to: stubURL, options: .withoutOverwriting)
                try fm.setAttributes([.posixPermissions: 0o700],
                                     ofItemAtPath: stubURL.path(percentEncoded: false))
            }
            return dir
        } catch {
            // Clean up partially initialized directory before propagating.
            try? fm.removeItem(at: dir)
            throw error
        }
    }

    private static func buildEnvironment(probeDir: URL, customProxyURL: String) -> [String: String] {
        let fm = FileManager.default
        let inherited = ProcessInfo.processInfo.environment
        let probePath = probeDir.path(percentEncoded: false)
        let basePath = inherited["PATH"] ?? "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"

        var env: [String: String] = [
            "HOME": fm.homeDirectoryForCurrentUser.path(percentEncoded: false),
            "USER": inherited["USER"] ?? NSUserName(),
            "LOGNAME": inherited["LOGNAME"] ?? NSUserName(),
            "LANG": inherited["LANG"] ?? "en_US.UTF-8",
            "TMPDIR": inherited["TMPDIR"] ?? NSTemporaryDirectory(),
            "PATH": "\(probePath):\(basePath)",
            "BROWSER": probeDir.appending(path: "block-browser").path(percentEncoded: false),
            "AGY_CLI_DISABLE_AUTO_UPDATE": "true",
            "TERM": "dumb",
            "NO_COLOR": "1",
        ]

        let trimmedOverride = customProxyURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedOverride.isEmpty {
            env["HTTPS_PROXY"] = trimmedOverride
            env["https_proxy"] = trimmedOverride
            env["HTTP_PROXY"] = trimmedOverride
            env["http_proxy"] = trimmedOverride
            env["ALL_PROXY"] = trimmedOverride
            env["all_proxy"] = trimmedOverride
        } else {
            applySystemOrInheritedProxies(into: &env, inherited: inherited)
        }
        return env
    }

    /// Returns true when macOS system proxy uses only a PAC script with no
    /// static HTTP/HTTPS/SOCKS proxy configured.
    static func isPACOnlySystemProxy() -> Bool {
        guard let rawSettings = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any] else {
            return false
        }
        let pacEnabled = (rawSettings[kCFNetworkProxiesProxyAutoConfigEnable as String] as? Int) == 1
        let hasStatic = (rawSettings[kCFNetworkProxiesHTTPSEnable as String] as? Int) == 1
            || (rawSettings[kCFNetworkProxiesHTTPEnable as String] as? Int) == 1
            || (rawSettings[kCFNetworkProxiesSOCKSEnable as String] as? Int) == 1
        return pacEnabled && !hasStatic
    }

    static func formatProxyURL(scheme: String, host: String, port: Int) -> String {
        let formattedHost = (host.contains(":") && !host.hasPrefix("[")) ? "[\(host)]" : host
        return "\(scheme)://\(formattedHost):\(port)"
    }

    private static func applySystemOrInheritedProxies(into env: inout [String: String],
                                                      inherited: [String: String]) {
        if let rawSettings = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any] {
            if let httpsEnabled = rawSettings[kCFNetworkProxiesHTTPSEnable as String] as? Int,
               httpsEnabled == 1,
               let host = rawSettings[kCFNetworkProxiesHTTPSProxy as String] as? String, !host.isEmpty,
               let port = rawSettings[kCFNetworkProxiesHTTPSPort as String] as? Int, port > 0 {
                let url = Self.formatProxyURL(scheme: "http", host: host, port: port)
                env["HTTPS_PROXY"] = url
                env["https_proxy"] = url
            }
            if let httpEnabled = rawSettings[kCFNetworkProxiesHTTPEnable as String] as? Int,
               httpEnabled == 1,
               let host = rawSettings[kCFNetworkProxiesHTTPProxy as String] as? String, !host.isEmpty,
               let port = rawSettings[kCFNetworkProxiesHTTPPort as String] as? Int, port > 0 {
                let url = Self.formatProxyURL(scheme: "http", host: host, port: port)
                env["HTTP_PROXY"] = url
                env["http_proxy"] = url
            }
            if let socksEnabled = rawSettings[kCFNetworkProxiesSOCKSEnable as String] as? Int,
               socksEnabled == 1,
               let host = rawSettings[kCFNetworkProxiesSOCKSProxy as String] as? String, !host.isEmpty,
               let port = rawSettings[kCFNetworkProxiesSOCKSPort as String] as? Int, port > 0 {
                let url = Self.formatProxyURL(scheme: "socks5h", host: host, port: port)
                env["ALL_PROXY"] = url
                env["all_proxy"] = url
                if env["HTTPS_PROXY"] == nil {
                    env["HTTPS_PROXY"] = url
                    env["https_proxy"] = url
                }
            }
            if let exceptions = rawSettings[kCFNetworkProxiesExceptionsList as String] as? [String],
               !exceptions.isEmpty {
                let noProxy = exceptions.joined(separator: ",")
                env["NO_PROXY"] = noProxy
                env["no_proxy"] = noProxy
            }
        }

        // Preserve inherited proxy variables only when static system proxies did not populate them.
        for key in ["HTTPS_PROXY", "https_proxy", "HTTP_PROXY", "http_proxy",
                    "ALL_PROXY", "all_proxy", "NO_PROXY", "no_proxy"] {
            if env[key] == nil, let value = inherited[key], !value.isEmpty {
                env[key] = value
            }
        }
    }

    /// Thread-safe pipe accumulator and reader stop signal.
    private final class PipeState: @unchecked Sendable {
        private let lock = NSLock()
        private var stdoutData = Data()
        private var stdoutOverflowed = false
        private var stderrData = Data()
        private var stopReadingFlag = false

        var shouldStopReading: Bool {
            lock.lock()
            defer { lock.unlock() }
            return stopReadingFlag
        }

        func requestStopReading() {
            lock.lock()
            stopReadingFlag = true
            lock.unlock()
        }

        func setStdout(_ data: Data, overflowed: Bool) {
            lock.lock()
            stdoutData = data
            stdoutOverflowed = overflowed
            lock.unlock()
        }

        func setStderr(_ data: Data) {
            lock.lock()
            stderrData = data
            lock.unlock()
        }

        func snapshot() -> (stdout: Data, stderr: Data, overflowed: Bool) {
            lock.lock()
            defer { lock.unlock() }
            return (stdoutData, stderrData, stdoutOverflowed)
        }
    }

    /// Single-queue lifecycle controller owning all signals, timers, process-exit
    /// observation, pipe completion, and final `waitpid` reaping.
    ///
    /// Ordering invariant: `childPID` is NEVER reaped with `waitpid` until all
    /// process-group `kill(-childPID, ...)` escalations are complete and timers
    /// are cancelled, preventing PID/PGID reuse races and guaranteeing surviving
    /// grandchildren (even those ignoring SIGTERM or holding pipe FDs) are
    /// terminated before completion.
    private final class SubprocessLifecycle: @unchecked Sendable {
        private let queue = DispatchQueue(label: "com.roshan.manabar.agy-lifecycle", qos: .utility)
        private let pid: pid_t
        private let pipeState: PipeState
        private let timeoutSeconds: TimeInterval
        private let continuation: CheckedContinuation<RunResult, Error>

        private var exitSource: DispatchSourceProcess?
        private var overallTimer: DispatchSourceTimer?
        private var postExitTimer: DispatchSourceTimer?
        private var killEscalationTimer: DispatchSourceTimer?
        private var readerStopTimer: DispatchSourceTimer?
        private var normalExitKillTimer: DispatchSourceTimer?

        private var childExited = false
        private var ioDone = false
        private var teardownStarted = false
        private var finalizing = false
        private var sentSIGKILL = false
        private var timedOut = false
        private var cancelled = false
        private var finished = false
        private var reaped = false

        init(pid: pid_t,
             pipeState: PipeState,
             timeoutSeconds: TimeInterval,
             continuation: CheckedContinuation<RunResult, Error>) {
            self.pid = pid
            self.pipeState = pipeState
            self.timeoutSeconds = timeoutSeconds
            self.continuation = continuation
        }

        func start(stdoutFD: Int32, stderrFD: Int32) {
            let ioGroup = DispatchGroup()
            // Hard wall bound slightly beyond timeout + teardown grace so poll loops
            // can never stall indefinitely even under extreme scheduling delay.
            let hardReaderDeadlineNs = DispatchTime.now().uptimeNanoseconds
                + UInt64((timeoutSeconds + 3.0) * 1_000_000_000)

            ioGroup.enter()
            DispatchQueue.global(qos: .utility).async { [pipeState] in
                let (data, overflow) = AntigravityCLI.readBoundedPoll(
                    fd: stdoutFD,
                    limit: AntigravityCLI.maxStdoutBytes,
                    pipeState: pipeState,
                    deadlineNs: hardReaderDeadlineNs)
                close(stdoutFD)
                pipeState.setStdout(data, overflowed: overflow)
                ioGroup.leave()
            }

            ioGroup.enter()
            DispatchQueue.global(qos: .utility).async { [pipeState] in
                let (data, _) = AntigravityCLI.readBoundedPoll(
                    fd: stderrFD,
                    limit: AntigravityCLI.maxStderrBytes,
                    pipeState: pipeState,
                    deadlineNs: hardReaderDeadlineNs)
                close(stderrFD)
                pipeState.setStderr(data)
                ioGroup.leave()
            }

            ioGroup.notify(queue: queue) {
                self.handleIODone()
            }

            queue.async { [weak self] in
                guard let self, !self.finished else { return }

                // Install the overall timeout BEFORE observing child exit so a
                // fast synchronous exit path cancels it cleanly and never leaves
                // an orphaned timer retaining `self`.
                let timer = DispatchSource.makeTimerSource(queue: self.queue)
                timer.schedule(deadline: .now() + self.timeoutSeconds)
                timer.setEventHandler { [weak self] in
                    guard let self, !self.finished else { return }
                    self.timedOut = true
                    self.beginGroupTeardown()
                }
                self.overallTimer = timer
                timer.resume()

                let source = DispatchSource.makeProcessSource(
                    identifier: self.pid, eventMask: .exit, queue: self.queue)
                source.setEventHandler { [weak self] in
                    self?.handleChildExited()
                }
                self.exitSource = source
                source.resume()

                // Handle the narrow case where `pid` exited before the source registered.
                var info = siginfo_t()
                if waitid(P_PID, id_t(self.pid), &info, WEXITED | WNOHANG | WNOWAIT) == 0,
                   info.si_pid == self.pid {
                    self.handleChildExited()
                }
            }
        }

        func cancel() {
            queue.async {
                guard !self.finished else { return }
                self.cancelled = true
                self.beginGroupTeardown()
            }
        }

        private func handleChildExited() {
            guard !finished, !childExited else { return }
            childExited = true
            exitSource?.cancel()
            exitSource = nil

            if ioDone {
                finalizeIfReady()
                return
            }

            // Main child exited while stdout/stderr pipes are still open
            // (e.g., a grandchild inherited the write FD). Allow a brief flush
            // grace, then tear down the process group so we never hang.
            guard !teardownStarted, postExitTimer == nil else { return }
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + .milliseconds(AntigravityCLI.postExitDrainGraceMs))
            timer.setEventHandler { [weak self] in
                guard let self, !self.finished, !self.ioDone else { return }
                self.beginGroupTeardown()
            }
            postExitTimer = timer
            timer.resume()
        }

        private func handleIODone() {
            guard !finished else { return }
            ioDone = true
            postExitTimer?.cancel()
            postExitTimer = nil
            finalizeIfReady()
        }

        private func beginGroupTeardown() {
            guard !finished, !reaped, !teardownStarted else { return }
            teardownStarted = true
            postExitTimer?.cancel()
            postExitTimer = nil

            _ = Darwin.kill(-pid, SIGTERM)

            let killTimer = DispatchSource.makeTimerSource(queue: queue)
            killTimer.schedule(deadline: .now() + .milliseconds(AntigravityCLI.termToKillGraceMs))
            killTimer.setEventHandler { [weak self] in
                guard let self, !self.finished, !self.reaped else { return }
                self.sentSIGKILL = true
                _ = Darwin.kill(-self.pid, SIGKILL)

                let stopTimer = DispatchSource.makeTimerSource(queue: self.queue)
                stopTimer.schedule(deadline: .now() + .milliseconds(AntigravityCLI.killToReaderStopGraceMs))
                stopTimer.setEventHandler { [weak self] in
                    guard let self, !self.finished else { return }
                    self.pipeState.requestStopReading()
                }
                self.readerStopTimer = stopTimer
                stopTimer.resume()
            }
            killEscalationTimer = killTimer
            killTimer.resume()
        }

        private func finalizeIfReady() {
            guard !finished, !finalizing else { return }
            // Wait until both the main child has exited AND all pipes closed.
            guard childExited && ioDone else { return }

            finalizing = true
            overallTimer?.cancel(); overallTimer = nil
            postExitTimer?.cancel(); postExitTimer = nil

            if !teardownStarted {
                // Even on a normal exit where pipes already closed, a detached
                // grandchild that closed stdout/stderr and ignores SIGTERM may
                // still be alive in the process group. Escalate TERM -> KILL
                // while zombie `pid` still reserves the PGID, then reap.
                teardownStarted = true
                _ = Darwin.kill(-pid, SIGTERM)

                let killTimer = DispatchSource.makeTimerSource(queue: queue)
                killTimer.schedule(deadline: .now() + .milliseconds(AntigravityCLI.normalExitTermToKillGraceMs))
                killTimer.setEventHandler { [weak self] in
                    guard let self, !self.finished, !self.reaped else { return }
                    self.sentSIGKILL = true
                    _ = Darwin.kill(-self.pid, SIGKILL)
                    self.reapAndResume()
                }
                normalExitKillTimer = killTimer
                killTimer.resume()
                return
            }

            if !sentSIGKILL && !reaped {
                sentSIGKILL = true
                _ = Darwin.kill(-pid, SIGKILL)
            }
            reapAndResume()
        }

        private func reapAndResume() {
            guard !finished else { return }
            finished = true
            cancelAllTimers()

            var status: Int32 = 0
            if !reaped {
                while true {
                    let waited = waitpid(pid, &status, 0)
                    if waited == -1 && errno == EINTR { continue }
                    break
                }
                reaped = true
            }

            let exitCode: Int32
            if (status & 0x7f) == 0 {
                exitCode = (status >> 8) & 0xff
            } else {
                exitCode = -1
            }

            let output = pipeState.snapshot()
            if cancelled {
                continuation.resume(throwing: CancellationError())
            } else {
                continuation.resume(returning: RunResult(
                    exitCode: exitCode,
                    stdout: output.stdout,
                    stderr: output.stderr,
                    timedOut: timedOut,
                    stdoutOverflowed: output.overflowed))
            }
        }

        private func cancelAllTimers() {
            exitSource?.cancel(); exitSource = nil
            overallTimer?.cancel(); overallTimer = nil
            postExitTimer?.cancel(); postExitTimer = nil
            killEscalationTimer?.cancel(); killEscalationTimer = nil
            readerStopTimer?.cancel(); readerStopTimer = nil
            normalExitKillTimer?.cancel(); normalExitKillTimer = nil
        }
    }

    private static func spawnAndCollect(
        executablePath: String,
        arguments: [String],
        environment: [String: String],
        workingDirectory: String,
        timeoutSeconds: TimeInterval,
        spawnGate: AntigravitySpawnGate? = nil
    ) async throws -> RunResult {
        var stdoutFDs: [Int32] = [-1, -1]
        var stderrFDs: [Int32] = [-1, -1]
        guard pipe(&stdoutFDs) == 0 else {
            throw AntigravityProbeError.preSpawn(.transient("Failed to create pipe for Antigravity CLI."))
        }
        guard pipe(&stderrFDs) == 0 else {
            close(stdoutFDs[0]); close(stdoutFDs[1])
            throw AntigravityProbeError.preSpawn(.transient("Failed to create stderr pipe for Antigravity CLI."))
        }

        var pipesOwnedByCleanup = true
        defer {
            if pipesOwnedByCleanup {
                close(stdoutFDs[0]); close(stdoutFDs[1])
                close(stderrFDs[0]); close(stderrFDs[1])
            }
        }

        var actions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else {
            throw AntigravityProbeError.preSpawn(.transient("Failed to initialize process actions."))
        }
        defer { posix_spawn_file_actions_destroy(&actions) }

        guard posix_spawn_file_actions_addchdir(&actions, workingDirectory) == 0,
              posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0) == 0,
              posix_spawn_file_actions_adddup2(&actions, stdoutFDs[1], STDOUT_FILENO) == 0,
              posix_spawn_file_actions_adddup2(&actions, stderrFDs[1], STDERR_FILENO) == 0 else {
            throw AntigravityProbeError.preSpawn(.transient("Failed to configure Antigravity CLI descriptors."))
        }
        for fd in [stdoutFDs[0], stdoutFDs[1], stderrFDs[0], stderrFDs[1]] where fd > STDERR_FILENO {
            guard posix_spawn_file_actions_addclose(&actions, fd) == 0 else {
                throw AntigravityProbeError.preSpawn(.transient("Failed to configure Antigravity CLI descriptors."))
            }
        }

        var attr: posix_spawnattr_t?
        guard posix_spawnattr_init(&attr) == 0 else {
            throw AntigravityProbeError.preSpawn(.transient("Failed to initialize process attributes."))
        }
        defer { posix_spawnattr_destroy(&attr) }

        // Child leads its own process group (`pgid == pid`) and inherits no extra FDs.
        guard posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT)) == 0,
              posix_spawnattr_setpgroup(&attr, 0) == 0 else {
            throw AntigravityProbeError.preSpawn(.transient("Failed to configure Antigravity CLI process group."))
        }

        var cArgs: [UnsafeMutablePointer<CChar>?] = []
        var cEnv: [UnsafeMutablePointer<CChar>?] = []
        defer {
            for ptr in cArgs { free(ptr) }
            for ptr in cEnv { free(ptr) }
        }

        for arg in arguments {
            guard let dup = strdup(arg) else {
                throw AntigravityProbeError.preSpawn(.transient("Failed to allocate Antigravity CLI arguments."))
            }
            cArgs.append(dup)
        }
        cArgs.append(nil)

        for (key, value) in environment {
            guard let dup = strdup("\(key)=\(value)") else {
                throw AntigravityProbeError.preSpawn(.transient("Failed to allocate Antigravity CLI environment."))
            }
            cEnv.append(dup)
        }
        cEnv.append(nil)

        var pid: pid_t = 0
        let spawnStatus: Int32
        if let spawnGate {
            spawnStatus = try spawnGate.runSpawn {
                posix_spawn(&pid, executablePath, &actions, &attr, cArgs, cEnv)
            }
        } else {
            try Task.checkCancellation()
            spawnStatus = posix_spawn(&pid, executablePath, &actions, &attr, cArgs, cEnv)
        }
        guard spawnStatus == 0 else {
            let configErrnos: Set<Int32> = [
                ENOEXEC, ENOENT, EACCES, ENOTDIR, EISDIR, ELOOP, ENAMETOOLONG,
            ]
            if configErrnos.contains(spawnStatus) {
                throw AntigravityProbeError.preSpawn(.notConfigured(
                    "Antigravity CLI could not be executed (errno \(spawnStatus)) — check the path in Settings."))
            }
            throw AntigravityProbeError.preSpawn(
                .transient("Failed to launch Antigravity CLI (errno \(spawnStatus))."))
        }

        // Ownership of read ends now transfers to SubprocessLifecycle; close write ends immediately.
        pipesOwnedByCleanup = false
        close(stdoutFDs[1])
        close(stderrFDs[1])

        let childPID = pid
        let stdoutReadFD = stdoutFDs[0]
        let stderrReadFD = stderrFDs[0]
        let pipeState = PipeState()

        final class LifecycleBox: @unchecked Sendable {
            private let lock = NSLock()
            private var controller: SubprocessLifecycle?
            private var cancelledBeforeStart = false

            func attach(_ controller: SubprocessLifecycle) {
                lock.lock()
                self.controller = controller
                let earlyCancel = cancelledBeforeStart
                lock.unlock()
                if earlyCancel { controller.cancel() }
            }

            func cancel() {
                lock.lock()
                let current = controller
                if current == nil { cancelledBeforeStart = true }
                lock.unlock()
                current?.cancel()
            }
        }
        let box = LifecycleBox()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let controller = SubprocessLifecycle(
                    pid: childPID,
                    pipeState: pipeState,
                    timeoutSeconds: timeoutSeconds,
                    continuation: continuation)
                box.attach(controller)
                controller.start(stdoutFD: stdoutReadFD, stderrFD: stderrReadFD)
            }
        } onCancel: {
            box.cancel()
        }
    }

    private static func readBoundedPoll(fd: Int32,
                                        limit: Int,
                                        pipeState: PipeState,
                                        deadlineNs: UInt64) -> (Data, Bool) {
        var result = Data()
        var overflow = false
        var buffer = [UInt8](repeating: 0, count: 8192)

        while !pipeState.shouldStopReading {
            if DispatchTime.now().uptimeNanoseconds >= deadlineNs {
                break
            }

            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&pfd, 1, 50)
            if ready == 0 {
                continue
            }
            if ready < 0 {
                if errno == EINTR { continue }
                break
            }

            if (pfd.revents & Int16(POLLIN)) != 0 {
                let count = Darwin.read(fd, &buffer, buffer.count)
                if count > 0 {
                    if result.count < limit {
                        let remaining = limit - result.count
                        if count <= remaining {
                            result.append(buffer, count: count)
                        } else {
                            result.append(buffer, count: remaining)
                            overflow = true
                        }
                    } else {
                        overflow = true
                    }
                    continue
                } else if count == 0 {
                    break
                } else if errno == EINTR {
                    continue
                } else {
                    break
                }
            }

            if (pfd.revents & Int16(POLLHUP | POLLERR | POLLNVAL)) != 0 {
                break
            }
        }
        return (result, overflow)
    }
}
