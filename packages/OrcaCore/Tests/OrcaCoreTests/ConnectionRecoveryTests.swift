import Foundation
import Testing

@testable import OrcaCore

/// Simulates an established network path that vanishes before its close callback can arrive.
private struct DelayedCloseDialer: WebSocketDialer {
  let host: FakeHost

  func dial(_ url: URL) -> any WebSocketTransport {
    let transport = host.dial(url)
    return host.dialCount == 1 ? DelayedClose(transport: transport) : transport
  }

  private struct DelayedClose: WebSocketTransport {
    let transport: any WebSocketTransport

    func send(_ message: WebSocketMessage, completion: @escaping @Sendable (Error?) -> Void) {
      transport.send(message, completion: completion)
    }

    func receive() async throws -> WebSocketMessage {
      try await transport.receive()
    }

    func close() {
      // The test releases this receive explicitly after checking whether recovery could proceed.
    }
  }
}

/// Regression tests for interruptions between connection stages. All transport is in memory.
@Suite struct ConnectionRecoveryTests {
  @MainActor
  @Test func hostMaintainsOneEventSubscriptionPerSocket() async throws {
    let subscriptions = LockedBox<[Int]>([])
    let host = FakeHost { request, socket in
      if request["method"] == "runtime.clientEvents.subscribe" {
        subscriptions.set(subscriptions.get() + [socket.serial])
        socket.stream(request, ["type": "ready", "subscriptionId": .string(UUID().uuidString)])
      } else {
        socket.succeed(request, [:])
      }
    }
    let offer = PairingOffer(
      endpoint: "ws://host.test:6768", deviceToken: host.acceptedToken, publicKeyB64: host.publicKeyB64)
    var paired = PairedHost(name: "Studio", offer: offer)
    paired.relay = RelayTests.endpoint
    paired.relayCredentials = RelayTests.bundle()
    let session = HostSession(host: paired, clientId: "test", dialer: host, logStore: nil)
    session.start()
    defer { session.stop() }

    for serial in 1...3 {
      await eventually("status and events on socket \(serial)") {
        subscriptions.get().contains(serial)
          && host.seenRequests.filter { $0["method"] == "status.get" }.count >= serial
      }
      await session.refresh()
      if serial == 1 {
        paired.connectionMode = .relayOnly
        session.update(paired)
      } else if serial == 2 {
        host.lastSocket?.drop()
      }
    }
    #expect(subscriptions.get() == [1, 2, 3])
  }

  @Test func manualReconnectEscapesASilentFallbackWhenRelayReturns() async throws {
    let host = OrcaConnectionTests.echoHost()
    let online = LockedBox(false)
    host.directSilent = true
    host.relayAnswer = { _ -> (kind: String?, refusal: Int?) in
      if online.get() {
        return ("resume", nil)
      }
      return (nil, RelayCloseCode.hostOffline.rawValue)
    }
    var config = RelayTests.configuration(host, bundle: RelayTests.bundle())
    config.connectionMode = .relayPreferred
    config.handshakeTimeout = .seconds(10)
    let connection = OrcaConnection(configuration: config, dialer: host)
    await connection.start()
    await eventually("silent direct fallback") { host.dialCount == 2 }
    online.set(true)
    await connection.nudge(retryRelay: true)
    await eventually("manual reconnect, well before the 10-second direct timeout") { host.dialCount >= 3 }
    let routes = host.dialedURLs.map { $0.host }
    await connection.close()
    #expect(routes == ["cell-1.test", "host.test", "cell-1.test"])
  }

  @Test func unsentRequestSurvivesChangingRoutesDuringHandshake() async throws {
    let host = OrcaConnectionTests.echoHost()
    host.directSilent = true
    var config = RelayTests.configuration(host, bundle: RelayTests.bundle())
    config.directTimeoutWithRelay = .seconds(10)
    let connection = OrcaConnection(configuration: config, dialer: host)
    await connection.start()
    await eventually("direct handshake") { host.dialCount == 1 }
    let change = Task {
      try await Task.sleep(for: .milliseconds(30))
      await connection.updateRouting(endpoint: config.endpoint, mode: .relayOnly)
    }
    let result = await Task {
      try await connection.request("echo", 1, timeout: .seconds(2))
    }.result
    try await change.value
    await connection.close()
    #expect(try result.get() == ["echo": 1])
    #expect(host.seenRequests.filter { $0["method"] == "echo" }.count == 1)
  }

  @Test func writtenRequestIsNotResentAndHealthyRelayIsNotRestarted() async throws {
    let host = FakeHost { request, socket in
      if request["method"] != "alreadyWritten" {
        socket.succeed(request, [:])
      }
    }
    let config = RelayTests.configuration(host, bundle: RelayTests.bundle())
    let connection = OrcaConnection(configuration: config, dialer: host)
    await connection.start()
    let pending = Task {
      try await connection.request("alreadyWritten", timeout: .seconds(3))
    }
    await eventually("outgoing request") {
      host.seenRequests.contains { $0["method"] == "alreadyWritten" }
    }
    await connection.updateRouting(endpoint: config.endpoint, mode: .relayOnly)
    await #expect(throws: ConnectionError.interrupted) {
      try await pending.value
    }
    _ = try await connection.request("flush", timeout: .seconds(2))
    await connection.nudge(retryRelay: true)
    await connection.updateRouting(endpoint: config.endpoint, mode: .relayPreferred)
    _ = try await connection.request("flush", timeout: .seconds(2))
    #expect(host.dialCount == 2)
    #expect(host.seenRequests.filter { $0["method"] == "alreadyWritten" }.count == 1)
    await connection.close()
  }

  @Test func changingModeDoesNotWaitForAnEstablishedSocketsCloseCallback() async throws {
    let host = OrcaConnectionTests.echoHost()
    let config = RelayTests.configuration(host, bundle: RelayTests.bundle())
    let connection = OrcaConnection(configuration: config, dialer: DelayedCloseDialer(host: host))
    await connection.start()
    _ = try await connection.request("echo", 1, timeout: .seconds(2))
    let oldSocket = try #require(host.lastSocket)
    await connection.updateRouting(endpoint: config.endpoint, mode: .relayOnly)
    await eventually("new Relay while the old socket is closing") { host.dialCount == 2 }
    oldSocket.drop()
    _ = try await connection.request("echo", 2, timeout: .seconds(2))
    #expect(await connection.path == .relay)
    await connection.close()
  }

  @Test func missedHealthChecksCanRecoverWithoutReceivingACloseFrame() async throws {
    let host = FakeHost { request, socket in
      if socket.serial == 1, request["method"] == "status.get" {
        return
      }
      socket.succeed(request, [:])
    }
    var config = RelayTests.configuration(host, bundle: RelayTests.bundle())
    config.connectionMode = .relayOnly
    config.livenessIdle = .milliseconds(30)
    config.livenessProbeTimeout = .milliseconds(20)
    config.missedProbeLimit = 2
    let connection = OrcaConnection(configuration: config, dialer: DelayedCloseDialer(host: host))
    await connection.start()
    _ = try await connection.request("echo", 1, timeout: .seconds(2))
    let oldSocket = try #require(host.lastSocket)
    await eventually("second socket after unanswered probes") { host.dialCount >= 2 }
    oldSocket.drop()
    _ = try await connection.request("echo", 2, timeout: .seconds(2))
    #expect(host.dialedURLs.map { $0.host } == ["cell-1.test", "cell-1.test"])
    await connection.close()
  }

  @Test func cancelledRequestIsNeverSentAfterConnecting() async throws {
    let host = OrcaConnectionTests.echoHost()
    let connection = OrcaConnection(configuration: host.configuration(), dialer: host)
    let pending = Task {
      try await connection.request("cancelled", timeout: .seconds(2))
    }
    // The request must still be unsent because dialing hasn't started yet.
    try await Task.sleep(for: .milliseconds(20))
    pending.cancel()
    await connection.start()
    _ = try await connection.request("echo", 1, timeout: .seconds(2))
    await #expect(throws: CancellationError.self) {
      try await pending.value
    }
    await connection.close()
    #expect(!host.seenRequests.contains { $0["method"] == "cancelled" })
  }

  @Test func failedRotationKeepsThePendingInstallForTheNextConnection() async throws {
    let host = FakeHost { request, socket in
      switch request["method"]?.stringValue {
      case "pairing.getEndpoints" where request["params"]?["resumeConfirmReqId"] != nil:
        socket.succeed(request, ["resumeConfirmation": ["acceptedAs": "current", "renewed": false]])
      case "pairing.provisionRelay":
        socket.reply([
          "id": request["id"] ?? .null, "ok": false, "error": ["code": "unavailable", "message": "Offline"],
        ])
      default:
        socket.succeed(request, [:])
      }
    }
    let updates = RelayUpdates()
    let tomorrow = Date().addingTimeInterval(86400).timeIntervalSince1970 * 1000
    var config = RelayTests.configuration(host, bundle: RelayTests.bundle(expiresAt: tomorrow), updates: updates)
    config.connectionMode = .relayOnly
    let connection = OrcaConnection(configuration: config, dialer: host)
    await connection.start()
    await eventually("first install") {
      host.seenRequests.contains { $0["method"] == "pairing.provisionRelay" }
    }
    _ = try await connection.request("flush", timeout: .seconds(2))
    host.lastSocket?.drop()
    await eventually("retry after reconnect") {
      host.seenRequests.filter { $0["method"] == "pairing.provisionRelay" }.count == 2
    }
    _ = try await connection.request("flush", timeout: .seconds(2))
    await connection.close()
    let requests = host.seenRequests.filter { $0["method"] == "pairing.provisionRelay" }
    let ids = requests.compactMap { $0["params"]?["reqId"]?.stringValue }
    #expect(ids.count == 2)
    #expect(Set(ids).count == 1)
    #expect(updates.last?.1.pending != nil)
  }
}
