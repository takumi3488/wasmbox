import Darwin
import Foundation
import Testing

@testable import wasmboxFeature

/// Runs only where the Wasmtime C API is installed (see README "Test Structure").
@Suite(.enabled(if: RuntimeIntegration.wasmtimeInstalled))
struct WasmtimeIntegrationTests {
  private let adapter = WasmtimeRuntimeAdapter()

  @Test func loadsCAPI() async {
    guard case .available = await adapter.checkAvailability() else {
      Issue.record("Wasmtime C API should be available")
      return
    }
  }

  @Test func runsStartAndCapturesStdout() async throws {
    let result = try await runFixture(["hello"])
    #expect(result.exitCode == 0)
    #expect(result.logs.stdout == "hello from wasm\n")
  }

  @Test func passesArgumentsAfterModulePath() async throws {
    let result = try await runFixture(["args", "one", "two words"])
    #expect(result.exitCode == 0)
    #expect(result.logs.stdout == "one,two words\n")
  }

  @Test func passesOnlyWorkloadEnvironment() async throws {
    let workload = try await runFixture(
      ["env", "WASMBOX_FIXTURE"], environment: ["WASMBOX_FIXTURE": "from-workload"])
    #expect(workload.logs.stdout == "from-workload\n")
    let host = try await runFixture(["env", "HOME"])
    #expect(host.logs.stdout == "\n")
  }

  @Test func capturesStderrSeparately() async throws {
    let result = try await runFixture(["stderr", "to-stderr"])
    #expect(result.logs.stdout.isEmpty)
    #expect(result.logs.stderr == "to-stderr\n")
  }

  @Test func reportsGuestExitCode() async throws {
    let result = try await runFixture(["exit", "7"])
    #expect(result.exitCode == 7)
  }

  @Test func keepsExitCodeForEveryInspectAfterFinish() async throws {
    let (process, _) = try await startFixture(["exit", "5"])
    try await RuntimeIntegration.waitUntil {
      try await adapter.inspect(runtimeName: process.runtimeName).state == .stopped
    }
    let again = try await adapter.inspect(runtimeName: process.runtimeName)
    #expect(again.state == .stopped)
    #expect(again.exitCode == 5)
  }

  @Test func preopenReadOnlyAllowsReadsAndRejectsWrites() async throws {
    let directory = try RuntimeIntegration.temporaryDirectory()
    try "preopened\n".write(
      to: directory.appendingPathComponent("in.txt"), atomically: true, encoding: .utf8)
    let preopen = Mount(hostPath: directory.path, guestPath: "/data", accessMode: .readOnly)

    let read = try await runFixture(["read", "/data/in.txt"], preopens: [preopen])
    #expect(read.exitCode == 0)
    #expect(read.logs.stdout == "preopened\n")

    let write = try await runFixture(["write", "/data/out.txt", "x"], preopens: [preopen])
    #expect(write.exitCode == 3)
    #expect(
      !FileManager.default.fileExists(atPath: directory.appendingPathComponent("out.txt").path))
  }

  @Test func preopenReadWriteAllowsWrites() async throws {
    let directory = try RuntimeIntegration.temporaryDirectory()
    let preopen = Mount(hostPath: directory.path, guestPath: "/data", accessMode: .readWrite)

    let result = try await runFixture(["write", "/data/out.txt", "written"], preopens: [preopen])
    #expect(result.exitCode == 0)
    #expect(
      try String(contentsOf: directory.appendingPathComponent("out.txt"), encoding: .utf8)
        == "written")
  }

  @Test func stopInterruptsRunningModule() async throws {
    let (process, _) = try await startFixture(["spin"])
    try await RuntimeIntegration.waitUntil {
      try await adapter.logs(process).stdout.contains("spinning")
    }
    #expect(try await adapter.inspect(runtimeName: process.runtimeName).state == .running)

    // stop throws unless the guest stopped within the policy timeout.
    try await adapter.stop(process, policy: StopPolicy(timeout: 5))
    #expect(try await adapter.listManagedProcesses().isEmpty)
  }

  @Test func stopReleasesRunThatAlreadyFinished() async throws {
    let (process, _) = try await startFixture(["exit", "5"])
    try await RuntimeIntegration.waitUntil {
      try await adapter.inspect(runtimeName: process.runtimeName).state == .stopped
    }
    try await adapter.stop(process, policy: StopPolicy(timeout: 1))
    #expect(try await adapter.inspect(runtimeName: process.runtimeName).exitCode == nil)
  }

  @Test func stopWorkloadInterruptsGuestWithinStopTimeout() async throws {
    let module = try Self.fixtureURL()
    let artifact = ResolvedArtifact(
      id: "wasi-fixture", source: module.path, contentHash: "wasi-fixture",
      localPath: module.path)
    let service = WorkloadService(
      runtime: adapter, resolver: InMemoryArtifactResolver(artifacts: [module.path: artifact]))
    let workload = try await service.createWorkload(
      name: "spin",
      revision: WorkloadRevision(
        spec: .wasm(WasmSpec(source: .localPath(module.path))), executionMode: .alwaysOn,
        arguments: ["spin"], stopPolicy: StopPolicy(signal: .sigint, timeout: 2)))
    let run = try await service.startWorkload(id: workload.id)
    #expect(run.state == .running)

    try await service.stopWorkload(id: workload.id)

    let stopped = try #require(
      try await service.runs(workloadID: workload.id).first { $0.id == run.id })
    #expect(stopped.state == .terminated)
    #expect(stopped.terminationReason == .stoppedByUser)
    #expect(try await adapter.listManagedProcesses().isEmpty)
  }

  @Test func healthCheckTracksHostServiceAndStopsGuestWhenItGoesAway() async throws {
    let module = try Self.fixtureURL()
    let artifact = ResolvedArtifact(
      id: "wasi-fixture", source: module.path, contentHash: "wasi-fixture",
      localPath: module.path)
    let service = WorkloadService(
      runtime: adapter, resolver: InMemoryArtifactResolver(artifacts: [module.path: artifact]))
    let listener = try RuntimeIntegration.TCPListener()
    var revision = WorkloadRevision(
      spec: .wasm(WasmSpec(source: .localPath(module.path))), executionMode: .alwaysOn,
      arguments: ["spin"],
      healthCheck: HealthCheck(
        kind: .tcp(host: "127.0.0.1", port: listener.port), failureThreshold: 1))
    revision.restartPolicy.maxRestartAttempts = 0
    let workload = try await service.createWorkload(name: "health", revision: revision)
    let run = try await service.startWorkload(id: workload.id)
    let started = try #require(run.startedTime)

    // Inside the default 10 s startPeriod: a passing probe already means Healthy.
    try await service.poll(at: started.addingTimeInterval(1))
    #expect(try await service.status(workloadID: workload.id).health == .healthy)

    listener.close()
    try await service.poll(at: started.addingTimeInterval(2))

    let stopped = try #require(
      try await service.runs(workloadID: workload.id).first { $0.id == run.id })
    #expect(stopped.terminationReason == .abnormalKill)
    #expect(try await adapter.listManagedProcesses().isEmpty)
  }

  @Test func recoveryFinishesRunLostWithEarlierAppSession() async throws {
    let module = try Self.fixtureURL()
    let store = InMemoryStore()
    let service = WorkloadService(store: store, runtime: adapter)
    let workload = try await service.createWorkload(
      name: "lost",
      revision: WorkloadRevision(spec: .wasm(WasmSpec(source: .localPath(module.path)))))
    var lost = Run(workloadID: workload.id, trigger: .manual, resolvedSource: module.path)
    lost.adopt(processID: "previous-session")
    try await store.saveRun(lost)

    await service.recoverRuntimeState()

    let recovered = try #require(
      try await service.runs(workloadID: workload.id).first { $0.id == lost.id })
    #expect(recovered.state.isTerminal)
  }

  private static func fixtureURL() throws -> URL {
    try #require(Bundle.module.url(forResource: "wasi-fixture", withExtension: "wasm"))
  }

  private func startFixture(
    _ arguments: [String], environment: [String: String] = [:], preopens: [Mount] = []
  ) async throws -> (RuntimeProcess, Run) {
    let module = try Self.fixtureURL()
    let revision = WorkloadRevision(
      spec: .wasm(WasmSpec(source: .localPath(module.path), preopens: preopens)),
      arguments: arguments)
    let run = Run(workloadID: UUID(), trigger: .manual, resolvedSource: module.path)
    let artifact = ResolvedArtifact(
      id: "wasi-fixture", source: module.path, contentHash: "wasi-fixture",
      localPath: module.path)
    let process = try await adapter.start(
      run: run, revision: revision, artifact: artifact, environment: environment)
    return (process, run)
  }

  private func runFixture(
    _ arguments: [String], environment: [String: String] = [:], preopens: [Mount] = []
  ) async throws -> (exitCode: Int32?, logs: RuntimeLogs) {
    let (process, _) = try await startFixture(
      arguments, environment: environment, preopens: preopens)
    var inspection = RuntimeInspection(runtimeName: process.runtimeName, state: .running)
    try await RuntimeIntegration.waitUntil {
      inspection = try await adapter.inspect(runtimeName: process.runtimeName)
      return inspection.state == .stopped
    }
    return (inspection.exitCode, try await adapter.logs(process))
  }
}

/// Runs only where Apple `container` is available (installed, `container system start` done)
/// and the host supports virtualization.
@Suite(
  .enabled {
    guard RuntimeIntegration.virtualizationSupported,
      case .available = await AppleContainerRuntimeAdapter().checkAvailability()
    else { return false }
    return true
  }, .serialized)
struct AppleContainerIntegrationTests {
  private let adapter = AppleContainerRuntimeAdapter()
  private let image = "docker.io/library/alpine:3.20"

  @Test func onceRunExitsAndKeepsLogs() async throws {
    let process = try await start(arguments: ["sh", "-c", "echo hello; exit 4"])
    defer { RuntimeIntegration.deleteContainer(process.runtimeName) }
    var inspection = RuntimeInspection(runtimeName: process.runtimeName, state: .running)
    try await RuntimeIntegration.waitUntil(timeout: 120) {
      inspection = try await adapter.inspect(runtimeName: process.runtimeName)
      return inspection.state == .stopped
    }
    #expect(inspection.exitCode == 4)
    #expect(try await adapter.logs(process).stdout.contains("hello"))
  }

  @Test func alwaysOnRunReportsHealthAndStops() async throws {
    let process = try await start(arguments: ["sleep", "600"])
    defer { RuntimeIntegration.deleteContainer(process.runtimeName) }
    try await RuntimeIntegration.waitUntil(timeout: 120) {
      try await adapter.inspect(runtimeName: process.runtimeName).state == .running
    }
    #expect(await adapter.checkHealth(.command(["true"]), process: process))
    #expect(!(await adapter.checkHealth(.command(["false"]), process: process)))

    try await adapter.stop(process, policy: StopPolicy(timeout: 5))
    #expect(try await adapter.inspect(runtimeName: process.runtimeName).state == .stopped)
  }

  private func start(arguments: [String]) async throws -> RuntimeProcess {
    let revision = WorkloadRevision(
      spec: .container(ContainerSpec(imageReference: image)), arguments: arguments)
    let run = Run(workloadID: UUID(), trigger: .manual, resolvedSource: image)
    let artifact = ResolvedArtifact(
      id: image, source: image, contentHash: image, localPath: image)
    return try await adapter.start(
      run: run, revision: revision, artifact: artifact, environment: [:])
  }
}

enum RuntimeIntegration {
  static var wasmtimeInstalled: Bool {
    ["/opt/homebrew/lib/libwasmtime.dylib", "/usr/local/lib/libwasmtime.dylib"].contains {
      FileManager.default.fileExists(atPath: $0)
    }
  }

  static var virtualizationSupported: Bool {
    var supported: Int32 = 0
    var size = MemoryLayout<Int32>.size
    return sysctlbyname("kern.hv_support", &supported, &size, nil, 0) == 0 && supported == 1
  }

  static func temporaryDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent("wasmbox-it-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
  }

  static func waitUntil(
    timeout: TimeInterval = 20, _ condition: () async throws -> Bool
  ) async throws {
    let deadline = Date().addingTimeInterval(timeout)
    while try await !condition() {
      guard Date() < deadline else { throw IntegrationTimeout() }
      try await Task.sleep(for: .milliseconds(50))
    }
  }

  static func deleteContainer(_ name: String) {
    let process = Process()
    process.executableURL = AppleContainerRuntimeAdapter.defaultExecutableURL
    process.arguments = ["delete", "--force", name]
    try? process.run()
    process.waitUntilExit()
  }

  /// A loopback TCP listener on an ephemeral port, standing in for a host-side service.
  final class TCPListener {
    let port: Int
    private var descriptor: Int32

    init() throws {
      let fd = socket(AF_INET, SOCK_STREAM, 0)
      var address = sockaddr_in()
      address.sin_family = sa_family_t(AF_INET)
      address.sin_addr.s_addr = inet_addr("127.0.0.1")
      var length = socklen_t(MemoryLayout<sockaddr_in>.size)
      let bound = withUnsafeMutablePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
          bind(fd, $0, length) == 0 && listen(fd, 8) == 0 && getsockname(fd, $0, &length) == 0
        }
      }
      guard fd >= 0, bound else {
        Darwin.close(fd)
        throw IntegrationTimeout()
      }
      descriptor = fd
      port = Int(UInt16(bigEndian: address.sin_port))
    }

    func close() {
      guard descriptor >= 0 else { return }
      Darwin.close(descriptor)
      descriptor = -1
    }

    deinit { close() }
  }

  struct IntegrationTimeout: Error {}
}
