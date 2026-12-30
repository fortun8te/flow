import SwiftUI
import AppKit

extension Notification.Name {
    static let voiceMeetingScreenshotFinished = Notification.Name("voice.meetingScreenshotFinished")
}

/// Local screenshot list and the explicit capture action for one meeting.
struct MeetingScreenshotGallery: View {
    let meetingID: UUID
    @Bindable var recordingState: RecordingState

    @State private var screenshots: [MeetingScreenshot] = []
    @State private var saving = false
    @State private var errorMessage: String?

    private let store = MeetingScreenshotStore()

    private var isActiveMeeting: Bool {
        recordingState.isCapturingMeeting && recordingState.activeMeetingId == meetingID
    }

    var body: some View {
        Group {
            if !screenshots.isEmpty || isActiveMeeting {
                VStack(alignment: .leading, spacing: Sp.xs) {
                    HStack(spacing: Sp.sm) {
                        Text("Screenshots · \(screenshots.count)")
                            .font(.bodySmall.weight(.medium))
                            .foregroundStyle(.secondary)
                        Spacer()
                        if isActiveMeeting {
                            Button(action: addScreenshot) {
                                Label(saving ? "Saving…" : "Add screenshot", systemImage: "camera")
                                    .font(.bodySmall)
                            }
                            .disabled(saving)
                        }
                    }

                    if let errorMessage {
                        Text(errorMessage)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }

                    if !screenshots.isEmpty {
                        LazyVGrid(
                            columns: [GridItem(.adaptive(minimum: 140), spacing: Sp.xs)],
                            spacing: Sp.xs
                        ) {
                            ForEach(screenshots) { screenshot in
                                Button(action: { _ = NSWorkspace.shared.open(screenshot.url) }) {
                                    VStack(spacing: Sp.xxs) {
                                        if let image = NSImage(contentsOf: screenshot.url) {
                                            Image(nsImage: image)
                                                .resizable()
                                                .scaledToFill()
                                                .frame(height: 100)
                                                .clipped()
                                                .cornerRadius(6)
                                        } else {
                                            Image(systemName: "photo")
                                                .font(.title2)
                                                .frame(height: 100)
                                                .foregroundStyle(.secondary)
                                        }
                                        Text(screenshot.timestampLabel)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Open screenshot at \(screenshot.timestampLabel)")
                            }
                        }
                    }
                }
            }
        }
        .onAppear(perform: reload)
        .onReceive(NotificationCenter.default.publisher(for: .voiceMeetingScreenshotFinished)) { note in
            guard note.userInfo?["meetingId"] as? String == meetingID.uuidString else { return }
            reload()
        }
    }

    private func reload() {
        screenshots = store.screenshots(for: meetingID)
    }

    private func addScreenshot() {
        guard isActiveMeeting, !saving else { return }
        saving = true
        errorMessage = nil
        Task { @MainActor in
            defer { saving = false }
            do {
                let data = try await MeetingScreenshotCapture.capturePNG()
                // The meeting may have been stopped or discarded while the
                // screen capture was in flight. Never attach it to another session.
                guard recordingState.isCapturingMeeting,
                      recordingState.activeMeetingId == meetingID else { return }
                _ = try store.save(
                    data: data,
                    meetingID: meetingID,
                    elapsed: Double(recordingState.meetingDurationSeconds)
                )
                NotificationCenter.default.post(
                    name: .voiceMeetingScreenshotFinished,
                    object: nil,
                    userInfo: ["meetingId": meetingID.uuidString]
                )
                reload()
            } catch {
                guard recordingState.isCapturingMeeting,
                      recordingState.activeMeetingId == meetingID else { return }
                errorMessage = error.localizedDescription
            }
        }
    }
}
