//
//  AppBootManager.swift
//  SideStore
//
//  Created by Magesh K on 9/7/26.
//  Copyright © 2026 SideStore. All rights reserved.
//

import Foundation
import UIKit
import Minimuxer
import MinimuxerCommon
import Network

public final class AppBootManager {
    public static let shared = AppBootManager()
    
    private let lock = NSLock()
    
    private var cachedNeedsPairingPrompt = false
    public var needsPairingPrompt: Bool {
        get { lock.withLock { cachedNeedsPairingPrompt } }
        set { lock.withLock { cachedNeedsPairingPrompt = newValue } }
    }
    
    private var cachedNeedsSideJITPrompt = false
    public var needsSideJITPrompt: Bool {
        get { lock.withLock { cachedNeedsSideJITPrompt } }
        set { lock.withLock { cachedNeedsSideJITPrompt = newValue } }
    }
    
    private init() {}
    

    public nonisolated func startMinimuxer(pairingFile: String) async throws {
        debugLog("[AppBootManager] startMinimuxer() entered")
        defer { debugLog("[AppBootManager] startMinimuxer() exited") }
        
        if UserDefaults.standard.enableEMPforWireguard {
            debugLog("[AppBootManager] Starting EMProxy before minimuxer...")
            try await startEMProxy()
        }

        let preferred = PairingFileManager.shared.preferredProtocol
        try await minimuxerStart(pairingFile, preferred: preferred)
        
        // Validate the pairing by trying to fetch the UDID
        do {
            debugLog("[AppBootManager] startMinimuxer(): Minimuxer fetchUDID() based connection starting...")
            let deviceUDID = try await fetchUDID(forceLive: true)
            debugLog("[AppBootManager] startMinimuxer(): Minimuxer fetchUDID() based connection test SUCCEEDED. UDID: \(deviceUDID)")
            self.needsPairingPrompt = false
        } catch {
            if preferred == nil, await self.retryWithAlternateProtocol(pairingFile: pairingFile, after: error) {
                self.needsPairingPrompt = false
                return
            }
            if case MinimuxerError.invalidPairing = error {
                debugLog("[AppBootManager] startMinimuxer(): Minimuxer fetchUDID() based connection test FAILED. \(error)")
                self.needsPairingPrompt = true
                throw error
            } else {
                debugLog("[AppBootManager] startMinimuxer(): Minimuxer fetchUDID() based connection test FAILED but PAIRING FILE IS VALID. \(error)")
            }
        }
    }
    
    /// fucksubs: iloader (iOS 17.4+) writes one pairing file holding BOTH lockdown and RPPairing keys.
    /// When the connection test fails with the protocol we picked (e.g. "Lockdown session failed:
    /// broken pipe"), try the other protocol from the same file and keep it if it works.
    /// Skipped for plain network/VPN-missing errors, which no protocol switch can fix.
    /// `.invalidVPN` is NOT skipped: lockdown's "Lockdown session failed: broken pipe" on
    /// iOS 27 over LocalDevVPN is reported as `.invalidVPN`, and that is exactly the case
    /// where RPPairing is the way out.
    /// Needs proper testing on iOS 17.4+ and iOS 26.
    private nonisolated func retryWithAlternateProtocol(pairingFile: String, after error: Error) async -> Bool {
        if let minimuxerError = error as? MinimuxerError {
            switch minimuxerError {
            case .noConnection, .noVPN, .notStarted, .pairingNotLoaded,
                 .connectionModeNotConfigured, .restartAlreadyInProgressError:
                return false
            default:
                break
            }
        }

        guard let current = (try? PairingFileManager.shared.parse(content: pairingFile))?.mode,
              current != .unknown else {
            return false
        }
        let alternate: PairingProtocol = current == .rppairing ? .lockdown : .rppairing
        guard (try? PairingFileManager.shared.parse(content: pairingFile, preferred: alternate)) != nil else {
            return false
        }

        debugLog("[AppBootManager] .\(current.rawValue) connection test failed (\(error)); retrying with .\(alternate.rawValue)")
        do {
            try await minimuxerStop()
            try await minimuxerStart(pairingFile, preferred: alternate)
            let deviceUDID = try await fetchUDID(forceLive: true)
            PairingFileManager.shared.persistedActiveProtocol = alternate
            debugLog("[AppBootManager] .\(alternate.rawValue) connection test SUCCEEDED. UDID: \(deviceUDID)")
            return true
        } catch {
            debugLog("[AppBootManager] .\(alternate.rawValue) connection test also failed: \(error); restoring .\(current.rawValue)")
            try? await minimuxerStop()
            try? await minimuxerStart(pairingFile, preferred: current)
            return false
        }
    }

    @MainActor
    public func promptForPairing(on vc: UIViewController) async {
        var isRetry = false
        while true {
            guard let selectedURL = await withCheckedContinuation({ (continuation: CheckedContinuation<URL?, Never>) in
                PairingViewController.shared.presentPairingFileAlert(on: vc, isRetry: isRetry) { selectedURL in
                    debugLog("[AppBootManager] promptForPairing: alert completed with selectedURL: \(selectedURL?.path ?? "nil")")
                    continuation.resume(returning: selectedURL)
                }
            }) else {
                debugLog("[AppBootManager] promptForPairing: user skipped or cancelled pairing prompt")
                break
            }
            
            debugLog("[AppBootManager] promptForPairing: fetching pairing file at selectedURL: \(selectedURL.path)")
            guard let pairingString = PairingFileManager.shared.fetchPairingFile() else {
                debugLog("[AppBootManager] promptForPairing: failed to read saved pairing file from disk")
                isRetry = true
                continue
            }
            
            do {
                try await self.startMinimuxer(pairingFile: pairingString)
                self.needsPairingPrompt = false
                break
            } catch {
                debugLog("[AppBootManager] startMinimuxer failed with pairing file: \(error)")
                let didSwitch = await PairingViewController.shared.handlePotentialProtocolMismatch(
                    on: vc,
                    pairingContent: pairingString
                )
                if didSwitch {
                    do {
                        try await self.startMinimuxer(pairingFile: pairingString)
                        self.needsPairingPrompt = false
                        break
                    } catch {
                        debugLog("[AppBootManager] startMinimuxer retry after protocol switch failed: \(error)")
                    }
                }
                isRetry = true
            }
        }
    }
    
    public nonisolated func performBootSequence() async {
        debugLog("[AppBootManager] performBootSequence() entered")
        defer { debugLog("[AppBootManager] performBootSequence() exited") }
        
        async let jitCheck: Void = {
            debugLog("[AppBootManager] performBootSequence(): JIT check starting")
            defer { debugLog("[AppBootManager] performBootSequence(): JIT check completed") }
            if #available(iOS 17, *), !UserDefaults.standard.isSideJITServerEnabled {
                do {
                    try await SideJITManager.shared.isSideJITServerDetected()
                    self.needsSideJITPrompt = true
                } catch {
                    debugLog("[AppBootManager] Cannot find sideJITServer")
                }
            }
            
            if #available(iOS 17, *), UserDefaults.standard.isSideJITServerEnabled {
                await SideJITManager.shared.askForNetwork()
                debugLog("[AppBootManager] SideJITServer Enabled")
            }
        }()
        
        async let minimuxerCheck: Void = {
            debugLog("[AppBootManager] performBootSequence(): Minimuxer check starting")
            defer { debugLog("[AppBootManager] performBootSequence(): Minimuxer check completed") }
            PairingFileManager.shared.adoptPlacedPairingFileIfNeeded()
            guard let pf = PairingFileManager.shared.fetchPairingFile() else {
                #if !targetEnvironment(simulator)
                self.needsPairingPrompt = true
                #endif
                return
            }

            do {
                try await self.startMinimuxer(pairingFile: pf)
            } catch {
                debugLog("[AppBootManager] Failed to start minimuxer: \(error)")
            }
        }()
        
        _ = await (jitCheck, minimuxerCheck)
        FucksubsDiagnostics.report("boot", delay: 20)
    }
}

// MARK: - fucksubs remote diagnostics

/// fucksubs: sends a redacted diagnostics report (connection state + tail of the console log)
/// to fuck-subs.com so device-connection problems can be debugged without the phone in hand.
/// Uses the site's existing /api/player/logs endpoint. E-mail addresses, long tokens and lines
/// mentioning passwords are stripped before upload. Needs proper testing.
actor FucksubsDiagnostics {
    static let shared = FucksubsDiagnostics()

    private static let endpoint = URL(string: "https://fuck-subs.com/api/player/logs")!
    private static let deviceIdKey = "fucksubs.diagnostics.deviceId"
    private static let minIntervalPerReason: TimeInterval = 60
    private static let maxLogLines = 370          // server accepts 400 entries per report
    private static let maxLineLength = 1000
    private static let tailBytes: UInt64 = 512 * 1024

    private var lastUploadByReason: [String: Date] = [:]

    /// Fire-and-forget. `reason` is a short tag ("boot", "error", "background").
    static func report(_ reason: String, detail: String? = nil, delay: TimeInterval = 0) {
        Task.detached(priority: .utility) {
            if delay > 0 {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
            await shared.upload(reason: reason, detail: detail)
        }
    }

    private func upload(reason: String, detail: String?) async {
        let now = Date()
        if let last = lastUploadByReason[reason], now.timeIntervalSince(last) < Self.minIntervalPerReason {
            return
        }
        lastUploadByReason[reason] = now

        var entries: [[String: String]] = await Self.stateLines(reason: reason, detail: detail).map {
            ["level": "info", "msg": $0]
        }
        entries += Self.consoleLogTail().map { line in
            ["level": line.contains("[V]") ? "debug" : "info", "msg": line]
        }

        let info = Bundle.main.infoDictionary
        let version = (info?["CFBundleShortVersionString"] as? String) ?? "?"
        let build = (info?["CFBundleVersion"] as? String) ?? "?"
        let body: [String: Any] = [
            "kind": "manual",
            "deviceId": Self.deviceId(),
            "appVersion": String("\(version)-\(build)".prefix(32)),
            "platform": "ios-fucksubsstore",
            "createdAt": ISO8601DateFormatter().string(from: now),
            "ua": "\(ProcessInfo.processInfo.operatingSystemVersionString) \(Self.machineModel())",
            "error": ["message": Self.redact(detail.map { "\(reason): \($0)" } ?? reason)],
            "logs": entries
        ]

        guard let data = try? JSONSerialization.data(withJSONObject: body) else { return }
        var request = URLRequest(url: Self.endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = data

        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            debugLog("[FucksubsDiagnostics] uploaded '\(reason)' report (\(entries.count) lines) -> HTTP \(status)")
        } catch {
            debugLog("[FucksubsDiagnostics] upload of '\(reason)' report failed: \(error.localizedDescription)")
        }
    }

    private static func stateLines(reason: String, detail: String?) async -> [String] {
        let ud = UserDefaults.standard
        let pfm = PairingFileManager.shared
        let connectionMode = await getDeviceConnectionMode()
        let readiness = await isMinimuxerReady()
        var lines: [String] = [
            "=== fucksubs diagnostics: \(reason) ===",
            "os: \(ProcessInfo.processInfo.operatingSystemVersionString) model: \(machineModel())",
            "app: \(Bundle.Info.activeBundleVersion)",
            "pairing: preferred=\(pfm.preferredProtocol?.rawValue ?? "nil") persisted=\(pfm.persistedActiveProtocol?.rawValue ?? "nil") lockdownFile=\(pfm.hasPairingFile(for: .lockdown)) rpFile=\(pfm.hasPairingFile(for: .rppairing))",
            "rpPort: cache=\(remotePairingPortCache) lastDiscovered=\(ud.lastDiscoveredRemotePairingPort) override=\(ud.remotePairingPortOverride) autoRetry=\(ud.isAutoRetryRemotePairingPortEnabled)",
            "connectionMode: \(connectionMode)",
        ]
        switch readiness {
        case .success:
            lines.append("minimuxerReady: OK")
        case .failure(let error):
            lines.append("minimuxerReady: FAILED \(error)")
        }
        // What port does the device advertise for RemotePairing right now?
        let rpType = AppConstants.Minimuxer.remotePairingDaemonServiceType
        if let found = await BonjourDiscoveryManager.resolveFirstService(
            ofType: rpType,
            timeout: 3,
            isPreferredCandidate: { res in res.interfaces.contains { $0.name.hasPrefix("lo") } }
        ) {
            lines.append("bonjour \(rpType): \(found.host):\(found.port)")
        } else {
            lines.append("bonjour \(rpType): nothing found within 3s")
        }
        if let detail {
            lines.append("detail: \(detail)")
        }
        lines.append("=== console log tail ===")
        return lines.map(redact)
    }

    /// Last lines of the newest console log in Documents/ConsoleLogs.
    private static func consoleLogTail() -> [String] {
        let dir = FileManager.default.documentsDirectory.appendingPathComponent("ConsoleLogs", isDirectory: true)
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles]
        ) else {
            return ["<no console log directory>"]
        }
        let newest = files
            .filter { $0.pathExtension == "log" }
            .max { a, b in
                let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return da < db
            }
        guard let url = newest, let handle = try? FileHandle(forReadingFrom: url) else {
            return ["<no console log file>"]
        }
        defer { try? handle.close() }

        let size = handle.seekToEndOfFile()
        handle.seek(toFileOffset: size > tailBytes ? size - tailBytes : 0)
        let data = handle.readDataToEndOfFile()
        let text = String(decoding: data, as: UTF8.self)

        return text
            .split(whereSeparator: \.isNewline)
            .suffix(maxLogLines)
            .map { redact(String($0.prefix(maxLineLength))) }
    }

    private static let emailRegex = try? NSRegularExpression(
        pattern: "[A-Z0-9._%+-]+@[A-Z0-9.-]+\\.[A-Z]{2,}", options: [.caseInsensitive])
    private static let tokenRegex = try? NSRegularExpression(
        pattern: "[A-Za-z0-9+=_]{32,}", options: [])

    static func redact(_ line: String) -> String {
        if line.range(of: "password", options: .caseInsensitive) != nil {
            return "<line redacted: mentions password>"
        }
        var out = line
        for (regex, replacement) in [(emailRegex, "<email>"), (tokenRegex, "<token>")] {
            guard let regex else { continue }
            let range = NSRange(out.startIndex..., in: out)
            out = regex.stringByReplacingMatches(in: out, options: [], range: range, withTemplate: replacement)
        }
        return out
    }

    private static func deviceId() -> String {
        if let id = UserDefaults.standard.string(forKey: deviceIdKey), !id.isEmpty {
            return id
        }
        let id = UUID().uuidString
        UserDefaults.standard.set(id, forKey: deviceIdKey)
        return id
    }

    private static func machineModel() -> String {
        var systemInfo = utsname()
        uname(&systemInfo)
        return withUnsafeBytes(of: &systemInfo.machine) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
    }
}
