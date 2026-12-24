import AVFoundation
import Foundation
import Testing
@testable import Curium

/// Checks configuration only: nothing is written or encoded.
struct CuriumRemuxConfigurationTests {
    @Test("Remuxers leave faststart off, so finished video is not rewritten on flash")
    func remuxersLeaveFaststartOff() throws {
        let output = FileManager.default.temporaryDirectory.appending(path: "curium-config-\(UUID().uuidString).mp4")
        let writer = try CuriumNativeMP4Remuxer.makeWriter(outputURL: output)
        #expect(!writer.shouldOptimizeForNetworkUse)

        let exporter = try #require(CuriumMediaMuxActor.makePassthroughExporter(for: AVMutableComposition()))
        #expect(!exporter.shouldOptimizeForNetworkUse)
    }
}
