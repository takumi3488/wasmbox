import CryptoKit
import Foundation

public enum ArtifactResolutionError: Error, Equatable, LocalizedError, Sendable {
  case unsupportedSource
  case sourceNotFound(String)
  case cacheMiss(String)
  case hashMismatch(expected: String, actual: String)
  case invalidURL(String)
  case insecureRedirect
  case tooManyRedirects
  case network(String)

  public var errorDescription: String? {
    switch self {
    case .unsupportedSource: "Artifact source is not supported"
    case .sourceNotFound(let source): "Artifact source not found: \(source)"
    case .cacheMiss(let hash): "Pinned artifact is missing from cache: \(hash)"
    case .hashMismatch(let expected, let actual):
      "Artifact hash mismatch: expected \(expected), got \(actual)"
    case .invalidURL(let url): "Invalid HTTPS URL: \(url)"
    case .insecureRedirect: "HTTPS to HTTP redirects are not allowed"
    case .tooManyRedirects: "Artifact redirect limit exceeded"
    case .network(let message): "Artifact download failed: \(message)"
    }
  }
}

public protocol ArtifactResolver: Sendable {
  func resolve(
    source: WorkloadSpec,
    updatePolicy: ArtifactUpdatePolicy,
    pinnedArtifactID: String?,
    expectedHash: String?,
    allowInsecureTLS: Bool
  ) async throws -> ResolvedArtifact
}

public actor ArtifactCache {
  public let rootURL: URL
  private let fileManager: FileManager

  public init(rootURL: URL? = nil, fileManager: FileManager = .default) {
    self.fileManager = fileManager
    if let rootURL {
      self.rootURL = rootURL
    } else {
      let applicationSupport =
        fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        ?? fileManager.temporaryDirectory
      self.rootURL = applicationSupport.appendingPathComponent(
        "wasmbox/artifacts", isDirectory: true)
    }
  }

  public func prepare() throws {
    try fileManager.createDirectory(at: rootURL, withIntermediateDirectories: true)
  }

  public func url(for hash: String) -> URL { rootURL.appendingPathComponent(hash) }

  public func contains(_ hash: String) -> Bool {
    fileManager.fileExists(atPath: url(for: hash).path)
  }

  public func store(data: Data, hash: String) throws -> URL {
    try prepare()
    let destination = url(for: hash)
    if !fileManager.fileExists(atPath: destination.path) {
      try data.write(to: destination, options: .atomic)
    }
    return destination
  }

  public func removeUnreferenced(keeping hashes: Set<String>) throws -> [String] {
    try prepare()
    let entries = try fileManager.contentsOfDirectory(at: rootURL, includingPropertiesForKeys: nil)
    var removed: [String] = []
    for entry in entries where !hashes.contains(entry.lastPathComponent) {
      try fileManager.removeItem(at: entry)
      removed.append(entry.lastPathComponent)
    }
    return removed.sorted()
  }
}

struct ArtifactDownloadTimeouts: Sendable {
  var firstResponse: TimeInterval = 10
  var readIdle: TimeInterval = 30
  var total: TimeInterval = 600
}

public struct LocalArtifactResolver: ArtifactResolver, @unchecked Sendable {
  public let cache: ArtifactCache
  private let fileManager: FileManager
  private let containerExecutableURL: URL
  private let downloadTimeouts: ArtifactDownloadTimeouts

  public init(
    cache: ArtifactCache = ArtifactCache(),
    fileManager: FileManager = .default,
    containerExecutableURL: URL = AppleContainerRuntimeAdapter.defaultExecutableURL
  ) {
    self.init(
      cache: cache, fileManager: fileManager, containerExecutableURL: containerExecutableURL,
      downloadTimeouts: ArtifactDownloadTimeouts())
  }

  init(
    cache: ArtifactCache,
    fileManager: FileManager = .default,
    containerExecutableURL: URL = AppleContainerRuntimeAdapter.defaultExecutableURL,
    downloadTimeouts: ArtifactDownloadTimeouts
  ) {
    self.cache = cache
    self.fileManager = fileManager
    self.containerExecutableURL = containerExecutableURL
    self.downloadTimeouts = downloadTimeouts
  }

  public func resolve(
    source: WorkloadSpec,
    updatePolicy: ArtifactUpdatePolicy,
    pinnedArtifactID: String?,
    expectedHash: String?,
    allowInsecureTLS: Bool
  ) async throws -> ResolvedArtifact {
    switch source {
    case .container(let spec):
      return try await resolveContainer(
        image: spec.imageReference,
        policy: updatePolicy,
        pinnedArtifactID: pinnedArtifactID,
        expectedHash: expectedHash)
    case .wasm(let wasm):
      switch wasm.source {
      case .localPath(let path):
        return try await resolveLocal(
          path: path,
          source: wasm.source.rawValue,
          policy: updatePolicy,
          pinnedArtifactID: pinnedArtifactID,
          expectedHash: expectedHash ?? wasm.expectedSHA256
        )
      case .httpsURL(let url):
        return try await resolveRemote(
          url: url,
          policy: updatePolicy,
          pinnedArtifactID: pinnedArtifactID,
          expectedHash: expectedHash ?? wasm.expectedSHA256,
          allowInsecureTLS: allowInsecureTLS || wasm.allowInsecureTLS
        )
      }
    }
  }
  private func resolveContainer(
    image: String,
    policy: ArtifactUpdatePolicy,
    pinnedArtifactID: String?,
    expectedHash: String?
  ) async throws -> ResolvedArtifact {
    let reference: String
    if policy == .pinned, let pinnedArtifactID {
      let pinned = Self.normalizedHash(pinnedArtifactID)
      let repository = image.split(separator: "@", maxSplits: 1).first.map(String.init) ?? image
      reference = "\(repository)@sha256:\(pinned)"
    } else {
      reference = image
    }
    if policy == .refreshOnStart || pinnedArtifactID == nil { try await pullContainer(image) }
    let digest = try await inspectContainer(reference)
    if let pinnedArtifactID {
      let pinned = Self.normalizedHash(pinnedArtifactID)
      if pinned.caseInsensitiveCompare(digest) != .orderedSame {
        throw ArtifactResolutionError.hashMismatch(expected: pinnedArtifactID, actual: digest)
      }
    }
    if let expectedHash,
      Self.normalizedHash(expectedHash).caseInsensitiveCompare(digest) != .orderedSame
    {
      throw ArtifactResolutionError.hashMismatch(expected: expectedHash, actual: digest)
    }
    return ResolvedArtifact(
      id: digest, source: image, contentHash: digest, localPath: image)
  }

  private func pullContainer(_ image: String) async throws {
    guard fileManager.isExecutableFile(atPath: containerExecutableURL.path) else {
      throw ArtifactResolutionError.unsupportedSource
    }
    let process = Process()
    process.executableURL = containerExecutableURL
    process.arguments = ["image", "pull", image]
    process.environment = [:]
    let output = Pipe()
    process.standardOutput = output
    process.standardError = output
    do {
      try process.run()
      let data = output.fileHandleForReading.readDataToEndOfFile()
      process.waitUntilExit()
      guard process.terminationStatus == 0 else {
        throw ArtifactResolutionError.network(
          String(data: data, encoding: .utf8) ?? "container image pull failed")
      }
    } catch let error as ArtifactResolutionError {
      throw error
    } catch {
      throw ArtifactResolutionError.network(error.localizedDescription)
    }
  }

  private func inspectContainer(_ image: String) async throws -> String {
    guard fileManager.isExecutableFile(atPath: containerExecutableURL.path) else {
      throw ArtifactResolutionError.unsupportedSource
    }
    let process = Process()
    process.executableURL = containerExecutableURL
    process.arguments = ["image", "inspect", image]
    process.environment = [:]
    let output = Pipe()
    process.standardOutput = output
    process.standardError = output
    do {
      try process.run()
      let data = output.fileHandleForReading.readDataToEndOfFile()
      process.waitUntilExit()
      guard process.terminationStatus == 0 else {
        throw ArtifactResolutionError.network(
          String(data: data, encoding: .utf8) ?? "container image inspect failed")
      }
      guard let json = try? JSONSerialization.jsonObject(with: data),
        let rawDigest = Self.findDigest(in: json)
      else {
        throw ArtifactResolutionError.network("container image digest was not returned")
      }
      let digest = rawDigest.hasPrefix("sha256:") ? String(rawDigest.dropFirst(7)) : rawDigest
      guard ConfigurationValidator.isSHA256(digest) else {
        throw ArtifactResolutionError.network("container image digest is invalid")
      }
      return digest
    } catch let error as ArtifactResolutionError {
      throw error
    } catch {
      throw ArtifactResolutionError.network(error.localizedDescription)
    }
  }

  private static func findDigest(in value: Any) -> String? {
    if let dictionary = value as? [String: Any] {
      if let configuration = dictionary["configuration"] as? [String: Any],
        let descriptor = configuration["descriptor"] as? [String: Any],
        let digest = descriptor["digest"] as? String
      {
        return digest
      }
      for key in ["digest", "id"] {
        if let digest = dictionary[key] as? String, digest.contains("sha256") {
          return digest
        }
      }
      for child in dictionary.values {
        if let digest = findDigest(in: child) { return digest }
      }
    } else if let array = value as? [Any] {
      for child in array {
        if let digest = findDigest(in: child) { return digest }
      }
    }
    return nil
  }

  private func resolveLocal(
    path: String,
    source: String,
    policy: ArtifactUpdatePolicy,
    pinnedArtifactID: String?,
    expectedHash: String?
  ) async throws -> ResolvedArtifact {
    if policy == .pinned, let pinnedArtifactID {
      let pinned = Self.normalizedHash(pinnedArtifactID)
      guard await cache.contains(pinned) else {
        throw ArtifactResolutionError.cacheMiss(pinnedArtifactID)
      }
      let url = await cache.url(for: pinned)
      let data: Data
      do { data = try Data(contentsOf: url, options: .mappedIfSafe) } catch {
        throw ArtifactResolutionError.cacheMiss(pinnedArtifactID)
      }
      let actual = Self.sha256(data)
      guard actual.caseInsensitiveCompare(pinned) == .orderedSame else {
        throw ArtifactResolutionError.hashMismatch(expected: pinnedArtifactID, actual: actual)
      }
      if let expectedHash,
        Self.normalizedHash(expectedHash).caseInsensitiveCompare(actual) != .orderedSame
      {
        throw ArtifactResolutionError.hashMismatch(expected: expectedHash, actual: actual)
      }
      return ResolvedArtifact(
        id: pinned, source: source, contentHash: actual, localPath: url.path)
    }
    guard fileManager.fileExists(atPath: path), fileManager.isReadableFile(atPath: path) else {
      throw ArtifactResolutionError.sourceNotFound(path)
    }
    let data: Data
    do { data = try Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe) } catch {
      throw ArtifactResolutionError.network(error.localizedDescription)
    }
    let hash = Self.sha256(data)
    if let expectedHash,
      Self.normalizedHash(expectedHash).caseInsensitiveCompare(hash) != .orderedSame
    {
      throw ArtifactResolutionError.hashMismatch(expected: expectedHash, actual: hash)
    }
    let destination = try await cache.store(data: data, hash: hash)
    return ResolvedArtifact(
      id: hash, source: source, contentHash: hash, localPath: destination.path)
  }

  private func resolveRemote(
    url: String,
    policy: ArtifactUpdatePolicy,
    pinnedArtifactID: String?,
    expectedHash: String?,
    allowInsecureTLS: Bool
  ) async throws -> ResolvedArtifact {
    if policy == .pinned, let pinnedArtifactID {
      let pinned = Self.normalizedHash(pinnedArtifactID)
      guard await cache.contains(pinned) else {
        throw ArtifactResolutionError.cacheMiss(pinnedArtifactID)
      }
      let path = await cache.url(for: pinned).path
      let data: Data
      do { data = try Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe) } catch {
        throw ArtifactResolutionError.cacheMiss(pinnedArtifactID)
      }
      let actual = Self.sha256(data)
      guard actual.caseInsensitiveCompare(pinned) == .orderedSame else {
        throw ArtifactResolutionError.hashMismatch(expected: pinnedArtifactID, actual: actual)
      }
      if let expectedHash,
        Self.normalizedHash(expectedHash).caseInsensitiveCompare(actual) != .orderedSame
      {
        throw ArtifactResolutionError.hashMismatch(expected: expectedHash, actual: actual)
      }
      return ResolvedArtifact(
        id: pinned, source: url, contentHash: actual, localPath: path, finalURL: url)
    }
    guard var currentURL = URL(string: url), currentURL.scheme?.lowercased() == "https" else {
      throw ArtifactResolutionError.invalidURL(url)
    }
    var redirects = 0
    let data: Data
    var finalURL = currentURL
    let totalDeadline = DispatchTime.now() + downloadTimeouts.total
    while true {
      do {
        let (downloaded, http) = try await ArtifactDownloadClient(
          allowInsecureTLS: allowInsecureTLS, timeouts: downloadTimeouts,
          totalDeadline: totalDeadline
        ).download(currentURL)
        if let location = http.artifactRedirectLocation {
          guard let redirected = URL(string: location, relativeTo: currentURL)?.absoluteURL else {
            throw ArtifactResolutionError.invalidURL(location)
          }
          guard redirected.scheme?.lowercased() == "https" else {
            throw ArtifactResolutionError.insecureRedirect
          }
          redirects += 1
          guard redirects <= 5 else { throw ArtifactResolutionError.tooManyRedirects }
          currentURL = redirected
          continue
        }
        data = downloaded
        finalURL = http.url ?? currentURL
        break
      } catch is CancellationError {
        throw CancellationError()
      } catch let error as ArtifactResolutionError {
        throw error
      } catch {
        throw ArtifactResolutionError.network(error.localizedDescription)
      }
    }
    let hash = Self.sha256(data)
    if let expectedHash,
      Self.normalizedHash(expectedHash).caseInsensitiveCompare(hash) != .orderedSame
    {
      throw ArtifactResolutionError.hashMismatch(expected: expectedHash, actual: hash)
    }
    let destination = try await cache.store(data: data, hash: hash)
    return ResolvedArtifact(
      id: hash,
      source: url,
      contentHash: hash,
      localPath: destination.path,
      finalURL: finalURL.absoluteString
    )
  }

  private static func normalizedHash(_ value: String) -> String {
    value.lowercased().hasPrefix("sha256:") ? String(value.dropFirst(7)) : value
  }

  public static func sha256(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
  }
}

public struct InMemoryArtifactResolver: ArtifactResolver, Sendable {
  public var artifacts: [String: ResolvedArtifact]
  public var error: ArtifactResolutionError?

  public init(artifacts: [String: ResolvedArtifact] = [:], error: ArtifactResolutionError? = nil) {
    self.artifacts = artifacts
    self.error = error
  }

  public func resolve(
    source: WorkloadSpec,
    updatePolicy: ArtifactUpdatePolicy,
    pinnedArtifactID: String?,
    expectedHash: String?,
    allowInsecureTLS: Bool
  ) async throws -> ResolvedArtifact {
    if let error { throw error }
    let key: String
    switch source {
    case .container(let spec): key = spec.imageReference
    case .wasm(let spec): key = spec.source.rawValue
    }
    let artifact: ResolvedArtifact
    if updatePolicy == .pinned, let pinnedArtifactID {
      let normalizedPinned = Self.normalizedHash(pinnedArtifactID)
      guard
        let pinned = artifacts.first(where: {
          Self.normalizedHash($0.key).caseInsensitiveCompare(normalizedPinned) == .orderedSame
        })?.value
      else {
        throw ArtifactResolutionError.cacheMiss(pinnedArtifactID)
      }
      artifact = pinned
    } else {
      guard let resolved = artifacts[key] else {
        throw ArtifactResolutionError.sourceNotFound(key)
      }
      artifact = resolved
    }
    if let expectedHash,
      Self.normalizedHash(expectedHash).caseInsensitiveCompare(
        Self.normalizedHash(artifact.contentHash)
      ) != .orderedSame
    {
      throw ArtifactResolutionError.hashMismatch(
        expected: expectedHash, actual: artifact.contentHash)
    }
    return artifact
  }

  private static func normalizedHash(_ value: String) -> String {
    value.lowercased().hasPrefix("sha256:") ? String(value.dropFirst(7)) : value
  }
}

extension HTTPURLResponse {
  fileprivate var artifactRedirectLocation: String? {
    (300...399).contains(statusCode) ? value(forHTTPHeaderField: "Location") : nil
  }
}

private final class ArtifactDownloadClient: NSObject, URLSessionDataDelegate, @unchecked Sendable {
  private let allowInsecureTLS: Bool
  private let timeouts: ArtifactDownloadTimeouts
  private let totalDeadline: DispatchTime

  // Start, cancellation, timer and delegate callbacks all run on this queue.
  private let queue = DispatchQueue(label: "wasmbox.artifact-download")
  private var continuation: CheckedContinuation<(Data, HTTPURLResponse), Error>?
  private var session: URLSession?
  private var timer: DispatchSourceTimer?
  private var phaseDeadline: DispatchTime = .distantFuture
  private var response: HTTPURLResponse?
  private var data = Data()
  private var finished = false

  init(
    allowInsecureTLS: Bool, timeouts: ArtifactDownloadTimeouts, totalDeadline: DispatchTime
  ) {
    self.allowInsecureTLS = allowInsecureTLS
    self.timeouts = timeouts
    self.totalDeadline = totalDeadline
  }

  func download(_ url: URL) async throws -> (Data, HTTPURLResponse) {
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        queue.async { self.start(url, continuation: continuation) }
      }
    } onCancel: {
      queue.async { self.finish(.failure(CancellationError())) }
    }
  }

  private func start(
    _ url: URL, continuation: CheckedContinuation<(Data, HTTPURLResponse), Error>
  ) {
    guard !finished else {
      continuation.resume(throwing: CancellationError())
      return
    }
    self.continuation = continuation
    phaseDeadline = .now() + timeouts.firstResponse
    guard beforeDeadline() else { return }

    let configuration = URLSessionConfiguration.ephemeral
    configuration.timeoutIntervalForRequest = timeouts.total
    configuration.timeoutIntervalForResource = timeouts.total
    let delegateQueue = OperationQueue()
    delegateQueue.maxConcurrentOperationCount = 1
    delegateQueue.underlyingQueue = queue
    let session = URLSession(
      configuration: configuration, delegate: self, delegateQueue: delegateQueue)
    self.session = session

    let timer = DispatchSource.makeTimerSource(queue: queue)
    timer.setEventHandler { [weak self] in
      guard let self, self.beforeDeadline() else { return }
      self.armTimer()
    }
    self.timer = timer
    armTimer()
    timer.activate()
    if beforeDeadline() { session.dataTask(with: URLRequest(url: url)).resume() }
  }

  private func armTimer() {
    timer?.schedule(deadline: min(totalDeadline, phaseDeadline))
  }

  private func beforeDeadline() -> Bool {
    guard !finished else { return false }
    let now = DispatchTime.now()
    let message: String
    if now >= totalDeadline {
      message = "Total transfer timeout"
    } else if now >= phaseDeadline {
      message = response == nil ? "First response timeout" : "Read timeout"
    } else {
      return true
    }
    finish(.failure(ArtifactResolutionError.network(message)))
    return false
  }

  private func finish(_ result: Result<(Data, HTTPURLResponse), Error>) {
    guard !finished else { return }
    finished = true
    timer?.cancel()
    timer = nil
    session?.invalidateAndCancel()
    session = nil
    data = Data()
    continuation?.resume(with: result)
    continuation = nil
  }

  func urlSession(
    _ session: URLSession,
    dataTask: URLSessionDataTask,
    didReceive response: URLResponse,
    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
  ) {
    guard beforeDeadline() else {
      completionHandler(.cancel)
      return
    }
    guard let http = response as? HTTPURLResponse else {
      completionHandler(.cancel)
      finish(.failure(ArtifactResolutionError.network("Non-HTTP response")))
      return
    }
    if http.artifactRedirectLocation != nil {
      completionHandler(.cancel)
      finish(.success((Data(), http)))
      return
    }
    guard (200...299).contains(http.statusCode) else {
      completionHandler(.cancel)
      finish(.failure(ArtifactResolutionError.network("HTTP \(http.statusCode)")))
      return
    }
    self.response = http
    phaseDeadline = .now() + timeouts.readIdle
    armTimer()
    completionHandler(.allow)
  }

  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    guard beforeDeadline() else { return }
    phaseDeadline = .now() + timeouts.readIdle
    self.data.append(data)
  }

  func urlSession(
    _ session: URLSession,
    task: URLSessionTask,
    didCompleteWithError error: Error?
  ) {
    guard beforeDeadline() else { return }
    if let error {
      finish(.failure(error))
      return
    }
    guard let response else {
      finish(.failure(ArtifactResolutionError.network("Missing HTTP response")))
      return
    }
    finish(.success((data, response)))
  }

  func urlSession(
    _ session: URLSession,
    didReceive challenge: URLAuthenticationChallenge,
    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
  ) {
    guard beforeDeadline() else {
      completionHandler(.cancelAuthenticationChallenge, nil)
      return
    }
    guard allowInsecureTLS, let trust = challenge.protectionSpace.serverTrust else {
      completionHandler(.performDefaultHandling, nil)
      return
    }
    completionHandler(.useCredential, URLCredential(trust: trust))
  }

  func urlSession(
    _ session: URLSession,
    task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest,
    completionHandler: @escaping (URLRequest?) -> Void
  ) {
    completionHandler(nil)
    if beforeDeadline(), response.artifactRedirectLocation != nil {
      finish(.success((Data(), response)))
    }
  }
}
