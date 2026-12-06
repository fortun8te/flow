import Foundation
import AVFoundation
import Testing
@testable import Voice

@Suite("Audio writer belongs to one recording (sol/01 finding 1)")
struct AudioWriterOwnershipTests {
    @Test("A finishing session cannot close the writer a newer recording has taken")
    func oldSessionLeavesNewWriterOpen() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let capture = AudioCaptureService()
        let older = folder.appendingPathComponent("older.caf")
        let newer = folder.appendingPathComponent("newer.caf")

        try capture.startWritingToFile(url: older)
        try capture.startWritingToFile(url: newer)   // the new recording takes over

        #expect(capture.isWritingToFile(newer))
        #expect(!capture.isWritingToFile(older))
        // The old session finishes late and asks to close its own file. Nothing should happen.
        #expect(capture.stopWritingToFile(ifURL: older) == false)
        #expect(capture.isWritingToFile(newer))
        // Its own file is closed when asked for by name.
        #expect(capture.stopWritingToFile(ifURL: newer) == true)
        #expect(!capture.isWritingToFile(newer))
        capture.stopWritingToFile()
    }

    @Test("Late buffers and native-rate audio never enter the next dictation file")
    func lateBuffersCannotWriteToTheNewFile() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let capture = AudioCaptureService()
        let older = folder.appendingPathComponent("older.caf")
        let newer = folder.appendingPathComponent("newer.caf")
        try capture.startWritingToFile(url: older)
        let oldWriter = try #require(capture.currentAudioWriterID())
        try capture.startWritingToFile(url: newer)
        let newWriter = try #require(capture.currentAudioWriterID())
        let initialBytes = capture.audioFileBytesWritten

        func buffer(at rate: Double) throws -> AVAudioPCMBuffer {
            let format = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate,
                                                   channels: 1, interleaved: false))
            let pcm = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 160))
            pcm.frameLength = 160
            return pcm
        }

        let resampled = try buffer(at: 16_000)
        capture.writeCapturedBuffer(resampled, forWriter: oldWriter)
        capture.writeCapturedBuffer(try buffer(at: 48_000), forWriter: newWriter)
        #expect(capture.audioFileBytesWritten == initialBytes)
        capture.writeCapturedBuffer(resampled, forWriter: newWriter)
        #expect(capture.audioFileBytesWritten == initialBytes + 160 * 4)
        #expect(capture.stopWritingToFile(ifURL: newer))
    }
}
