import AVFoundation
import CryptoKit
import Foundation
import Observation
import UIKit

/// Resolves Apple Music animated artwork through the public m8tec API and keeps media local.
@MainActor
@Observable
final class AnimatedArtworkStore {
    enum Variant: String, Sendable {
        case square
        case tall
    }

    struct Descriptor: Codable, Equatable, Sendable {
        let artist: String
        let album: String
        let squareStreamURL: URL?
        let tallStreamURL: URL?
        let fetchedAt: Date
        let hasNoArtwork: Bool

        func streamURL(for variant: Variant) -> URL? {
            switch variant {
            case .square: squareStreamURL ?? tallStreamURL
            case .tall: tallStreamURL
            }
        }
    }

    private struct SearchResponse: Decodable {
        let url: String?
        let urlTall: String?
        let artist: String?
        let album: String?

        enum CodingKeys: String, CodingKey {
            case url
            case urlTall = "url_tall"
            case artist
            case album
        }
    }

    private static let enabledKey = "player.animatedArtworkEnabled"
    private static let apiEndpoint = URL(string: "https://artwork.m8tec.top/api/v1/artwork/search")!
    private static let successTTL: TimeInterval = 14 * 24 * 60 * 60
    private static let negativeTTL: TimeInterval = 30 * 24 * 60 * 60
    private static let maximumLockScreenClipSeconds = 18.0

    @ObservationIgnored private var descriptors: [String: Descriptor] = [:]
    @ObservationIgnored private var metadataTasks: [String: Task<Descriptor?, Never>] = [:]
    @ObservationIgnored private var exportTasks: [String: Task<URL?, Never>] = [:]
    @ObservationIgnored private let directory: URL
    @ObservationIgnored private let session: URLSession

    static var isEnabled: Bool {
        UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true
    }

    init(session: URLSession = .shared) {
        self.session = session
        directory = LibraryPaths.supportFolder.appendingPathComponent("animated-artwork", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
        )
    }

    /// Returns cached metadata immediately where possible, otherwise queries the public API.
    func resolve(for song: Song, forceRefresh: Bool = false) async -> Descriptor? {
        guard Self.isEnabled else { return nil }
        let key = cacheKey(for: song)

        if !forceRefresh, let cached = descriptors[key], !isExpired(cached) { return cached }
        if !forceRefresh, let cached = readDescriptor(for: key), !isExpired(cached) {
            descriptors[key] = cached
            return cached
        }
        if let existing = metadataTasks[key] { return await existing.value }

        let task = Task<Descriptor?, Never> { [session] in
            await Self.fetchDescriptor(for: song, session: session)
        }
        metadataTasks[key] = task
        let result = await task.value
        metadataTasks[key] = nil

        guard let result else { return nil }
        descriptors[key] = result
        writeDescriptor(result, for: key)
        return result
    }

    func cachedDescriptor(for song: Song) -> Descriptor? {
        let key = cacheKey(for: song)
        if let descriptor = descriptors[key] { return descriptor }
        guard let descriptor = readDescriptor(for: key) else { return nil }
        descriptors[key] = descriptor
        return descriptor
    }

    func streamURL(for song: Song, variant: Variant) async -> URL? {
        guard let descriptor = await resolve(for: song) else { return nil }
        return descriptor.streamURL(for: variant)
    }

    /// A quick static preview, preserving the aspect ratio required by Lock Screen.
    func previewImage(for song: Song, size: CGSize, variant: Variant) async -> UIImage? {
        let requested = max(size.width, size.height).clamped(160, 1200)
        let image = await ArtworkLoader.shared.image(for: song.url, maxPixels: Int(requested))
            ?? ArtworkLoader.shared.cachedImage(for: song.url, maxPixels: Int(requested))
        guard let image else { return nil }
        return Self.aspectCorrectPreview(image, variant: variant)
    }

    /// Apple requires a local video file URL for Lock Screen animated artwork.
    /// The m8tec API returns HLS playlists, so this exports a short local MP4 clip.
    func localVideoURL(for song: Song, variant: Variant) async -> URL? {
        guard Self.isEnabled,
              let descriptor = await resolve(for: song),
              let streamURL = descriptor.streamURL(for: variant)
        else { return nil }

        let id = Self.digest(streamURL.absoluteString)
        let destination = directory.appendingPathComponent("\(id)-\(variant.rawValue).mp4")
        if Self.isUsableVideoFile(destination) { return destination }

        let taskKey = "\(id)-\(variant.rawValue)"
        if let existing = exportTasks[taskKey] { return await existing.value }

        let task = Task<URL?, Never> { [weak self] in
            guard let self else { return nil }
            return await self.exportHLSVideo(streamURL, to: destination)
        }
        exportTasks[taskKey] = task
        let result = await task.value
        exportTasks[taskKey] = nil
        return result
    }

    private static func fetchDescriptor(for song: Song, session: URLSession) async -> Descriptor? {
        var components = URLComponents(url: apiEndpoint, resolvingAgainstBaseURL: false)
        components?.queryItems = [
            URLQueryItem(name: "artist", value: song.artist),
            URLQueryItem(name: "album", value: song.album),
            URLQueryItem(name: "title", value: song.title)
        ]
        guard let url = components?.url else { return nil }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 20
        request.setValue("amp iOS animated artwork", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { return nil }
            if http.statusCode == 404 {
                return Descriptor(artist: song.artist, album: song.album, squareStreamURL: nil,
                                  tallStreamURL: nil, fetchedAt: Date(), hasNoArtwork: true)
            }
            guard (200..<300).contains(http.statusCode) else { return nil }
            let responseBody = try JSONDecoder().decode(SearchResponse.self, from: data)
            let square = Self.validStreamURL(responseBody.url)
            let tall = Self.validStreamURL(responseBody.urlTall)
            return Descriptor(
                artist: responseBody.artist ?? song.artist,
                album: responseBody.album ?? song.album,
                squareStreamURL: square,
                tallStreamURL: tall,
                fetchedAt: Date(),
                hasNoArtwork: square == nil && tall == nil
            )
        } catch {
            return nil
        }
    }

    private func exportHLSVideo(_ streamURL: URL, to destination: URL) async -> URL? {
        let manager = FileManager.default
        let temporary = directory.appendingPathComponent(".\(UUID().uuidString).mp4")
        defer { try? manager.removeItem(at: temporary) }

        do {
            let asset = AVURLAsset(url: streamURL, options: [
                AVURLAssetPreferPreciseDurationAndTimingKey: false
            ])
            let duration = try await asset.load(.duration)
            let seconds = CMTimeGetSeconds(duration)
            guard seconds.isFinite, seconds > 0 else { return nil }

            let videoTracks = try await asset.loadTracks(withMediaType: .video)
            guard let sourceVideo = videoTracks.first else { return nil }
            let clipSeconds = min(seconds, Self.maximumLockScreenClipSeconds)
            let clipDuration = CMTime(seconds: clipSeconds, preferredTimescale: 600)
            let range = CMTimeRange(start: .zero, duration: clipDuration)

            let composition = AVMutableComposition()
            guard let destinationVideo = composition.addMutableTrack(
                withMediaType: .video,
                preferredTrackID: kCMPersistentTrackID_Invalid
            ) else { return nil }
            try destinationVideo.insertTimeRange(range, of: sourceVideo, at: .zero)
            destinationVideo.preferredTransform = try await sourceVideo.load(.preferredTransform)

            guard let exporter = AVAssetExportSession(
                asset: composition,
                presetName: AVAssetExportPresetHighestQuality
            ), exporter.supportedFileTypes.contains(.mp4) else { return nil }

            exporter.outputURL = temporary
            exporter.outputFileType = .mp4
            exporter.shouldOptimizeForNetworkUse = true

            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                exporter.exportAsynchronously { continuation.resume() }
            }

            guard exporter.status == .completed, manager.fileExists(atPath: temporary.path) else {
                return nil
            }
            if manager.fileExists(atPath: destination.path) { try manager.removeItem(at: destination) }
            try manager.moveItem(at: temporary, to: destination)
            try? manager.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                ofItemAtPath: destination.path
            )
            var resourceValues = URLResourceValues()
            resourceValues.isExcludedFromBackup = true
            var mutableDestination = destination
            try? mutableDestination.setResourceValues(resourceValues)
            return destination
        } catch {
            return nil
        }
    }

    private func cacheKey(for song: Song) -> String {
        Self.digest("\(song.artist.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())\u{0}\(song.album.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())")
    }

    private func metadataURL(for key: String) -> URL {
        directory.appendingPathComponent("\(key).json")
    }

    private func readDescriptor(for key: String) -> Descriptor? {
        guard let data = try? Data(contentsOf: metadataURL(for: key)) else { return nil }
        return try? JSONDecoder().decode(Descriptor.self, from: data)
    }

    private func writeDescriptor(_ descriptor: Descriptor, for key: String) {
        guard let data = try? JSONEncoder().encode(descriptor) else { return }
        try? data.write(to: metadataURL(for: key), options: .atomic)
    }

    private func isExpired(_ descriptor: Descriptor) -> Bool {
        let ttl = descriptor.hasNoArtwork ? Self.negativeTTL : Self.successTTL
        return Date().timeIntervalSince(descriptor.fetchedAt) > ttl
    }

    private static func validStreamURL(_ value: String?) -> URL? {
        guard let value, let url = URL(string: value),
              url.scheme?.lowercased() == "https",
              url.host != nil,
              url.pathExtension.lowercased() == "m3u8" else { return nil }
        return url
    }

    private static func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func isUsableVideoFile(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey]),
              let size = values.fileSize else { return false }
        return size > 16_384
    }

    private static func aspectCorrectPreview(_ image: UIImage, variant: Variant) -> UIImage {
        let targetRatio: CGFloat = variant == .square ? 1 : 3.0 / 4.0
        let width = image.size.width
        let height = image.size.height
        guard width > 0, height > 0 else { return image }
        let sourceRatio = width / height
        if abs(sourceRatio - targetRatio) < 0.01 { return image }

        let crop: CGRect
        if sourceRatio > targetRatio {
            let cropWidth = height * targetRatio
            crop = CGRect(x: (width - cropWidth) / 2, y: 0, width: cropWidth, height: height)
        } else {
            let cropHeight = width / targetRatio
            crop = CGRect(x: 0, y: (height - cropHeight) / 2, width: width, height: cropHeight)
        }
        guard let cgImage = image.cgImage,
              let cropped = cgImage.cropping(to: CGRect(
                x: crop.minX * image.scale,
                y: crop.minY * image.scale,
                width: crop.width * image.scale,
                height: crop.height * image.scale
              )) else { return image }
        return UIImage(cgImage: cropped, scale: image.scale, orientation: image.imageOrientation)
    }
}
