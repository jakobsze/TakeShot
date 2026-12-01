import Foundation
import AVFoundation

/// Rebuilds a project whose recording never finished (the app quit or the Mac
/// lost power mid-take). Screen, camera and mic files are written in movie
/// fragments, so they are readable up to the last fragment; `RecordingSession`
/// keeps a draft project and events.json up to date while recording.
enum ProjectRecovery {
    static let draftFileName = "recording-draft.json"

    /// Folders that hold an unfinished take.
    static func candidates(in root: URL) -> [URL] {
        let fm = FileManager.default
        let folders = (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        return folders.filter {
            !fm.fileExists(atPath: $0.appendingPathComponent(Project.fileName).path)
                && fm.fileExists(atPath: $0.appendingPathComponent(draftFileName).path)
                && fm.fileExists(atPath: $0.appendingPathComponent("screen.mov").path)
        }
    }

    /// Writes project.json for an unfinished take. Returns false if the screen
    /// file has no readable video.
    @discardableResult
    static func recover(folder: URL) async -> Bool {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent(draftFileName)),
              var project = try? LenientJSON.decode(Project.self, from: data,
                                                    defaults: Project(duration: 0, displayFrameX: 0, displayFrameY: 0, displayFrameWidth: 1, displayFrameHeight: 1))
        else { return false }
        let screen = AVURLAsset(url: folder.appendingPathComponent("screen.mov"))
        guard let tracks = try? await screen.loadTracks(withMediaType: .video), !tracks.isEmpty,
              let duration = try? await CMTimeGetSeconds(screen.load(.duration)), duration > 0.2 else { return false }
        project.duration = duration
        project.name += " (recovered)"
        project.clips = [Clip(sourceStart: 0, sourceEnd: duration)]
        project.hasSystemAudio = ((try? await screen.loadTracks(withMediaType: .audio)) ?? []).isEmpty == false
        // Camera and mic offsets aren't known; they started within a moment of the screen.
        let webcam = folder.appendingPathComponent("webcam.mov")
        if let tracks = try? await AVURLAsset(url: webcam).loadTracks(withMediaType: .video), !tracks.isEmpty {
            project.webcamFileName = webcam.lastPathComponent
            project.hasCameraVideo = true
        }
        let mic = folder.appendingPathComponent("mic.m4a")
        if let tracks = try? await AVURLAsset(url: mic).loadTracks(withMediaType: .audio), !tracks.isEmpty {
            project.micFileName = mic.lastPathComponent
            project.hasMicrophone = true
        }
        guard (try? project.save(to: folder)) != nil else { return false }
        try? FileManager.default.removeItem(at: folder.appendingPathComponent(draftFileName))
        NSLog("ProjectRecovery: recovered \(folder.lastPathComponent), \(String(format: "%.1f", duration)) s")
        return true
    }
}
