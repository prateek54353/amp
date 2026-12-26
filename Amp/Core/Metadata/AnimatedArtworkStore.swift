import AVFoundation
import CoreImage
import CryptoKit
import Foundation
import Observation
import UIKit

struct AnimatedArtwork: Equatable, Sendable {
    let id: String
    let squareStreamURL: URL?
    let tallStreamURL: URL?
}

/// Resolves the m8tec artwork lookup into a local, normalized video asset for Apple's Lock Screen API.
/// The API returns HLS playlists, not standalone MP4 files. We download the HLS asset first, then export
/// a short local MP4 with the aspect ratio required by the corresponding Now Playing artwork key.
@MainActor
@Observable
final class AnimatedArtworkStore {
    private struct APIResponse: Decodable {
        let url: String?
        let urlTall: String?
        enum CodingKeys: String, CodingKey {
            case url
            case urlTall = "url_tall"
        }
    }

    private struct CacheEntry: Codable {
        let squareURL: String?
        let tallURL: String?
        let fetchedAt: Date
    }

    private let endpoint = URL(string: "https://artwork.m8tec.top/api/v1/artwork/search")!
    private let cacheKey = "amp.animated-artwork.metadata.v1"
    private let cacheLifetime: TimeInterval = 60 * 60 * 24 * 30
    private let assetDirectory: URL
    private var entries: [String: CacheEntry]
    @ObservationIgnored private var assetTasks: [String: Task<URL?, Never>] = [:]

    init() {
        assetDirectory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AnimatedArtwork", isDirectory: true)
        if let data = UserDefaults.standard.data(forKey: cacheKey),
           let decoded = try? JSONDecoder().decode([String: CacheEntry].self, from: data) {
            entries = decoded
        } else {
            entries = [:]
        }
    }

    func artwork(for song: Song) async -> AnimatedArtwork? {
        let artist = song.artist.trimmingCharacters(in: .whitespacesAndNewlines)
        let album = song.album.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !artist.isEmpty, !album.isEmpty else { return nil }
        let key = Self.cacheKey(artist: artist, album: album)

        if let cached = entries[key], Date().timeIntervalSince(cached.fetchedAt) < cacheLifetime {
            return makeArtwork(cached, key: key)
        }

        var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false)
        components?.queryItems = [
            URLQueryItem(name: "artist", value: artist),
            URLQueryItem(name: "album", value: album),
            URLQueryItem(name: "title", value: song.title)
        ]
        guard let url = components?.url else { return nil }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 10
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("amp iOS animated artwork", forHTTPHeaderField: "User-Agent")

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else { return nil }
            if http.statusCode == 404 {
                save(CacheEntry(squareURL: nil, tallURL: nil, fetchedAt: Date()), for: key)
                return nil
            }
            guard (200..<300).contains(http.statusCode) else { return nil }
            let result = try JSONDecoder().decode(APIResponse.self, from: data)
            let square = validStreamURL(result.url)
            let tall = validStreamURL(result.urlTall)
            let entry = CacheEntry(
                squareURL: square?.absoluteString,
                tallURL: tall?.absoluteString,
                fetchedAt: Date()
            )
            save(entry, for: key)
            return makeArtwork(entry, key: key)
        } catch {
            return nil
        }
    }

    /// Returns a poster cropped to the exact dimensions requested by MediaPlayer.
    /// It is generated from the same normalized local video returned by localVideoFile().
    func previewImage(
        for streamURL: URL,
        artworkID: String,
        aspectRatio: CGFloat,
        requestedSize: CGSize
    ) async -> UIImage? {
        guard let videoURL = await localVideoFile(
            for: streamURL,
            artworkID: artworkID,
            aspectRatio: aspectRatio
        ) else { return nil }

        let asset = AVURLAsset(url: videoURL)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 1600, height: 2000)
        guard let cgImage = try? await generator.image(at: CMTime(seconds: 0.25, preferredTimescale: 600)).image else {
            return nil
        }
        let image = UIImage(cgImage: cgImage, scale: 1, orientation: .up)
        let target = Self.validSize(requestedSize, aspectRatio: aspectRatio)
        return Self.aspectFill(image, to: target)
    }

    /// Apple's animated-artwork handler needs a local video asset. The lookup API returns HLS playlists,
    /// so first persist the HLS rendition with AVAssetDownloadURLSession, then export it to a local MP4.
    /// The export is cached by artwork identity, source URL and target shape.
    func localVideoFile(
        for streamURL: URL,
        artworkID: String,
        aspectRatio: CGFloat
    ) async -> URL? {
        let identity = "\(artworkID)|\(streamURL.absoluteString)|\(aspectRatio)"
        if let existing = assetTasks[identity] { return await existing.value }
        let task = Task<URL?, Never> { @MainActor [weak self] in
            guard let self else { return nil }
            return await self.prepareLocalVideoFile(
                for: streamURL,
                artworkID: artworkID,
                aspectRatio: aspectRatio,
                identity: identity
            )
        }
        assetTasks[identity] = task
        let result = await task.value
        assetTasks[identity] = nil
        return result
    }

    private func prepareLocalVideoFile(
        for streamURL: URL,
        artworkID: String,
        aspectRatio: CGFloat,
        identity: String
    ) async -> URL? {
        do {
            try FileManager.default.createDirectory(at: assetDirectory, withIntermediateDirectories: true)
            var directoryValues = URLResourceValues()
            directoryValues.isExcludedFromBackup = true
            var directory = assetDirectory
            try directory.setResourceValues(directoryValues)
        } catch {
            return nil
        }

        let digest = SHA256.hash(data: Data(identity.utf8))
            .map { String(format: "%02x", $0) }.joined()
        let outputURL = assetDirectory.appendingPathComponent("\(digest).mp4")
        if FileManager.default.fileExists(atPath: outputURL.path) { return outputURL }

        let packageURL = assetDirectory.appendingPathComponent("\(digest).movpkg", isDirectory: true)
        if !FileManager.default.fileExists(atPath: packageURL.path) {
            do {
                _ = try await HLSArtworkDownloadCoordinator.shared.download(
                    asset: AVURLAsset(url: streamURL),
                    destination: packageURL,
                    title: artworkID
                )
            } catch {
                return nil
            }
        }

        let asset = AVURLAsset(url: packageURL)
        do {
            let duration = try await asset.load(.duration)
            let tracks = try await asset.loadTracks(withMediaType: .video)
            guard duration.isNumeric, duration.seconds > 0, let track = tracks.first else { return nil }
            let naturalSize = try await track.load(.naturalSize)
            guard naturalSize.width > 0, naturalSize.height > 0 else { return nil }

            let temporaryURL = assetDirectory.appendingPathComponent("\(digest).partial.mp4")
            try? FileManager.default.removeItem(at: temporaryURL)
            guard let exporter = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetHighestQuality),
                  exporter.supportedFileTypes.contains(.mp4) else { return nil }

            exporter.outputURL = temporaryURL
            exporter.outputFileType = .mp4
            exporter.shouldOptimizeForNetworkUse = true
            exporter.timeRange = CMTimeRange(
                start: .zero,
                duration: CMTime(seconds: min(duration.seconds, 20), preferredTimescale: 600)
            )
            exporter.videoComposition = Self.aspectVideoComposition(
                asset: asset,
                renderSize: Self.renderSize(for: aspectRatio, source: naturalSize)
            )

            let success = await withCheckedContinuation { continuation in
                exporter.exportAsynchronously {
                    continuation.resume(returning: exporter.status == .completed)
                }
            }
            guard success, FileManager.default.fileExists(atPath: temporaryURL.path) else {
                try? FileManager.default.removeItem(at: temporaryURL)
                return nil
            }
            try? FileManager.default.removeItem(at: outputURL)
            try FileManager.default.moveItem(at: temporaryURL, to: outputURL)
            try? FileManager.default.removeItem(at: packageURL)
            return outputURL
        } catch {
            return nil
        }
    }

    private static func aspectVideoComposition(asset: AVAsset, renderSize: CGSize) -> AVMutableVideoComposition {
        let composition = AVMutableVideoComposition(asset: asset) { request in
            let source = request.sourceImage
            let extent = source.extent
            guard extent.width > 0, extent.height > 0, renderSize.width > 0, renderSize.height > 0 else {
                request.finish(with: source, context: nil)
                return
            }
            let targetRatio = renderSize.width / renderSize.height
            let sourceRatio = extent.width / extent.height
            let crop: CGRect
            if sourceRatio > targetRatio {
                let width = extent.height * targetRatio
                crop = CGRect(x: extent.midX - width / 2, y: extent.minY, width: width, height: extent.height)
            } else {
                let height = extent.width / targetRatio
                crop = CGRect(x: extent.minX, y: extent.midY - height / 2, width: extent.width, height: height)
            }
            let cropped = source.cropped(to: crop)
                .transformed(by: CGAffineTransform(translationX: -crop.minX, y: -crop.minY))
                .transformed(by: CGAffineTransform(
                    scaleX: renderSize.width / crop.width,
                    y: renderSize.height / crop.height
                ))
            request.finish(with: cropped, context: nil)
        }
        composition.renderSize = renderSize
        composition.frameDuration = CMTime(value: 1, timescale: 30)
        return composition
    }

    private static func renderSize(for ratio: CGFloat, source: CGSize) -> CGSize {
        let height = min(max(source.height, 720), 1440)
        let width = height * ratio
        return CGSize(width: max(2, floor(width / 2) * 2), height: max(2, floor(height / 2) * 2))
    }

    private static func validSize(_ requested: CGSize, aspectRatio: CGFloat) -> CGSize {
        guard requested.width > 0, requested.height > 0 else {
            return CGSize(width: 900 * aspectRatio, height: 900)
        }
        return CGSize(width: requested.width, height: requested.height)
    }

    private static func aspectFill(_ image: UIImage, to size: CGSize) -> UIImage {
        let format = UIGraphicsImageRendererFormat.preferred()
        format.scale = 1
        format.opaque = true
        let scale = max(size.width / image.size.width, size.height / image.size.height)
        let drawn = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(
                x: (size.width - drawn.width) / 2,
                y: (size.height - drawn.height) / 2,
                width: drawn.width,
                height: drawn.height
            ))
        }
    }

    private func validStreamURL(_ raw: String?) -> URL? {
        guard let raw, let url = URL(string: raw), url.scheme == "https" else { return nil }
        return url
    }

    private func makeArtwork(_ entry: CacheEntry, key: String) -> AnimatedArtwork? {
        let square = validStreamURL(entry.squareURL)
        let tall = validStreamURL(entry.tallURL)
        guard square != nil || tall != nil else { return nil }
        let identity = [key, square?.absoluteString ?? "", tall?.absoluteString ?? ""].joined(separator: "|")
        return AnimatedArtwork(id: identity, squareStreamURL: square, tallStreamURL: tall)
    }

    private func save(_ entry: CacheEntry, for key: String) {
        entries[key] = entry
        if entries.count > 200 {
            entries = entries.sorted { $0.value.fetchedAt > $1.value.fetchedAt }
                .prefix(150)
                .reduce(into: [:]) { $0[$1.key] = $1.value }
        }
        if let data = try? JSONEncoder().encode(entries) {
            UserDefaults.standard.set(data, forKey: cacheKey)
        }
    }

    private static func cacheKey(artist: String, album: String) -> String {
        [artist, album].map {
            $0.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }.joined(separator: "|")
    }
}

/// AVAssetDownloadURLSession materializes the remote HLS playlist as a local .movpkg package.
/// One in-flight task is shared for each destination; the finished package is moved into our cache.
private final class HLSArtworkDownloadCoordinator: NSObject, AVAssetDownloadDelegate, @unchecked Sendable {
    static let shared = HLSArtworkDownloadCoordinator()

    private struct Pending {
        let destination: URL
        let continuation: CheckedContinuation<URL, Error>
    }

    private let lock = NSLock()
    private var pending: [Int: Pending] = [:]
    private lazy var session: AVAssetDownloadURLSession = {
        let configuration = URLSessionConfiguration.background(withIdentifier: "com.amp.animated-artwork.hls")
        configuration.isDiscretionary = false
        configuration.sessionSendsLaunchEvents = false
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        return AVAssetDownloadURLSession(
            configuration: configuration,
            assetDownloadDelegate: self,
            delegateQueue: queue
        )
    }()

    func download(asset: AVURLAsset, destination: URL, title: String) async throws -> URL {
        if FileManager.default.fileExists(atPath: destination.path) { return destination }
        return try await withCheckedThrowingContinuation { continuation in
            guard let task = session.makeAssetDownloadTask(
                asset: asset,
                assetTitle: title,
                assetArtworkData: nil,
                options: nil
            ) else {
                continuation.resume(throwing: DownloadError.couldNotCreateTask)
                return
            }
            lock.lock()
            pending[task.taskIdentifier] = Pending(destination: destination, continuation: continuation)
            lock.unlock()
            task.resume()
        }
    }

    func urlSession(
        _ session: URLSession,
        assetDownloadTask: AVAssetDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        let taskID = assetDownloadTask.taskIdentifier
        lock.lock()
        let request = pending.removeValue(forKey: taskID)
        lock.unlock()
        guard let request else { return }

        do {
            if FileManager.default.fileExists(atPath: request.destination.path) {
                try FileManager.default.removeItem(at: request.destination)
            }
            try FileManager.default.moveItem(at: location, to: request.destination)
            request.continuation.resume(returning: request.destination)
        } catch {
            request.continuation.resume(throwing: error)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        lock.lock()
        let request = pending.removeValue(forKey: task.taskIdentifier)
        lock.unlock()
        request?.continuation.resume(throwing: error)
    }

    private enum DownloadError: Error {
        case couldNotCreateTask
    }
}
