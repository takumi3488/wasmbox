import Foundation
import Network
import Security
import Testing

@testable import wasmboxFeature

struct ArtifactDownloadTests {
  private let server: ArtifactHTTPSServer

  init() async throws { server = try await ArtifactHTTPSServer.start() }

  @Test func cancellationBeforeStartDoesNotHang() async {
    await #expect(throws: CancellationError.self) {
      try await Task {
        withUnsafeCurrentTask { $0?.cancel() }
        return try await server.resolve("/module")
      }.value
    }
  }

  @Test(arguments: [
    ("/slow-headers", ArtifactResolutionError.network("First response timeout")),
    ("/slow-body", ArtifactResolutionError.network("Read timeout")),
  ])
  func stalledTransferReportsItsPhase(path: String, error: ArtifactResolutionError) async {
    await #expect(throws: error) {
      try await server.resolve(
        path, timeouts: ArtifactDownloadTimeouts(firstResponse: 0.6, readIdle: 0.4, total: 4))
    }
  }

  @Test func currentIdleDeadlineOutlivesEarlierTimer() async throws {
    let artifact = try await server.resolve(
      "/trickle", timeouts: ArtifactDownloadTimeouts(firstResponse: 0.8, readIdle: 0.8, total: 4))
    let data = try Data(contentsOf: URL(fileURLWithPath: artifact.localPath))
    #expect(data == Data(repeating: 120, count: 48 * 1024))
  }

  @Test func redirectsDoNotWaitForBodyCompletionAndFiveHopsAreAllowed() async throws {
    let artifact = try await server.resolve(
      "/redirect/5",
      timeouts: ArtifactDownloadTimeouts(firstResponse: 1.5, readIdle: 0.4, total: 6))
    #expect(artifact.finalURL == server.url("/module"))
    #expect(artifact.contentHash == LocalArtifactResolver.sha256(Data("wasm".utf8)))
    await #expect(throws: ArtifactResolutionError.tooManyRedirects) {
      try await server.resolve("/redirect/6")
    }
    await #expect(throws: ArtifactResolutionError.insecureRedirect) {
      try await server.resolve("/downgrade")
    }
  }

  @Test func redirectsDoNotRenewTotalDeadline() async {
    await #expect(throws: ArtifactResolutionError.network("Total transfer timeout")) {
      try await server.resolve(
        "/slow-redirect/5",
        timeouts: ArtifactDownloadTimeouts(firstResponse: 2, readIdle: 2, total: 0.95))
    }
  }

  @Test func systemTrustRejectsSelfSignedCertificateUnlessOptedIn() async throws {
    // A matching host name rules out a name mismatch as the reason for rejection.
    do {
      _ = try await server.resolve("/module", allowInsecureTLS: false)
      Issue.record("System trust accepted an untrusted fixture certificate")
    } catch let error as ArtifactResolutionError {
      #expect(error != .network("First response timeout"))
      #expect(error != .network("Total transfer timeout"))
      guard case .network = error else {
        Issue.record("Unexpected error: \(error)")
        return
      }
    }
    let artifact = try await server.resolve("/module", allowInsecureTLS: true)
    #expect(try Data(contentsOf: URL(fileURLWithPath: artifact.localPath)) == Data("wasm".utf8))
  }
}

private final class ArtifactHTTPSServer: Sendable {
  private let listener: NWListener
  private let root: URL
  private let port: NWEndpoint.Port

  private init(listener: NWListener, root: URL, port: NWEndpoint.Port) {
    self.listener = listener
    self.root = root
    self.port = port
  }

  deinit {
    listener.cancel()
    try? FileManager.default.removeItem(at: root)
  }

  func url(_ path: String) -> String { "https://127.0.0.1:\(port.rawValue)\(path)" }

  func resolve(
    _ path: String, allowInsecureTLS: Bool = true,
    timeouts: ArtifactDownloadTimeouts = ArtifactDownloadTimeouts(
      firstResponse: 2, readIdle: 2, total: 6)
  ) async throws -> ResolvedArtifact {
    let resolver = LocalArtifactResolver(
      cache: ArtifactCache(rootURL: root.appendingPathComponent("cache")),
      downloadTimeouts: timeouts)
    return try await resolver.resolve(
      source: .wasm(WasmSpec(source: .httpsURL(url(path)), allowInsecureTLS: allowInsecureTLS)),
      updatePolicy: .refreshOnStart, pinnedArtifactID: nil, expectedHash: nil,
      allowInsecureTLS: allowInsecureTLS)
  }

  static func start() async throws -> ArtifactHTTPSServer {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    do {
      let tls = NWProtocolTLS.Options()
      sec_protocol_options_set_local_identity(tls.securityProtocolOptions, try identity(in: root))
      let parameters = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
      parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
      let listener = try NWListener(using: parameters)
      let queue = DispatchQueue(label: "wasmbox.tests.artifact-https")
      let (states, ready) = AsyncThrowingStream<Void, Error>.makeStream()
      listener.stateUpdateHandler = { state in
        switch state {
        case .ready:
          ready.yield(())
          ready.finish()
        case .failed(let error): ready.finish(throwing: error)
        case .cancelled: ready.finish()
        default: break
        }
      }
      listener.newConnectionHandler = { connection in
        connection.start(queue: queue)
        receiveRequest(connection, queue: queue)
      }
      listener.start(queue: queue)
      do {
        var iterator = states.makeAsyncIterator()
        _ = try await iterator.next()
        let port = try #require(listener.port)
        return ArtifactHTTPSServer(listener: listener, root: root, port: port)
      } catch {
        listener.cancel()
        throw error
      }
    } catch {
      try? FileManager.default.removeItem(at: root)
      throw error
    }
  }

  private static func identity(in root: URL) throws -> sec_identity_t {
    try openssl(
      in: root,
      [
        "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
        "-subj", "/CN=localhost", "-addext", "subjectAltName=IP:127.0.0.1",
        "-keyout", "key.pem", "-out", "cert.pem",
      ])
    try openssl(
      in: root,
      [
        "pkcs12", "-export", "-inkey", "key.pem", "-in", "cert.pem", "-out", "identity.p12",
        "-passout", "pass:fixture",
      ])
    let data = try Data(contentsOf: root.appendingPathComponent("identity.p12"))
    var items: CFArray?
    let status = SecPKCS12Import(
      data as CFData,
      [kSecImportExportPassphrase: "fixture", kSecImportToMemoryOnly: true] as CFDictionary,
      &items)
    guard status == errSecSuccess else { throw FixtureError.identity(status) }
    let entry = try #require((items as? [[String: Any]])?.first)
    let value = try #require(entry[kSecImportItemIdentity as String])
    return try #require(sec_identity_create(value as! SecIdentity))
  }

  private static func openssl(in root: URL, _ arguments: [String]) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
    process.currentDirectoryURL = root
    process.arguments = arguments
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
      throw FixtureError.openssl(arguments[0], process.terminationStatus)
    }
  }

  private static func receiveRequest(
    _ connection: NWConnection, queue: DispatchQueue, received: Data = Data()
  ) {
    connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, eof, error in
      var request = received
      if let data { request.append(data) }
      if request.range(of: Data("\r\n\r\n".utf8)) != nil {
        let path = String(decoding: request, as: UTF8.self).split(separator: " ").dropFirst().first
        send(response(String(path ?? ""))[...], on: connection, queue: queue)
      } else if !eof, error == nil {
        receiveRequest(connection, queue: queue, received: request)
      } else {
        connection.cancel()
      }
    }
  }

  private struct Part: Sendable {
    let delay: TimeInterval
    let bytes: Data

    init(_ delay: TimeInterval, _ text: String) {
      self.delay = delay
      bytes = Data(text.utf8)
    }
  }

  // CFNetwork can defer header callbacks until it receives initial body bytes.
  private static let bodyChunk = String(repeating: "x", count: 16 * 1024)

  private static func response(_ path: String) -> [Part] {
    func headers(_ length: Int) -> String {
      "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Length: \(length)\r\nConnection: close\r\n\r\n"
    }
    func redirect(_ location: String, delay: TimeInterval = 0) -> [Part] {
      [
        Part(
          delay,
          "HTTP/1.1 302 Found\r\nLocation: \(location)\r\nContent-Length: \(bodyChunk.utf8.count + 1)\r\nConnection: close\r\n\r\n"
            + bodyChunk
        ),
        Part(1.4, "x"),
      ]
    }
    if path == "/downgrade" { return redirect("http://127.0.0.1/module") }
    if path.hasPrefix("/redirect/") || path.hasPrefix("/slow-redirect/"),
      let count = Int(path.split(separator: "/").last ?? "")
    {
      let prefix = path.hasPrefix("/slow-") ? "/slow-redirect/" : "/redirect/"
      return redirect(
        count <= 1 ? "/module" : "\(prefix)\(count - 1)", delay: prefix == "/redirect/" ? 0 : 0.4)
    }
    switch path {
    case "/slow-headers": return [Part(1.4, headers(4) + "wasm")]
    case "/slow-body":
      return [Part(0, headers(bodyChunk.utf8.count + 1) + bodyChunk), Part(1.4, "x")]
    case "/trickle":
      return [
        Part(0, headers(3 * bodyChunk.utf8.count) + bodyChunk),
        Part(0.55, bodyChunk), Part(0.55, bodyChunk),
      ]
    default: return [Part(0, headers(4) + "wasm")]
    }
  }

  private static func send(
    _ parts: ArraySlice<Part>, on connection: NWConnection, queue: DispatchQueue
  ) {
    guard let part = parts.first else {
      connection.cancel()
      return
    }
    queue.asyncAfter(deadline: .now() + part.delay) {
      connection.send(
        content: part.bytes,
        completion: .contentProcessed { error in
          if error == nil {
            send(parts.dropFirst(), on: connection, queue: queue)
          } else {
            connection.cancel()
          }
        })
    }
  }

  private enum FixtureError: Error {
    case identity(OSStatus)
    case openssl(String, Int32)
  }
}
