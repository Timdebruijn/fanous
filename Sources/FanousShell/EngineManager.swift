// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md

import AppKit
import FanousCore
import Security
import ServiceManagement

/// Bundled: the engine is a LaunchAgent registered through SMAppService.
/// Development (`swift run FanousShell`), or `Fanous.app --engine child`:
/// the engine runs as a child process and nothing is installed.
@MainActor
final class EngineManager {
    static let agentPlist = "org.fanous.engine.plist"
    private var child: Process?

    var usesAgent: Bool {
        let arguments = CommandLine.arguments
        if let index = arguments.firstIndex(of: "--engine"), arguments.indices.contains(index + 1) {
            return arguments[index + 1] != "child"
        }
        return FileManager.default.fileExists(
            atPath: Bundle.main.bundleURL.appending(path: "Contents/Library/LaunchAgents/\(Self.agentPlist)").path)
    }

    func start() {
        if usesAgent { startAgent(explicit: false) } else { startChild() }
    }

    /// One line for the Engine menu: service state plus whether the engine answers on 8443, and when it does not, whether
    /// its process lives (B183).
    func statusLine(completion: @escaping @MainActor (String) -> Void) {
        let service: String
        if usesAgent {
            switch SMAppService.agent(plistName: Self.agentPlist).status {
            case .enabled: service = "service installed"
            case .requiresApproval: service = "service needs approval in Login Items"
            case .notRegistered: service = "service not installed"
            case .notFound: service = "service plist missing"
            @unknown default: service = "service state unknown"
            }
        } else {
            service = child?.isRunning == true ? "child process" : "no child process"
        }
        let agent = usesAgent
        let task = Self.probeSession.dataTask(with: Self.healthz) { data, _, _ in
            let version = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }?["version"] as? String
            let engine = version == nil && agent ? EngineJob.statusText(version: nil, job: Self.job(), lock: Self.engineLock())
                : version.map { "Engine \($0) running" } ?? "Engine not running"
            DispatchQueue.main.async { MainActor.assumeIsolated { completion("\(engine) · \(service)") } }
        }
        task.resume()
    }

    /// Start: register the service when needed and kick it; in development start the child.
    func startEngine() {
        if usesAgent {
            startAgent(explicit: true)
            run("/bin/launchctl", ["kickstart", "gui/\(getuid())/org.fanous.engine"])
        } else if child?.isRunning != true {
            startChild()
        }
    }

    /// Stop: a KeepAlive agent only stays down when its registration goes; the next start registers it again.
    /// False (after an alert) when the service could not be removed.
    @discardableResult
    func stopEngine() -> Bool {
        if usesAgent {
            do { try SMAppService.agent(plistName: Self.agentPlist).unregister() } catch {
                alert("The engine service could not be removed.", "\(error)")
                return false
            }
        } else {
            stopIfChild()
        }
        return true
    }

    /// Tells the engine's stop that it is a restart: show mode and the switched display modes stay for the next start.
    /// The engine ignores a marker older than a minute.
    static func markRestartPending() {
        try? Data().write(to: AppPaths.restartPendingFile, options: .atomic)
    }

    func restart() {
        Self.markRestartPending()
        if usesAgent {
            run("/bin/launchctl", ["kickstart", "-k", "gui/\(getuid())/org.fanous.engine"])
        } else {
            stopIfChild()
            startChild()
        }
    }

    func stopIfChild() {
        child?.terminate()
        child = nil
    }

    /// `explicit`: Engine › Start Engine rather than the app's launch (`EngineJob.action`).
    private func startAgent(explicit: Bool) {
        let service = SMAppService.agent(plistName: Self.agentPlist)
        // an ad-hoc rebuild, or the first Developer ID build over an ad-hoc registration, leaves the agent pinned to the old
        // binary's cdhash (launchd: "needs LWCR update", EX_CONFIG; a team-identifier record does not pin, measured B50): register
        // it afresh once the unregistration has finished (it completes asynchronously, a register right after it is a no-op).
        // Only when the engine does not answer within 10 s and launchd shows no engine process (B282; an unknown job only on
        // Start Engine): re-registering restarts a running engine, which must never happen because the UI was opened
        // during a show, nor to an engine that is starting or runs without its UI (port 8443 held by another program,
        // B183) or hangs
        if service.status == .enabled {
            Self.engineAnswers(within: 10) { answers in
                guard !answers else { return }
                DispatchQueue.global(qos: .userInitiated).async {
                    let (job, lock) = (Self.job(), Self.engineLock())
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            switch EngineJob.action(answers: answers, job: job, explicitStart: explicit, lock: lock) {
                            case .none: break
                            case .registerAfresh:
                                SMAppService.agent(plistName: Self.agentPlist).unregister { _ in
                                    DispatchQueue.main.async { MainActor.assumeIsolated { self.registerAgent() } }
                                }
                            case .tellRunning(let pid):
                                // ponytail: the sheet stays after the window loads late (a slow cold start); it has an OK button
                                self.alert(
                                    "The engine runs but does not answer",
                                    "The engine\(pid.map { " (pid \($0))" } ?? "") runs but does not answer on port 8443, so this window stays empty. Another program may hold the port, or the engine hangs: Engine › Open Logs says which. The app leaves the engine running; Engine › Restart Engine restarts it.")
                            case .tellUnknown:
                                self.alert(
                                    "Fanous cannot tell whether the engine runs",
                                    "It does not answer on port 8443. Engine › Open Logs shows what it did; Engine › Start Engine starts it afresh.")
                            }
                        }
                    }
                }
            }
            return
        }
        registerAgent()
    }

    /// The engine's launchd job (`launchctl print`, read only); off the main thread, it waits for the tool.
    nonisolated static func job() -> EngineJob {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = ["print", "gui/\(getuid())/org.fanous.engine"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return .unknown }
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return EngineJob(launchctlStatus: process.terminationStatus, output: String(decoding: output, as: UTF8.self))
    }

    /// The engine's single-instance lock (`fanousd/main.swift` holds it for the whole run), probed off the main thread.
    nonisolated static func engineLock() -> EngineLock { EngineLock.probe(AppPaths.applicationSupport.appending(path: "engine.lock")) }

    /// One session for all probes: a session per request is never invalidated and leaks.
    private static let probeSession = URLSession(configuration: .ephemeral, delegate: TrustAnyLocalhost.shared, delegateQueue: nil)
    private static let healthz = {
        var request = URLRequest(url: URL(string: "https://127.0.0.1:8443/healthz")!)
        request.timeoutInterval = 1
        return request
    }()

    /// Polls /healthz once a second for up to `seconds` (a freshly started agent needs a moment); answers as soon as
    /// the last attempt finishes.
    static func engineAnswers(within seconds: Int, then: @escaping @MainActor (Bool) -> Void) {
        probeSession.dataTask(with: healthz) { data, response, _ in
            let ok = (response as? HTTPURLResponse)?.statusCode == 200 && data != nil
            DispatchQueue.main.asyncAfter(deadline: .now() + (ok || seconds <= 1 ? 0 : 1)) {
                MainActor.assumeIsolated {
                    if ok || seconds <= 1 { then(ok) } else { engineAnswers(within: seconds - 1, then: then) }
                }
            }
        }.resume()
    }

    private func registerAgent() {
        let service = SMAppService.agent(plistName: Self.agentPlist)
        if service.status == .notRegistered || service.status == .notFound {
            do {
                try service.register()
            } catch {
                alert("The engine could not be registered as a background service.", "\(error)")
                return
            }
        }
        if service.status == .requiresApproval {
            let alert = NSAlert()
            alert.messageText = "Allow Fanous to run its engine in the background"
            alert.informativeText =
                "macOS needs your approval once. Open System Settings › General › Login Items & Extensions and allow Fanous."
            alert.addButton(withTitle: "Open System Settings")
            alert.addButton(withTitle: "Later")
            present(alert) { if $0 == .alertFirstButtonReturn { SMAppService.openSystemSettingsLoginItems() } }
        }
    }

    private func startChild() {
        // bundled: the engine helper app; `swift run`: next to the shell
        let helper = Bundle.main.bundleURL.appending(path: "Contents/Helpers/FanousEngine.app/Contents/MacOS/fanousd")
        let executable = FileManager.default.isExecutableFile(atPath: helper.path) ? helper : Bundle.main.executableURL!.deletingLastPathComponent().appending(path: "fanousd")
        guard FileManager.default.isExecutableFile(atPath: executable.path) else {
            NSLog("fanousd not found next to the shell (%@); start it by hand", executable.path)
            return
        }
        let process = Process()
        process.executableURL = executable
        process.arguments = ["--foreground"]
        process.standardOutput = FileHandle.standardOutput
        process.standardError = FileHandle.standardError
        do {
            try process.run()
            child = process
        } catch {
            alert("The engine could not be started.", "\(error)")
        }
    }

    private func run(_ tool: String, _ arguments: [String]) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        try? process.run()
    }

    /// The engine's certificate is self-signed; the shell pins its fingerprint in the web view, this status probe only reads the version.
    final class TrustAnyLocalhost: NSObject, URLSessionDelegate {
        static let shared = TrustAnyLocalhost()
        func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge, completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
            guard challenge.protectionSpace.host == "127.0.0.1", let trust = challenge.protectionSpace.serverTrust else { return completionHandler(.performDefaultHandling, nil) }
            completionHandler(.useCredential, URLCredential(trust: trust))
        }
    }

    private func alert(_ message: String, _ detail: String) {
        let alert = NSAlert()
        alert.messageText = message
        alert.informativeText = detail
        present(alert) { _ in }
    }

    /// A sheet on the main window, never an app-modal dialog: a dialog that ends up behind another window or on another
    /// display blocks the app while the user sees nothing (seen 2026-10-26).
    func present(_ alert: NSAlert, then: @escaping @MainActor (NSApplication.ModalResponse) -> Void) {
        if let window = NSApp.mainWindow ?? NSApp.windows.first(where: { $0.isVisible && $0.canBecomeMain }) {
            NSApp.activate()
            alert.beginSheetModal(for: window) { response in MainActor.assumeIsolated { then(response) } }
        } else {
            NSApp.activate()
            then(alert.runModal())
        }
    }
}
