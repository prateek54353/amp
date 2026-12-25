import CommonCrypto
import Foundation
import Observation
import Security

/// Last.fm integration using credentials supplied by the person using amp.
@MainActor
@Observable
final class LastFMScrobbler {
    struct Credentials {
        let apiKey: String
        let sharedSecret: String
    }

    private struct Track: Codable, Equatable {
        var artist: String
        var title: String
        var album: String
        var durationMs: Int64
        var trackNumber: Int
        var timestamp: Int
    }

    private enum KeychainKey: String {
        case apiKey = "lastfm.api-key"
        case sharedSecret = "lastfm.shared-secret"
        case sessionKey = "lastfm.session-key"
        case pendingToken = "lastfm.pending-token"
    }

    private let serviceName = "com.amp.lastfm"
    private let queueDefaultsKey = "lastfm.pending-scrobbles"
    private let endpoint = URL(string: "https://ws.audioscrobbler.com/2.0/")!
    private(set) var username: String? = UserDefaults.standard.string(forKey: "lastfm.username")
    private(set) var isWorking = false
    private(set) var lastError: String?
    private(set) var lastScrobbleDate: Date?
    private(set) var pendingScrobbleCount = 0

    private var currentTrack: Track?
    private var heardMilliseconds: Int64 = 0
    private var segmentStartedAt: Int64?
    private var didScrobbleCurrentTrack = false
    private var playbackIsPlaying = false
    private(set) var scrobblingEnabled = UserDefaults.standard.bool(forKey: "lastfm.scrobbling-enabled")
    private var nowPlayingTask: Task<Void, Never>?
    private var retryTask: Task<Void, Never>?

    var hasCredentials: Bool {
        keychainRead(.apiKey) != nil && keychainRead(.sharedSecret) != nil
    }

    var isConnected: Bool { keychainRead(.sessionKey) != nil }

    /// Last.fm accepts a scrobble after half the track or four minutes, whichever comes first.
    static func scrobbleThreshold(durationMs: Int64) -> Int64 {
        min(durationMs / 2, 240_000)
    }

    static func shouldScrobble(durationMs: Int64, listenedMs: Int64) -> Bool {
        durationMs > 30_000 && listenedMs >= scrobbleThreshold(durationMs: durationMs)
    }

    init() {
        pendingScrobbleCount = pendingQueue.count
        retryTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(45))
                guard !Task.isCancelled, let self else { return }
                await self.flushPendingScrobbles()
            }
        }
    }

    func saveCredentials(apiKey: String, sharedSecret: String) throws {
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let secret = sharedSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, !secret.isEmpty else { throw LastFMError.missingCredentials }
        setScrobblingEnabled(false)
        try keychainWrite(key, for: .apiKey)
        try keychainWrite(secret, for: .sharedSecret)
        try? keychainDelete(.sessionKey)
        username = nil
        UserDefaults.standard.removeObject(forKey: "lastfm.username")
        lastError = nil
    }

    func clearCredentials() {
        setScrobblingEnabled(false)
        for key in [KeychainKey.apiKey, .sharedSecret, .sessionKey, .pendingToken] {
            try? keychainDelete(key)
        }
        username = nil
        UserDefaults.standard.removeObject(forKey: "lastfm.username")
        heardMilliseconds = 0
        segmentStartedAt = nil
        didScrobbleCurrentTrack = true
        pendingQueue = []
        pendingScrobbleCount = 0
    }

    /// Starts Last.fm's web authorization. Call completeAuthorization after the user approves it.
    func beginAuthorization() async throws -> URL {
        let credentials = try requireCredentials()
        let values = ["method": "auth.getToken", "api_key": credentials.apiKey]
        let response = try await apiRequest(values, credentials: credentials)
        guard let token = response["token"] as? String, !token.isEmpty else {
            throw LastFMError.invalidResponse
        }
        try keychainWrite(token, for: .pendingToken)
        var components = URLComponents(string: "https://www.last.fm/api/auth/")!
        components.queryItems = [
            URLQueryItem(name: "api_key", value: credentials.apiKey),
            URLQueryItem(name: "token", value: token)
        ]
        guard let url = components.url else { throw LastFMError.invalidResponse }
        return url
    }

    func completeAuthorization() async throws {
        let credentials = try requireCredentials()
        guard let token = keychainRead(.pendingToken) else { throw LastFMError.authorizationNotStarted }
        isWorking = true
        defer { isWorking = false }
        let response = try await apiRequest(
            ["method": "auth.getSession", "api_key": credentials.apiKey, "token": token],
            credentials: credentials
        )
        guard let session = response["session"] as? [String: Any],
              let key = session["key"] as? String else { throw LastFMError.invalidResponse }
        try keychainWrite(key, for: .sessionKey)
        try? keychainDelete(.pendingToken)
        username = session["name"] as? String
        UserDefaults.standard.set(username, forKey: "lastfm.username")
        lastError = nil
        if playbackIsPlaying { playbackChanged(isPlaying: true) }
        await flushPendingScrobbles()
    }

    func refreshConnectionStatus() async {
        guard isConnected else {
            username = nil
            return
        }
        username = UserDefaults.standard.string(forKey: "lastfm.username")
    }

    func setScrobblingEnabled(_ enabled: Bool) {
        scrobblingEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: "lastfm.scrobbling-enabled")
        if !enabled {
            closeListeningSegment()
            didScrobbleCurrentTrack = true
            nowPlayingTask?.cancel()
        } else if playbackIsPlaying, isConnected, currentTrack != nil {
            heardMilliseconds = 0
            didScrobbleCurrentTrack = false
            if var track = currentTrack {
                track.timestamp = Int(Date().timeIntervalSince1970)
                currentTrack = track
            }
            segmentStartedAt = monotonicMilliseconds()
            startNowPlayingUpdate()
        }
    }

    func disconnect() {
        setScrobblingEnabled(false)
        try? keychainDelete(.sessionKey)
        try? keychainDelete(.pendingToken)
        username = nil
        UserDefaults.standard.removeObject(forKey: "lastfm.username")
    }

    /// Called only when the queue's current entry changes. Repeats start a fresh listening event.
    func currentEntryChanged(_ song: Song?, isPlaying: Bool, sameEntryRepeated _: Bool) {
        closeListeningSegment()
        if currentTrack != nil { finishCurrentTrackIfEligible() }
        nowPlayingTask?.cancel()
        currentTrack = song.map(makeTrack)
        heardMilliseconds = 0
        segmentStartedAt = nil
        didScrobbleCurrentTrack = false
        playbackIsPlaying = isPlaying
        if isPlaying && scrobblingEnabled && isConnected, currentTrack != nil {
            currentTrack?.timestamp = Int(Date().timeIntervalSince1970)
            segmentStartedAt = monotonicMilliseconds()
            startNowPlayingUpdate()
        }
    }

    func playbackChanged(isPlaying: Bool) {
        playbackIsPlaying = isPlaying
        guard currentTrack != nil else { return }
        if isPlaying && scrobblingEnabled && isConnected {
            if segmentStartedAt == nil {
                if heardMilliseconds == 0 { currentTrack?.timestamp = Int(Date().timeIntervalSince1970) }
                segmentStartedAt = monotonicMilliseconds()
            }
            startNowPlayingUpdate()
        } else {
            closeListeningSegment()
            nowPlayingTask?.cancel()
        }
    }

    /// Call from the player's existing progress tick. Uses monotonic time, not seek position.
    func playbackProgress() {
        guard scrobblingEnabled, isConnected, let track = currentTrack, !didScrobbleCurrentTrack else { return }
        let active = segmentStartedAt.map { max(0, monotonicMilliseconds() - $0) } ?? 0
        let heard = heardMilliseconds + active
        if Self.shouldScrobble(durationMs: track.durationMs, listenedMs: heard) {
            scrobbleCurrentTrack()
        }
    }

    func flushPendingScrobbles() async {
        guard isConnected, !pendingQueue.isEmpty else { return }
        let credentials: Credentials
        do { credentials = try requireCredentials() } catch { return }
        while !pendingQueue.isEmpty, !Task.isCancelled {
            let track = pendingQueue[0]
            do {
                try await sendScrobble(track, credentials: credentials)
                pendingQueue.removeFirst()
                persistQueue()
                pendingScrobbleCount = pendingQueue.count
                lastScrobbleDate = Date()
                lastError = nil
            } catch {
                lastError = error.localizedDescription
                return
            }
        }
    }

    private func makeTrack(_ song: Song) -> Track {
        Track(
            artist: song.artist.trimmingCharacters(in: .whitespacesAndNewlines),
            title: song.title.trimmingCharacters(in: .whitespacesAndNewlines),
            album: song.album.trimmingCharacters(in: .whitespacesAndNewlines),
            durationMs: song.durationMs,
            trackNumber: song.trackNumber,
            timestamp: Int(Date().timeIntervalSince1970)
        )
    }

    private func startNowPlayingUpdate() {
        guard scrobblingEnabled, isConnected, currentTrack != nil else { return }
        nowPlayingTask?.cancel()
        nowPlayingTask = Task { [weak self] in
            guard let self, let track = self.currentTrack else { return }
            do {
                try await self.sendNowPlaying(track)
            } catch {
                self.lastError = error.localizedDescription
            }
        }
    }

    private func closeListeningSegment() {
        guard let start = segmentStartedAt else { return }
        heardMilliseconds += max(0, monotonicMilliseconds() - start)
        segmentStartedAt = nil
    }

    private func finishCurrentTrackIfEligible() {
        guard scrobblingEnabled, isConnected, !didScrobbleCurrentTrack, let track = currentTrack else { return }
        if Self.shouldScrobble(durationMs: track.durationMs, listenedMs: heardMilliseconds) { scrobbleCurrentTrack() }
    }

    private func scrobbleCurrentTrack() {
        guard scrobblingEnabled, isConnected, !didScrobbleCurrentTrack, let track = currentTrack,
              !track.artist.isEmpty, !track.title.isEmpty, track.durationMs > 30_000 else { return }
        didScrobbleCurrentTrack = true
        pendingQueue.append(track)
        persistQueue()
        pendingScrobbleCount = pendingQueue.count
        Task { await flushPendingScrobbles() }
    }

    private var pendingQueue: [Track] {
        get {
            guard let data = UserDefaults.standard.data(forKey: queueDefaultsKey),
                  let tracks = try? JSONDecoder().decode([Track].self, from: data) else { return [] }
            return tracks
        }
        set {
            if let data = try? JSONEncoder().encode(newValue) {
                UserDefaults.standard.set(data, forKey: queueDefaultsKey)
            }
        }
    }

    private func persistQueue() { pendingScrobbleCount = pendingQueue.count }

    private func sendNowPlaying(_ track: Track) async throws {
        let credentials = try requireCredentials()
        guard let session = keychainRead(.sessionKey) else { throw LastFMError.notConnected }
        var values: [String: String] = [
            "method": "track.updateNowPlaying", "api_key": credentials.apiKey, "sk": session,
            "artist": track.artist, "track": track.title, "duration": String(track.durationMs / 1000)
        ]
        if !track.album.isEmpty { values["album"] = track.album }
        if track.trackNumber > 0 { values["trackNumber"] = String(track.trackNumber) }
        try await post(values, credentials: credentials)
    }

    private func sendScrobble(_ track: Track, credentials: Credentials) async throws {
        guard let session = keychainRead(.sessionKey) else { throw LastFMError.notConnected }
        var values: [String: String] = [
            "method": "track.scrobble", "api_key": credentials.apiKey, "sk": session,
            "artist[0]": track.artist, "track[0]": track.title, "timestamp[0]": String(track.timestamp),
            "duration[0]": String(track.durationMs / 1000)
        ]
        if !track.album.isEmpty { values["album[0]"] = track.album }
        if track.trackNumber > 0 { values["trackNumber[0]"] = String(track.trackNumber) }
        try await post(values, credentials: credentials)
    }

    private func post(_ values: [String: String], credentials: Credentials) async throws {
        var signed = values
        signed["api_sig"] = Self.signature(values, secret: credentials.sharedSecret)
        signed["format"] = "json"
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.setValue("amp iOS Last.fm integration", forHTTPHeaderField: "User-Agent")
        request.httpBody = Self.formBody(signed)
        let (data, response) = try await URLSession.shared.data(for: request)
        try Self.validate(data: data, response: response)
    }

    private func apiRequest(
        _ values: [String: String], credentials: Credentials
    ) async throws -> [String: Any] {
        var signed = values
        signed["api_sig"] = Self.signature(values, secret: credentials.sharedSecret)
        signed["format"] = "json"
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.setValue("amp iOS Last.fm integration", forHTTPHeaderField: "User-Agent")
        request.httpBody = Self.formBody(signed)
        let (data, response) = try await URLSession.shared.data(for: request)
        try Self.validate(data: data, response: response)
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw LastFMError.invalidResponse
        }
        return object
    }

    private func requireCredentials() throws -> Credentials {
        guard let key = keychainRead(.apiKey), let secret = keychainRead(.sharedSecret),
              !key.isEmpty, !secret.isEmpty else { throw LastFMError.missingCredentials }
        return Credentials(apiKey: key, sharedSecret: secret)
    }

    private static func validate(data: Data, response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw LastFMError.network
        }
        if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let error = object["error"] as? Int {
            throw LastFMError.api(error, object["message"] as? String ?? "Last.fm request failed.")
        }
    }

    private static func formBody(_ values: [String: String]) -> Data {
        var components = URLComponents()
        components.queryItems = values.keys.sorted().map { URLQueryItem(name: $0, value: values[$0]) }
        return (components.percentEncodedQuery ?? "").data(using: .utf8) ?? Data()
    }

    private static func signature(_ values: [String: String], secret: String) -> String {
        let source = values.keys.sorted().map { "\($0)\(values[$0] ?? "")" }.joined() + secret
        let bytes = Array(source.utf8)
        var digest = [UInt8](repeating: 0, count: Int(CC_MD5_DIGEST_LENGTH))
        bytes.withUnsafeBufferPointer { buffer in
            if let baseAddress = buffer.baseAddress {
                _ = CC_MD5(baseAddress, CC_LONG(buffer.count), &digest)
            }
        }
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private func keychainRead(_ key: KeychainKey) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: key.rawValue,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private func keychainWrite(_ value: String, for key: KeychainKey) throws {
        let data = Data(value.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: key.rawValue
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var insert = query
            attributes.forEach { insert[$0.key] = $0.value }
            let result = SecItemAdd(insert as CFDictionary, nil)
            guard result == errSecSuccess else { throw LastFMError.keychain(result) }
        } else if status != errSecSuccess {
            throw LastFMError.keychain(status)
        }
    }

    private func keychainDelete(_ key: KeychainKey) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: key.rawValue
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw LastFMError.keychain(status) }
    }

    private func monotonicMilliseconds() -> Int64 {
        Int64(ProcessInfo.processInfo.systemUptime * 1000)
    }
}

enum LastFMError: LocalizedError {
    case missingCredentials
    case authorizationNotStarted
    case notConnected
    case invalidResponse
    case network
    case api(Int, String)
    case keychain(OSStatus)

    var errorDescription: String? {
        switch self {
        case .missingCredentials: "Enter your Last.fm API key and shared secret first."
        case .authorizationNotStarted: "Start Last.fm authorization before confirming it."
        case .notConnected: "Connect a Last.fm account to enable scrobbling."
        case .invalidResponse: "Last.fm returned an unexpected response."
        case .network: "Couldn't reach Last.fm. Check your connection and try again."
        case .api(let code, let message): "Last.fm error \(code): \(message)"
        case .keychain(let status): "Couldn't securely save Last.fm credentials (\(status))."
        }
    }
}
