import Foundation

/// Caramel-2 voice files on disk and their one-time download.
///
/// Weights: `ThinkOff/Caramel-2-8bit-iPhone` (Apache 2.0 model, Apache 2.0
/// conversion from Cloudy's `naklecha/caramel-2`). Pinned to a commit so the
/// download cannot drift. About 1.37 GB total, English only, two voices.
enum CaramelModel {

    static let displayName = "Caramel 2"
    static let downloadSizeLabel = "1.37 GB"

    /// Pinned Hugging Face commit for ThinkOff/Caramel-2-8bit-iPhone.
    static let repoCommit = "b5c60c0b4c4c425fd3e4c96c717ccb890068a781"
    static let baseURL = URL(string: "https://huggingface.co/ThinkOff/Caramel-2-8bit-iPhone/resolve/\(repoCommit)/")!

    struct RemoteAsset: Sendable {
        let name: String
        let expectedSize: Int64
    }

    /// Smallest files first so a failed download wastes little bandwidth.
    static let files: [RemoteAsset] = [
        RemoteAsset(name: "tokenizer.json", expectedSize: 3_676_772),
        RemoteAsset(name: "voices.safetensors", expectedSize: 1_789_343),
        RemoteAsset(name: "vocoder.safetensors", expectedSize: 182_957_428),
        RemoteAsset(name: "model.safetensors", expectedSize: 1_179_943_491),
    ]

    /// Application Support keeps the large voice cache out of the OS-purgeable
    /// Caches directory. macOS: ~/Library/Application Support/Caramel/…;
    /// iOS: <app container>/Library/Application Support/Caramel/….
    static var directory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base
            .appendingPathComponent("Caramel", isDirectory: true)
            .appendingPathComponent("caramel-2-8bit-iPhone", isDirectory: true)
    }

    static var isModelInstalled: Bool {
        files.allSatisfy { FileManager.default.fileExists(atPath: directory.appendingPathComponent($0.name).path) }
    }

    static func removeModel() throws {
        let fm = FileManager.default
        let dir = directory
        if fm.fileExists(atPath: dir.path) {
            try fm.removeItem(at: dir)
        }
    }

    /// Downloads every missing file with byte-level progress (0…1).
    /// Finished files are skipped; partial files are discarded on failure.
    static func install(progress: @escaping @Sendable (Double) -> Void) async throws {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let totalBytes = files.reduce(Int64(0)) { $0 + $1.expectedSize }
        let total = max(totalBytes, 1)
        var completedBytes: Int64 = 0

        for asset in files {
            let target = directory.appendingPathComponent(asset.name)
            if fm.fileExists(atPath: target.path) {
                completedBytes += asset.expectedSize
                progress(Double(completedBytes) / Double(total))
                continue
            }

            let part = target.appendingPathExtension("part")
            try? fm.removeItem(at: part)
            let base = completedBytes
            let expected = asset.expectedSize
            let url = baseURL.appendingPathComponent(asset.name)
            let downloader = CaramelFileDownload(partURL: part) { written in
                let done = Double(base + min(written, expected)) / Double(total)
                progress(min(0.999, done))
            }
            do {
                try await downloader.start(url: url)
            } catch {
                try? fm.removeItem(at: part)
                throw error
            }

            if fm.fileExists(atPath: target.path) { try fm.removeItem(at: target) }
            try fm.moveItem(at: part, to: target)
            completedBytes += asset.expectedSize
            progress(Double(completedBytes) / Double(total))
        }
    }
}

enum CaramelDJVoiceError: Error, LocalizedError {
    case modelNotInstalled
    case downloadFailed(String, Int)
    case downloadIncomplete(String, Int64, Int64)
    case initializationFailed(String)
    case synthesisFailed(String)

    var errorDescription: String? {
        switch self {
        case .modelNotInstalled:
            "Caramel 2 model is not downloaded. Open Settings → Voice → Caramel 2 → Download Model (1.37 GB)."
        case .downloadFailed(let name, let code):
            "Caramel download failed for \(name) (HTTP \(code))."
        case .downloadIncomplete(let name, let got, let expected):
            "Caramel download for \(name) stopped early (\(got) of \(expected) bytes)."
        case .initializationFailed(let why):
            "Caramel engine failed to load: \(why)"
        case .synthesisFailed(let why):
            "Caramel synthesis failed: \(why)"
        }
    }
}

/// One-file streaming download with progress callbacks. Writes into `<name>.part`
/// and resolves when the transfer finishes; the caller promotes it atomically.
private final class CaramelFileDownload: NSObject, URLSessionDataDelegate, @unchecked Sendable {

    private let partURL: URL
    private let onProgress: @Sendable (Int64) -> Void
    private let lock = NSLock()
    private var handle: FileHandle?
    private var continuation: CheckedContinuation<Void, Error>?
    private var session: URLSession?
    private var statusCode = 0
    private var expected: Int64 = -1
    private var written: Int64 = 0
    private var lastReported: Int64 = 0
    private var finished = false

    init(partURL: URL, onProgress: @escaping @Sendable (Int64) -> Void) {
        self.partURL = partURL
        self.onProgress = onProgress
    }

    func start(url: URL) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            lock.lock()
            continuation = cont
            lock.unlock()

            let config = URLSessionConfiguration.default
            config.timeoutIntervalForRequest = 300
            config.timeoutIntervalForResource = 7200
            config.waitsForConnectivity = true
            let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
            lock.lock()
            self.session = session
            lock.unlock()
            session.dataTask(with: url).resume()
        }
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        lock.lock()
        statusCode = code
        expected = response.expectedContentLength
        lock.unlock()

        if code == 200 {
            FileManager.default.createFile(atPath: partURL.path, contents: nil)
            let newHandle = try? FileHandle(forWritingTo: partURL)
            lock.lock()
            handle = newHandle
            lock.unlock()
            completionHandler(.allow)
        } else {
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        let writer = handle
        lock.unlock()
        do {
            try writer?.write(contentsOf: data)
            lock.lock()
            written += Int64(data.count)
            let snapshot = written
            // Throttle UI updates to roughly 200 per file.
            let step = max(expected / 200, 262_144)
            let done = expected > 0 && snapshot >= expected
            let report = done || snapshot - lastReported >= step
            if report { lastReported = snapshot }
            lock.unlock()
            if report { onProgress(snapshot) }
        } catch {
            finish(.failure(error))
            session.invalidateAndCancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let writer = handle
        handle = nil
        let code = statusCode
        let expectedBytes = expected
        let received = written
        lock.unlock()
        try? writer?.close()

        let name = task.currentRequest?.url?.lastPathComponent ?? partURL.lastPathComponent
        if let error {
            finish(.failure(error))
        } else if code != 200 {
            finish(.failure(CaramelDJVoiceError.downloadFailed(name, code)))
        } else if expectedBytes > 0 && received != expectedBytes {
            finish(.failure(CaramelDJVoiceError.downloadIncomplete(name, received, expectedBytes)))
        } else {
            finish(.success(()))
        }
        session.invalidateAndCancel()
    }

    private func finish(_ result: Result<Void, Error>) {
        lock.lock()
        guard let cont = continuation, !finished else {
            lock.unlock()
            return
        }
        finished = true
        continuation = nil
        lock.unlock()
        cont.resume(with: result)
    }
}
