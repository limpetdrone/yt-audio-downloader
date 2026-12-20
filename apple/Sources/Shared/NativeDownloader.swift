import Foundation
import AVFoundation
import YouTubeKit

public struct DownloadResult: Sendable {
    public let title: String
    public let fileName: String
    public let isVideo: Bool
    public let quality: String
}

public actor NativeDownloader {
    public init() {}

    public func download(
        urlString: String,
        type: DownloadType,
        destinationDirectory: URL,
        onProgress: @escaping @Sendable (Double, String) -> Void
    ) async throws -> DownloadResult {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed) else {
            throw NSError(domain: "NativeDownloader", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid YouTube URL."])
        }

        onProgress(0.05, "Contacting YouTube...")
        let yt = YouTube(url: url)

        onProgress(0.10, "Fetching video metadata...")
        let metadata = try await yt.metadata
        let rawTitle = metadata?.title ?? "YouTube Media"
        let safeTitle = rawTitle
            .components(separatedBy: CharacterSet(charactersIn: "/\\?%*|\"<>:"))
            .joined(separator: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let finalTitle = safeTitle.isEmpty ? "Media" : safeTitle

        onProgress(0.15, "Finding optimal stream...")
        let streams = try await yt.streams
        let isVideo = (type == .video)

        if !isVideo {
            // Audio Only Download
            let audioOnly = streams.filterAudioOnly()
            let m4aAudio = audioOnly.filter { $0.fileExtension == .m4a || $0.isNativelyPlayable }
            guard let targetStream = m4aAudio.highestAudioBitrateStream() ?? audioOnly.highestAudioBitrateStream() else {
                throw NSError(domain: "NativeDownloader", code: 3, userInfo: [NSLocalizedDescriptionKey: "No audio stream found for this link."])
            }

            let fileExtension = targetStream.fileExtension == .m4a ? "m4a" : targetStream.fileExtension.rawValue
            let fileName = "\(finalTitle).\(fileExtension)"
            let destinationURL = destinationDirectory.appendingPathComponent(fileName)
            try? FileManager.default.removeItem(at: destinationURL)

            try await downloadChunked(
                from: targetStream.url,
                to: destinationURL,
                label: "audio",
                progressRange: 0.20...0.98,
                onProgress: onProgress
            )
            if targetStream.fileExtension == .m4a {
                try Self.clearFragmentedDurations(at: destinationURL)
            }

            let qualityLabel = targetStream.bitrate.map { "\($0 / 1000) kbps" } ?? "Best"
            return DownloadResult(
                title: rawTitle,
                fileName: fileName,
                isVideo: false,
                quality: qualityLabel
            )
        } else {
            // Video Download
            let fileName = "\(finalTitle).mp4"
            let destinationURL = destinationDirectory.appendingPathComponent(fileName)
            try? FileManager.default.removeItem(at: destinationURL)

            do {
                return try await downloadSeparateStreams(streams: streams, rawTitle: rawTitle, fileName: fileName, destinationURL: destinationURL, onProgress: onProgress)
            } catch {
                // Fall back to a pre-muxed progressive stream (usually only 360p).
                guard let singleStream = streams.filterVideoAndAudio().filter({ $0.isNativelyPlayable }).highestResolutionStream() else {
                    throw error
                }
                try await downloadChunked(
                    from: singleStream.url,
                    to: destinationURL,
                    label: "video",
                    progressRange: 0.20...0.98,
                    onProgress: onProgress
                )
                return DownloadResult(
                    title: rawTitle,
                    fileName: fileName,
                    isVideo: true,
                    quality: "MP4"
                )
            }
        }
    }

    private func downloadSeparateStreams(
        streams: [YouTubeKit.Stream],
        rawTitle: String,
        fileName: String,
        destinationURL: URL,
        onProgress: @escaping @Sendable (Double, String) -> Void
    ) async throws -> DownloadResult {
        // Modern YouTube video (separate Video and Audio streams) -> Download both and merge natively!
        let avc1Videos = streams.filterVideoOnly().filter { $0.videoCodec == .avc1 }
        guard let bestVideo = avc1Videos.highestResolutionStream() ?? streams.filterVideoOnly().filter({ $0.isNativelyPlayable }).highestResolutionStream() ?? streams.filterVideoOnly().first else {
            throw NSError(domain: "NativeDownloader", code: 2, userInfo: [NSLocalizedDescriptionKey: "No compatible video stream found for this link."])
        }

        let audioOnly = streams.filterAudioOnly()
        guard let bestAudio = audioOnly.filter({ $0.fileExtension == .m4a }).highestAudioBitrateStream() ?? audioOnly.highestAudioBitrateStream() else {
            throw NSError(domain: "NativeDownloader", code: 3, userInfo: [NSLocalizedDescriptionKey: "No audio track found to accompany video."])
        }

        let tempDir = FileManager.default.temporaryDirectory
        let tempVideoURL = tempDir.appendingPathComponent(UUID().uuidString + "_video.mp4")
        let tempAudioURL = tempDir.appendingPathComponent(UUID().uuidString + "_audio.m4a")

        defer {
            try? FileManager.default.removeItem(at: tempVideoURL)
            try? FileManager.default.removeItem(at: tempAudioURL)
        }

        // Step 1: Download video stream (progress 0.20 -> 0.75)
        try await downloadChunked(
            from: bestVideo.url,
            to: tempVideoURL,
            label: "video track",
            progressRange: 0.20...0.75,
            onProgress: onProgress
        )

        // Step 2: Download audio stream (progress 0.75 -> 0.92)
        try await downloadChunked(
            from: bestAudio.url,
            to: tempAudioURL,
            label: "audio track",
            progressRange: 0.75...0.92,
            onProgress: onProgress
        )

        // Step 3: Merge video and audio with AVFoundation (progress 0.92 -> 0.99)
        onProgress(0.93, "Merging video and audio...")
        try Self.clearFragmentedDurations(at: tempVideoURL)
        try Self.clearFragmentedDurations(at: tempAudioURL)
        try await merge(videoURL: tempVideoURL, audioURL: tempAudioURL, outputURL: destinationURL)

        return DownloadResult(
            title: rawTitle,
            fileName: fileName,
            isVideo: true,
            quality: "Full HD MP4"
        )
    }

    private func downloadChunked(
        from url: URL,
        to destination: URL,
        label: String,
        progressRange: ClosedRange<Double>,
        onProgress: @escaping @Sendable (Double, String) -> Void
    ) async throws {
        var headRequest = URLRequest(url: url)
        headRequest.httpMethod = "HEAD"
        headRequest.timeoutInterval = 15

        let totalBytes: Int64
        do {
            let (_, headResponse) = try await URLSession.shared.data(for: headRequest)
            let ok = (headResponse as? HTTPURLResponse).map { (200...299).contains($0.statusCode) } ?? false
            totalBytes = ok ? headResponse.expectedContentLength : -1
        } catch {
            totalBytes = -1
        }

        FileManager.default.createFile(atPath: destination.path, contents: nil)
        guard let fileHandle = try? FileHandle(forWritingTo: destination) else {
            throw NSError(domain: "NativeDownloader", code: 4, userInfo: [NSLocalizedDescriptionKey: "Failed to open local file for writing."])
        }
        defer {
            try? fileHandle.close()
        }

        if totalBytes > 0 {
            let chunkSize: Int64 = 1024 * 1024 // 1 MB chunks
            var offset: Int64 = 0
            let startTime = Date()

            while offset < totalBytes {
                let end = min(offset + chunkSize - 1, totalBytes - 1)
                var request = URLRequest(url: url)
                request.setValue("bytes=\(offset)-\(end)", forHTTPHeaderField: "Range")
                request.timeoutInterval = 20

                let (chunkData, response) = try await URLSession.shared.data(for: request)
                guard let http = response as? HTTPURLResponse, (http.statusCode == 200 || http.statusCode == 206) else {
                    throw NSError(domain: "NativeDownloader", code: 5, userInfo: [NSLocalizedDescriptionKey: "Unexpected server response during chunk download."])
                }

                try fileHandle.write(contentsOf: chunkData)
                offset = end + 1

                let fraction = Double(offset) / Double(totalBytes)
                let currentProgress = progressRange.lowerBound + fraction * (progressRange.upperBound - progressRange.lowerBound)
                let elapsed = Date().timeIntervalSince(startTime)
                let speedMB = elapsed > 0 ? (Double(offset) / (1024 * 1024)) / elapsed : 0
                let remainingBytes = totalBytes - offset
                let speedBytesPerSec = elapsed > 0 ? Double(offset) / elapsed : 0
                let etaSec = speedBytesPerSec > 0 ? Int(Double(remainingBytes) / speedBytesPerSec) : 0

                let status = String(format: "Downloading %@: %.0f%% • %.1f MB/s • %ds remaining", label, fraction * 100, speedMB, etaSec)
                onProgress(currentProgress, status)
            }
        } else {
            onProgress(progressRange.lowerBound, "Downloading \(label)...")
            let (tempURL, response) = try await URLSession.shared.download(from: url)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                try? FileManager.default.removeItem(at: tempURL)
                try? FileManager.default.removeItem(at: destination)
                throw NSError(domain: "NativeDownloader", code: 5, userInfo: [NSLocalizedDescriptionKey: "YouTube refused the download (HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0))."])
            }
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: tempURL, to: destination)
            onProgress(progressRange.upperBound, "Downloaded \(label)")
        }
    }

    /// YouTube's DASH files are fragmented MP4s that also store the full length in the moov header.
    /// AVFoundation adds that header length to the fragments, doubling the reported duration.
    /// Clear those fields so AVFoundation derives the duration from the fragments.
    private static func clearFragmentedDurations(at url: URL) throws {
        let handle = try FileHandle(forUpdating: url)
        defer { try? handle.close() }
        guard var data = try handle.read(upToCount: 256 * 1024) else { return }

        func readUInt32(_ o: Int) -> Int {
            Int(data[o]) << 24 | Int(data[o + 1]) << 16 | Int(data[o + 2]) << 8 | Int(data[o + 3])
        }

        // Collect the duration fields in the moov header, and whether the file is fragmented.
        var fields: [(offset: Int, length: Int)] = []
        var isFragmented = false
        func walk(_ start: Int, _ end: Int) {
            var o = start
            while o + 8 <= end {
                let size = readUInt32(o)
                guard size >= 8, o + size <= end else { return }
                let type = String(decoding: data[(o + 4)..<(o + 8)], as: UTF8.self)
                let body = o + 8
                let v1 = body < o + size && data[body] == 1
                switch type {
                case "moov", "trak", "mdia": walk(body, o + size)
                case "mvex": isFragmented = true
                case "mvhd", "mdhd": fields.append(v1 ? (body + 24, 8) : (body + 16, 4))
                case "tkhd": fields.append(v1 ? (body + 28, 8) : (body + 20, 4))
                default: break
                }
                if type == "moov" { return }
                o += size
            }
        }
        walk(0, data.count)

        guard isFragmented, !fields.isEmpty else { return }
        for f in fields where f.offset + f.length <= data.count {
            data.replaceSubrange(f.offset..<(f.offset + f.length), with: [UInt8](repeating: 0, count: f.length))
        }
        try handle.seek(toOffset: 0)
        try handle.write(contentsOf: data)
    }

    private func merge(videoURL: URL, audioURL: URL, outputURL: URL) async throws {
        let composition = AVMutableComposition()

        let videoAsset = AVURLAsset(url: videoURL)
        let audioAsset = AVURLAsset(url: audioURL)

        guard let videoTrack = try await videoAsset.loadTracks(withMediaType: .video).first,
              let audioTrack = try await audioAsset.loadTracks(withMediaType: .audio).first else {
            throw NSError(domain: "NativeDownloader", code: 6, userInfo: [NSLocalizedDescriptionKey: "Failed to extract tracks for merge."])
        }

        let compVideoTrack = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
        let compAudioTrack = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)

        let videoDuration = try await videoAsset.load(.duration)
        let audioDuration = try await audioAsset.load(.duration)
        let duration = CMTimeMinimum(videoDuration, audioDuration)
        let timeRange = CMTimeRange(start: .zero, duration: duration)

        try compVideoTrack?.insertTimeRange(timeRange, of: videoTrack, at: .zero)
        try compAudioTrack?.insertTimeRange(timeRange, of: audioTrack, at: .zero)

        guard let exportSession = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough) else {
            throw NSError(domain: "NativeDownloader", code: 7, userInfo: [NSLocalizedDescriptionKey: "Failed to create media export session."])
        }

        exportSession.outputURL = outputURL
        exportSession.outputFileType = .mp4
        exportSession.shouldOptimizeForNetworkUse = true

        await exportSession.export()

        if let error = exportSession.error {
            throw error
        }
        if exportSession.status != .completed {
            throw NSError(domain: "NativeDownloader", code: 8, userInfo: [NSLocalizedDescriptionKey: "Video and audio merge failed with status \(exportSession.status.rawValue)"])
        }
    }
}
