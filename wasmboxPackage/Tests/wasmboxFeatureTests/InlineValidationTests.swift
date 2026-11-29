import Foundation
import Testing

@testable import wasmboxFeature

@MainActor
struct InlineValidationTests {
  @Test func malformedCronDoesNotHideOtherErrors() throws {
    var revision = WorkloadRevision(
      spec: .wasm(WasmSpec(source: .httpsURL("https://"), expectedSHA256: "short")),
      executionMode: .scheduled)
    let issues = ConfigurationValidator.inlineIssues(revision: revision)
    #expect(ValidationFeedback(issues, field: "schedule").messages == ["Invalid five-field cron"])
    #expect(ValidationFeedback(issues, field: "source").messages.count == 1)
    #expect(ValidationFeedback(issues, field: "expectedSHA256").messages.count == 1)

    revision.schedule = Schedule(cron: try CronExpression("* * * * *"))
    revision.spec = .wasm(WasmSpec(source: .httpsURL("https://example.com/module.wasm")))
    #expect(ConfigurationValidator.inlineIssues(revision: revision).isEmpty)
  }

  @Test func correctingOneMountDoesNotClearAnotherMountsError() {
    let first = Mount(hostPath: "/", guestPath: "")
    let second = Mount(hostPath: "/", guestPath: "")
    var revision = WorkloadRevision(
      spec: .container(ContainerSpec(imageReference: "alpine", mounts: [first, second])))
    let issues = ConfigurationValidator.inlineIssues(revision: revision)
    #expect(
      ValidationFeedback(issues, field: "mounts", input: .guestPath, rowID: first.id).messages
        == ["Guest path is required"])
    #expect(
      ValidationFeedback(issues, field: "mounts", input: .hostPath, rowID: second.id).messages
        .isEmpty)
    #expect(
      ConfigurationValidator.validate(revision: revision).map(\.message) == [
        "Guest path is required"
      ])

    var corrected = first
    corrected.guestPath = "/data"
    revision.spec = .container(
      ContainerSpec(imageReference: "alpine", mounts: [corrected, second]))
    let remaining = ConfigurationValidator.inlineIssues(revision: revision)
    #expect(
      ValidationFeedback(remaining, field: "mounts", input: .guestPath, rowID: first.id).messages
        .isEmpty)
    #expect(
      ValidationFeedback(remaining, field: "mounts", input: .guestPath, rowID: second.id).messages
        == ["Guest path is required"])
  }

  @Test func duplicatePortAndConcurrencyUseDifferentControls() {
    let first = PortMapping(guestPort: 80, hostPort: 8080)
    let second = PortMapping(guestPort: 81, hostPort: 8080)
    let revision = WorkloadRevision(
      spec: .container(ContainerSpec(imageReference: "alpine")), ports: [first, second],
      concurrencyPolicy: ConcurrencyPolicy(maxConcurrentRuns: 2))
    let issues = ConfigurationValidator.inlineIssues(revision: revision)
    #expect(
      ValidationFeedback(issues, field: "ports", input: .hostPort, rowID: second.id).messages
        == [ValidationError.duplicateHostPort(8080).localizedDescription])
    #expect(
      ValidationFeedback(issues, field: "ports", input: .guestPort, rowID: second.id).messages
        .isEmpty)
    #expect(
      ValidationFeedback(issues, field: "maxConcurrentRuns").messages
        == [ValidationError.fixedPortRequiresSingleConcurrency.localizedDescription])
  }
}
