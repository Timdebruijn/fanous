// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md

import Foundation
import Testing

@testable import FanousCore

@Suite struct AppPathsTests {
    @Test func fanousHomeMustBeAnAbsolutePath() {
        #expect(AppPaths.parseHome(nil) == (nil, nil))
        // set but empty (`FANOUS_HOME="$DIR"` with DIR unset) is refused like a relative path; only absent is no override
        #expect(AppPaths.parseHome("") == (nil, "FANOUS_HOME is set but empty"))
        let relative = AppPaths.parseHome("tmp/fanous")
        #expect(relative.url == nil)
        // a process that reads AppPaths stops on it with this text: it is refused, not ignored
        #expect(relative.problem == "FANOUS_HOME tmp/fanous is not an absolute path")
        #expect(AppPaths.parseHome("/tmp/x/../fanous/").url?.path == "/tmp/fanous")
    }

    /// The first path read ends a process whose FANOUS_HOME cannot be used, before it names any home (the old `home`
    /// fell back to the user's). In a child process, which sets the value before its first read.
    @Test func anUnusableFanousHomeEndsTheProcessAtTheFirstPathRead() async throws {
        let relative = try #require(
            await #expect(processExitsWith: .exitCode(64), observing: [\.standardErrorContent]) {
                setenv("FANOUS_HOME", "relative/dir", 1)
                _ = AppPaths.applicationSupport
            })
        #expect(String(decoding: relative.standardErrorContent, as: UTF8.self).hasPrefix("FANOUS_HOME relative/dir is not an absolute path; "))
        #expect(String(decoding: relative.standardErrorContent, as: UTF8.self).hasSuffix(" stopped before touching any home\n"))
        let empty = try #require(
            await #expect(processExitsWith: .exitCode(64), observing: [\.standardErrorContent]) {
                setenv("FANOUS_HOME", "", 1)
                _ = AppPaths.tlsKeychainTag
            })
        #expect(String(decoding: empty.standardErrorContent, as: UTF8.self).hasPrefix("FANOUS_HOME is set but empty; "))
    }

    @Test func tlsKeychainTagIsTheProductionOneOnlyWithoutOverride() {
        #expect(AppPaths.tlsKeychainTag(home: nil) == "org.fanous.tls")
        let a = AppPaths.tlsKeychainTag(home: URL(fileURLWithPath: "/tmp/fanous-e2e-a"))
        let b = AppPaths.tlsKeychainTag(home: URL(fileURLWithPath: "/tmp/fanous-e2e-b"))
        #expect(a != "org.fanous.tls")
        #expect(a != b)
        #expect(a == AppPaths.tlsKeychainTag(home: URL(fileURLWithPath: "/tmp/fanous-e2e-a")))
    }

    /// The shell opens the UI with its token once the engine has written the file, and without it before.
    @Test func shellPageCarriesTheTokenOnceTheFileExists() throws {
        let base = try #require(URL(string: "https://127.0.0.1:8443/"))
        let file = FileManager.default.temporaryDirectory.appending(path: "fanous-shell-token-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file) }
        #expect(AppPaths.shellPageURL(base, tokenFile: file) == base)
        try Data("0123abcd\n".utf8).write(to: file)
        #expect(AppPaths.shellPageURL(base, tokenFile: file).absoluteString == "https://127.0.0.1:8443/?token=0123abcd")
    }
}
