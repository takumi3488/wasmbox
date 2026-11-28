import Darwin
import Foundation
import Testing

@testable import wasmboxFeature

/// Runs only where the Wasmtime C API is installed (see README "Runtime setup").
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

  private func startFixture(
    _ arguments: [String], environment: [String: String] = [:], preopens: [Mount] = []
  ) async throws -> (RuntimeProcess, Run) {
    let module = try #require(
      Bundle.module.url(forResource: "wasi-fixture", withExtension: "wasm"))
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
    var inspection = try await adapter.inspect(runtimeName: process.runtimeName)
    try await RuntimeIntegration.waitUntil {
      inspection = try await adapter.inspect(runtimeName: process.runtimeName)
      return inspection.state == .stopped
    }
    return (inspection.exitCode, try await adapter.logs(process))
  }
}

/// Runs only where Apple `container` is installed and the host supports virtualization.
/// `container system start` must already have been run.
@Suite(.enabled(if: RuntimeIntegration.containerUsable), .serialized)
struct AppleContainerIntegrationTests {
  private let adapter = AppleContainerRuntimeAdapter()
  private let image = "docker.io/library/alpine:3.20"

  @Test func reportsAvailableVersion() async {
    guard case .available = await adapter.checkAvailability() else {
      Issue.record("Apple container should be available")
      return
    }
  }

  @Test func onceRunExitsAndKeepsLogs() async throws {
    let process = try await start(arguments: ["sh", "-c", "echo hello; exit 4"])
    defer { RuntimeIntegration.deleteContainer(process.runtimeName) }
    var inspection = try await adapter.inspect(runtimeName: process.runtimeName)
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

  static var containerUsable: Bool {
    guard
      FileManager.default.isExecutableFile(
        atPath: AppleContainerRuntimeAdapter.defaultExecutableURL.path)
    else { return false }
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

  struct IntegrationTimeout: Error {}
}
