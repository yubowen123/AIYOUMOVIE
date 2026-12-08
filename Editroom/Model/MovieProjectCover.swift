import AVFoundation
import ImageIO
import UniformTypeIdentifiers

/// Keeps project cards independent of a live editor or its video pipeline.
enum MovieProjectCover {
    private static let maximumDimension = 960

    static func image(for entry: MovieProjectEntry) async -> CGImage? {
        let work = Task<CGImage?, Never>.detached(priority: .utility) {
            if let custom = entry.customCover, let image = Self.thumbnail(at: custom) { return image }
            guard entry.isAvailable, !Task.isCancelled,
                  let data = try? Data(contentsOf: entry.url, options: .mappedIfSafe),
                  var project = try? JSONDecoder().decode(SavedDocument.self, from: data).project else { return nil }
            project.resolveMovedMedia(projectDir: entry.url.deletingLastPathComponent())
            for asset in project.assets where asset.kind == .video {
                if Task.isCancelled { return nil }
                let source = URL(fileURLWithPath: asset.path)
                var candidates = [asset.url, source]
                if let moved = Bookmark.resolve(asset.bookmark) { candidates.append(URL(fileURLWithPath: moved)) }
                var seen = Set<URL>()
                let files = candidates.filter { file in
                    seen.insert(file).inserted &&
                    (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
                }
                for file in files {
                    if let image = await Self.firstFrame(of: file) { return image }
                }
                for file in files where !Task.isCancelled {
                    if let image = Self.firstFrameUsingFFmpeg(of: file) { return image }
                }
            }
            return nil
        }
        return await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
    }

    static func normalizedJPEG(at url: URL) async -> Data? {
        await Task<Data?, Never>.detached(priority: .utility) {
            guard let image = Self.thumbnail(at: url),
                  let data = CFDataCreateMutable(nil, 0),
                  let encoder = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)
            else { return nil }
            CGImageDestinationAddImage(encoder, image, [kCGImageDestinationLossyCompressionQuality: 0.87] as CFDictionary)
            return CGImageDestinationFinalize(encoder) ? data as Data : nil
        }.value
    }

    private static func thumbnail(at url: URL) -> CGImage? {
        guard url.isFileURL, let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let type = CGImageSourceGetType(source), UTType(type as String)?.conforms(to: .image) == true
        else { return nil }
        let options = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maximumDimension
        ] as CFDictionary
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options)
    }

    private static func firstFrame(of url: URL) async -> CGImage? {
        let asset = AVURLAsset(url: url)
        guard !Task.isCancelled, let track = try? await asset.loadTracks(withMediaType: .video).first,
              let range = try? await track.load(.timeRange) else { return nil }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maximumDimension, height: maximumDimension)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .positiveInfinity
        let start = range.start.isNumeric ? CMTimeMaximum(.zero, range.start) : .zero
        return try? await generator.image(at: start).image
    }

    private static func firstFrameUsingFFmpeg(of url: URL) -> CGImage? {
        guard let binary = FFmpeg.binary else { return nil }
        let output = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        defer { try? FileManager.default.removeItem(at: output) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = ["-nostdin", "-v", "error", "-protocol_whitelist", "file", "-i", url.path,
                             "-map", "0:V:0", "-frames:v", "1",
                             "-vf", "scale=\(maximumDimension):\(maximumDimension):force_original_aspect_ratio=decrease",
                             "-update", "1", output.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        process.waitUntilExit()
        return process.terminationStatus == 0 ? thumbnail(at: output) : nil
    }
}
