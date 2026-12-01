// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md

import Foundation
import Testing

@testable import FanousCore

/// Every datagram recorded from real console software must keep parsing.
@Suite struct CaptureTests {
    static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "Fixtures/captures")

    static func files(_ protocolName: String) -> [URL] {
        let directory = root.appending(path: protocolName)
        let urls = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return urls.filter { $0.pathExtension == "bin" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    @Test func artnetCapturesParse() throws {
        let files = Self.files("artnet")
        #expect(!files.isEmpty, "no Art-Net captures found")
        for file in files {
            let bytes = Array(try Data(contentsOf: file))
            let packet = try ArtNet.parse(bytes)
            if case .dmx(let dmx) = packet {
                #expect(dmx.data.count >= 2 && dmx.data.count <= 512, Comment(rawValue: file.lastPathComponent))
                #expect(dmx.encoded().count == bytes.count || dmx.data.count % 2 == 1, Comment(rawValue: file.lastPathComponent))
            }
            if packet == nil { Issue.record("Art-Net opcode other than ArtPoll/ArtDmx in \(file.lastPathComponent)") }
        }
    }

    /// B426: packets of a master before the range block (main a7bbc384): they decode without a range, and encode again
    /// byte for byte.
    @Test func syncCapturesParse() throws {
        let files = Self.files("sync")
        #expect(!files.isEmpty, "no sync captures found")
        for file in files {
            let bytes = Array(try Data(contentsOf: file))
            let packet = try SyncPacket.decode(bytes)
            #expect(!packet.layers.isEmpty && packet.layers.allSatisfy { $0.range == nil }, Comment(rawValue: file.lastPathComponent))
            var encoded: [UInt8] = []
            packet.encode(into: &encoded)
            #expect(encoded == bytes, Comment(rawValue: "re-encoding \(file.lastPathComponent) is byte-identical"))
        }
    }

    @Test func sacnCapturesParse() throws {
        var merger = SACNUniverseMerger()
        let files = Self.files("sacn")
        #expect(!files.isEmpty, "no sACN captures found")
        for file in files {
            let bytes = Array(try Data(contentsOf: file))
            let packet = try SACN.parse(bytes)
            if case .data(let data) = packet {
                #expect(data.universe >= 1 && Int(data.universe) <= SACN.maxUniverse, Comment(rawValue: file.lastPathComponent))
                #expect(data.encoded() == bytes, Comment(rawValue: "re-encoding \(file.lastPathComponent) is byte-identical"))
                _ = merger.apply(data, at: 0)
            }
        }
    }
}
