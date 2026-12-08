import Foundation
import AVFoundation
import Observation
import UniformTypeIdentifiers
import CommonCrypto

enum DownloadState: Equatable { case running(Double), failed(String) }

/// Where the audio of one queued item comes from.
enum AudioSource: Equatable {
    /// A downloaded or cached file on the phone.
    case file(URL)
    /// A full track on the network, kept in the playback cache under the key as it plays.
    case remote(URL, cacheKey: String?)

    var isBase: Bool { if case .remote(let u, _) = self { return u.host == "raw.githubusercontent.com" }; return false }
}

/// «Скачанные» and the playback cache.
/// Downloads stay inside the app (Application Support, not in the Files app, not in backups) and play offline.
/// The cache keeps the tracks played lately (up to 1 GB, the oldest go first), so they play again
/// without the network; it fills while a track plays, nothing is fetched twice.
@MainActor @Observable
final class AudioStore {
    private(set) var downloads: [Track] = []
    private(set) var states: [String: DownloadState] = [:]

    @ObservationIgnored weak var app: AppModel?
    @ObservationIgnored private let dlDir: URL
    @ObservationIgnored let cacheDir: URL
    @ObservationIgnored private var tasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private let defaults = UserDefaults.standard
    /// Downloads whose audio came from the base, i.e. the uncensored original.
    @ObservationIgnored private var fromBase: Set<String>

    static let cacheLimit: Int64 = 1 << 30

    init() {
        let fm = FileManager.default
        var dl = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("downloads", isDirectory: true)
        try? fm.createDirectory(at: dl, withIntermediateDirectories: true)
        var rv = URLResourceValues(); rv.isExcludedFromBackup = true
        try? dl.setResourceValues(rv)
        dlDir = dl
        cacheDir = fm.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("audio", isDirectory: true)
        try? fm.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        fromBase = Set(defaults.stringArray(forKey: "downloadsFromBase") ?? [])
        if let data = try? Data(contentsOf: dlDir.appendingPathComponent("index.json")),
           let list = try? JSONDecoder().decode([Track].self, from: data) {
            downloads = list.filter { fm.fileExists(atPath: file($0.id).path) }
        }
    }

    // MARK: Downloads
    /// The downloaded file: .mp3, or .flac / .m4a for a lossless one (AVFoundation tells the format by the name).
    func file(_ id: String) -> URL {
        for ext in ["flac", "m4a"] {
            let u = dlDir.appendingPathComponent("\(id).\(ext)")
            if FileManager.default.fileExists(atPath: u.path) { return u }
        }
        return dlDir.appendingPathComponent("\(id).mp3")
    }
    private func file(_ id: String, codec: String) -> URL { dlDir.appendingPathComponent("\(id).\(Self.ext(codec))") }
    nonisolated static func ext(_ codec: String) -> String { codec == "flac" ? "flac" : codec == "flac-mp4" ? "m4a" : "mp3" }
    private func removeFiles(_ id: String) { for ext in ["mp3", "flac", "m4a"] { try? FileManager.default.removeItem(at: dlDir.appendingPathComponent("\(id).\(ext)")) } }
    func isDownloaded(_ id: String) -> Bool { downloads.contains { $0.id == id } }
    func downloadedFile(_ id: String) -> URL? { isDownloaded(id) ? file(id) : nil }

    /// False for a base track whose file came from Yandex: Yandex's copy may be the censored one.
    func isOriginal(_ id: String) -> Bool { fromBase.contains(id) || app?.restore.inBase(id) != true }

    func download(_ t: Track) {
        guard !isDownloaded(t.id), tasks[t.id] == nil, t.playable else { return }
        states[t.id] = .running(0)
        tasks[t.id] = Task {
            defer { tasks[t.id] = nil }
            do {
                let base = try await fetch(t)
                guard !Task.isCancelled else { return }
                if base { fromBase.insert(t.id) } else { fromBase.remove(t.id) }
                defaults.set(Array(fromBase), forKey: "downloadsFromBase")
                downloads.removeAll { $0.id == t.id }
                downloads.insert(t, at: 0)
                saveIndex()
                states[t.id] = nil
            } catch {
                removeFiles(t.id)
                if !Task.isCancelled { states[t.id] = .failed(error.localizedDescription) }
            }
        }
    }

    func downloadAll(_ list: [Track]) {
        guard app?.account?.hasPlus == true || list.contains(where: { app?.restore.inBase($0.id) == true }) else {
            app?.show("Скачать можно треки из базы мода, треки Яндекса — с Плюсом"); return
        }
        list.filter(\.playable).forEach(download)
    }

    func remove(_ id: String) {
        tasks[id]?.cancel(); tasks[id] = nil
        removeFiles(id)
        fromBase.remove(id); defaults.set(Array(fromBase), forKey: "downloadsFromBase")
        downloads.removeAll { $0.id == id }
        saveIndex()
        states[id] = nil
    }

    func clearFailed(_ id: String) { if case .failed = states[id] { states[id] = nil } }

    var downloadsSize: Int64 { size(of: dlDir) }

    private func saveIndex() {
        if let data = try? JSONEncoder().encode(downloads) { try? data.write(to: dlDir.appendingPathComponent("index.json"), options: .atomic) }
    }

    /// Full audio only: the base's original for a base track, Yandex's full stream otherwise. True when it came from the base.
    private func fetch(_ t: Track) async throws -> Bool {
        guard let app else { throw ApiError(message: "Нет приложения") }
        await app.restore.ready()
        var failure: Error?
        if app.restore.inBase(t.id) {
            do {
                for url in try await app.restore.sources(t.id) {
                    do { removeFiles(t.id); try await save(url, to: file(t.id, codec: "mp3"), id: t.id); app.restore.reportSuccess(t.id); return true } catch { failure = error }
                }
            } catch { failure = error }
        }
        if t.available {
            do {
                let s = try await app.api.streamURL(t.id, quality: app.downloadQuality)
                if !s.preview { removeFiles(t.id); try await save(s.url, to: file(t.id, codec: s.codec), id: t.id, aesKey: s.aesKey); return false }
                failure = failure ?? ApiError(message: "Яндекс даёт только превью: нужен вход и Плюс")
            } catch { failure = failure ?? error }
        }
        throw failure ?? ApiError(message: "Трек недоступен")
    }

    private func save(_ url: URL, to dest: URL, id: String, aesKey: Data? = nil) async throws {
        let progress = ProgressRelay { [weak self] p in Task { @MainActor in if case .running = self?.states[id] { self?.states[id] = .running(p) } } }
        let (tmp, response) = try await URLSession.shared.download(from: url, delegate: progress)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw ApiError(message: "Файл недоступен (\((response as? HTTPURLResponse)?.statusCode ?? 0))")
        }
        let fm = FileManager.default
        try? fm.removeItem(at: dest)
        if let aesKey {
            // Yandex's encrypted FLAC is kept decrypted, like every other download.
            guard let ctr = AESCTR(key: aesKey) else { throw ApiError(message: "Не удалось расшифровать файл") }
            try ctr.update(try Data(contentsOf: tmp)).write(to: dest, options: .atomic)
            try? fm.removeItem(at: tmp)
        } else {
            try fm.moveItem(at: tmp, to: dest)
        }
    }

    // MARK: Cache
    func cachedFile(_ key: String) -> URL? {
        let u = cacheDir.appendingPathComponent(Self.fileName(key))
        guard FileManager.default.fileExists(atPath: u.path) else { return nil }
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: u.path)
        return u
    }

    /// Any cached quality of a Yandex track: offline, something is better than nothing.
    func anyCachedYandex(_ id: String) -> URL? {
        let prefix = Self.fileName("y:\(id):")
        let names = (try? FileManager.default.contentsOfDirectory(atPath: cacheDir.path)) ?? []
        return names.first { $0.hasPrefix(prefix.replacingOccurrences(of: ".mp3", with: "")) }.map { cacheDir.appendingPathComponent($0) }
    }

    /// "y:<id>:<kbps>" for an MP3, "y:<id>:flac" / "y:<id>:flac-mp4" for FLAC; the file is named for its format.
    nonisolated static func fileName(_ key: String) -> String {
        key.replacingOccurrences(of: ":", with: "_") + "." + ext(String(key.split(separator: ":").last ?? ""))
    }

    /// Keeps the cache under its limit, dropping the tracks played longest ago.
    nonisolated static func trim(_ dir: URL) {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey]
        guard var files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys) else { return }
        func info(_ u: URL) -> (Date, Int64) {
            let v = try? u.resourceValues(forKeys: Set(keys))
            return (v?.contentModificationDate ?? .distantPast, Int64(v?.fileSize ?? 0))
        }
        var total = files.reduce(Int64(0)) { $0 + info($1).1 }
        files.sort { info($0).0 < info($1).0 }
        for f in files where total > cacheLimit {
            total -= info(f).1
            try? fm.removeItem(at: f)
        }
    }

    var cacheSize: Int64 { size(of: cacheDir) }

    func clearCache() {
        let fm = FileManager.default
        for f in (try? fm.contentsOfDirectory(at: cacheDir, includingPropertiesForKeys: nil)) ?? [] { try? fm.removeItem(at: f) }
    }

    private func size(of dir: URL) -> Int64 {
        ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey])) ?? [])
            .filter { ["mp3", "flac", "m4a"].contains($0.pathExtension) }
            .reduce(0) { $0 + Int64((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
    }
}

func formatSize(_ bytes: Int64) -> String {
    if bytes >= 1 << 30 { return String(format: "%.1f ГБ", Double(bytes) / Double(1 << 30)) }
    if bytes >= 1 << 20 { return String(format: "%.0f МБ", Double(bytes) / Double(1 << 20)) }
    if bytes > 0 { return String(format: "%.0f КБ", Double(bytes) / 1024) }
    return "0 МБ"
}

private final class ProgressRelay: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    let onProgress: (Double) -> Void
    init(_ onProgress: @escaping (Double) -> Void) { self.onProgress = onProgress }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData _: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        if totalBytesExpectedToWrite > 0 { onProgress(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)) }
    }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}
}

/// Streams a remote track to AVPlayer and keeps a copy: when the whole file has come, it goes into the cache.
/// AVPlayer asks for byte ranges; they are answered from what has arrived so far, in order.
final class CachingLoader: NSObject, AVAssetResourceLoaderDelegate, URLSessionDataDelegate, @unchecked Sendable {
    static let scheme = "ymuc-cache"
    let remote: URL
    private let cacheFile: URL
    private let cacheDir: URL
    private let queue = DispatchQueue(label: "ymuc.cache-loader")
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var data = Data()
    private var expected: Int64 = -1
    private var contentType = UTType.mp3.identifier
    private var failure: Error?
    private var finished = false
    private var pending: [AVAssetResourceLoadingRequest] = []
    /// Set for an encrypted file: the bytes are decrypted as they come (the whole file comes in order from the start).
    private let decrypt: AESCTR?
    /// FLAC's type is known from the key; the server's MIME type is not trusted for it.
    private let fixedType: Bool

    /// The decryption keys of encrypted streams, by their URL (set when the link is fetched).
    nonisolated(unsafe) private static var keys: [URL: Data] = [:]
    private static let keysLock = NSLock()
    static func register(_ url: URL, aesKey: Data?) { guard let aesKey else { return }; keysLock.withLock { keys[url] = aesKey } }

    init(remote: URL, cacheKey: String, cacheDir: URL) {
        self.remote = remote
        self.cacheDir = cacheDir
        cacheFile = cacheDir.appendingPathComponent(AudioStore.fileName(cacheKey))
        decrypt = Self.keysLock.withLock { Self.keys[remote] }.flatMap { AESCTR(key: $0) }
        switch cacheFile.pathExtension {
        case "flac": contentType = "org.xiph.flac"; fixedType = true
        case "m4a": contentType = UTType.mpeg4Audio.identifier; fixedType = true
        default: fixedType = false
        }
    }

    /// The asset to play: its URL has the custom scheme, so every read comes through this loader.
    func asset() -> AVURLAsset {
        var c = URLComponents(url: remote, resolvingAgainstBaseURL: false)!
        c.scheme = Self.scheme
        let a = AVURLAsset(url: c.url!)
        a.resourceLoader.setDelegate(self, queue: queue)
        return a
    }

    func cancel() { queue.async { self.task?.cancel(); self.session?.invalidateAndCancel() } }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader, shouldWaitForLoadingOfRequestedResource req: AVAssetResourceLoadingRequest) -> Bool {
        pending.append(req)
        if task == nil {
            let s = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
            session = s
            task = s.dataTask(with: remote)
            task?.resume()
        }
        process()
        return true
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader, didCancel req: AVAssetResourceLoadingRequest) {
        pending.removeAll { $0 === req }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        queue.async {
            if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                self.failure = ApiError(message: "Файл недоступен (\(http.statusCode))")
                completionHandler(.cancel)
                self.process()
                return
            }
            self.expected = response.expectedContentLength
            let ext = self.remote.pathExtension.lowercased()
            if self.fixedType {}
            else if let mime = response.mimeType, mime.hasPrefix("audio/"), let t = UTType(mimeType: mime) { self.contentType = t.identifier }
            else if !ext.isEmpty, let t = UTType(filenameExtension: ext), t.conforms(to: .audio) { self.contentType = t.identifier }
            completionHandler(.allow)
            self.process()
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
        queue.async { self.data.append(self.decrypt?.update(chunk) ?? chunk); self.process() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        queue.async {
            self.finished = true
            if let error, self.failure == nil { self.failure = error }
            if self.failure == nil, self.expected <= 0 || Int64(self.data.count) == self.expected {
                self.expected = Int64(self.data.count)
                try? self.data.write(to: self.cacheFile, options: .atomic)
                AudioStore.trim(self.cacheDir)
            }
            self.process()
            session.finishTasksAndInvalidate()
        }
    }

    private func process() {
        pending.removeAll { req in
            if let failure { req.finishLoading(with: failure); return true }
            guard expected > 0 || finished else { return false }
            if let info = req.contentInformationRequest {
                info.contentType = contentType
                info.contentLength = expected > 0 ? expected : Int64(data.count)
                info.isByteRangeAccessSupported = true
            }
            guard let dr = req.dataRequest else { req.finishLoading(); return true }
            let start = Int(dr.currentOffset)
            let end = dr.requestsAllDataToEndOfResource ? Int(expected > 0 ? expected : Int64(data.count)) : Int(dr.requestedOffset) + dr.requestedLength
            if start < data.count {
                let upTo = min(data.count, end)
                if upTo > start { dr.respond(with: data.subdata(in: start..<upTo)) }
            }
            if Int(dr.currentOffset) >= end || (finished && Int(dr.currentOffset) >= data.count) { req.finishLoading(); return true }
            return false
        }
    }
}

/// AES-CTR with a zero nonce, the way Yandex encrypts its lossless files; fed in order from the file's start.
final class AESCTR: @unchecked Sendable {
    private var ref: CCCryptorRef?

    init?(key: Data) {
        let iv = [UInt8](repeating: 0, count: kCCBlockSizeAES128)
        let status = key.withUnsafeBytes { k in
            CCCryptorCreateWithMode(CCOperation(kCCEncrypt), CCMode(kCCModeCTR), CCAlgorithm(kCCAlgorithmAES), CCPadding(ccNoPadding),
                                    iv, k.baseAddress, key.count, nil, 0, 0, CCModeOptions(kCCModeOptionCTR_BE), &ref)
        }
        if status != kCCSuccess { return nil }
    }

    deinit { if let ref { CCCryptorRelease(ref) } }

    func update(_ input: Data) -> Data {
        guard let ref, !input.isEmpty else { return input }
        var out = Data(count: input.count)
        var moved = 0
        out.withUnsafeMutableBytes { o in input.withUnsafeBytes { i in
            _ = CCCryptorUpdate(ref, i.baseAddress, input.count, o.baseAddress, input.count, &moved)
        } }
        return out
    }
}
