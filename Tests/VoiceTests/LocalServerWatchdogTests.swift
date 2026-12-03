import Darwin
import Foundation
import XCTest
@testable import Voice

final class LocalServerWatchdogTests: XCTestCase {
    func testClosingLifelineStopsWrapperAndServer() throws {
        let lifeline = Pipe()
        let started = Pipe()
        let wrapper = WhisperNowTunedPolisher.watchedServer(
            binary: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", #"echo $$; exec /bin/sleep 120"#],
            log: started.fileHandleForWriting,
            lifeline: lifeline.fileHandleForReading
        )
        let exited = expectation(description: "server wrapper exited")
        wrapper.terminationHandler = { _ in exited.fulfill() }
        try wrapper.run()
        defer { if wrapper.isRunning { wrapper.terminate() } }
        try started.fileHandleForWriting.close()

        var descriptor = pollfd(fd: started.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
        XCTAssertEqual(poll(&descriptor, 1, 2000), 1)
        guard (descriptor.revents & Int16(POLLIN)) != 0 else { return }
        let output = String(decoding: started.fileHandleForReading.availableData, as: UTF8.self)
        let child = try XCTUnwrap(pid_t(output.trimmingCharacters(in: .whitespacesAndNewlines)))
        XCTAssertEqual(kill(child, 0), 0)

        try lifeline.fileHandleForWriting.close()
        wait(for: [exited], timeout: 4)
        XCTAssertEqual(kill(child, 0), -1)
        XCTAssertEqual(errno, ESRCH)
    }
}
