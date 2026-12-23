import Foundation
import Testing

@testable import OrcaCore

/// Exercise real routing and persistence with an in-memory desktop, director and Keychain substitute.
@Suite struct HostConnectionModeTests {
  private func configuration(_ mode: HostConnectionMode, for host: FakeHost) -> OrcaConnection.Configuration {
    var configuration = RelayTests.configuration(host, bundle: RelayTests.bundle())
    configuration.connectionMode = mode
    return configuration
  }

  /// Bound waits so a broken reconnect cannot stall the suite. Read socket counts under the fake's lock.
  private func waitForDial(_ count: Int, on host: FakeHost, connection: OrcaConnection) async throws {
    let deadline = ContinuousClock.now + .seconds(2)
    while ContinuousClock.now < deadline {
      if host.dialCount >= count, await connection.state == .connected {
        return
      }
      try await Task.sleep(for: .milliseconds(5))
    }
    throw ConnectionError.timedOut(method: "waitForDial")
  }

  @Test func editsAndRenewalsPreserveEachOtherAndTheOtherPairing() async throws {
    let storage = MemoryStorage()
    let store = PairedHostStore(storage: storage)
    var studio = PairedHost(name: "Studio", offer: PairedHostStoreTests.offer(key: 1))
    studio.relay = RelayTests.endpoint
    studio.relayCredentials = RelayTests.bundle()
    let laptop = PairedHost(name: "Laptop", offer: PairedHostStoreTests.offer(key: 2))
    try await store.add(studio)
    try await store.add(laptop)

    // The editor still holds the original credential when the connection saves its renewal.
    let renewed = RelayTests.bundle(grace: true)
    try await store.updateRelay(for: studio.id, endpoint: RelayTests.endpoint, credentials: renewed)
    studio.connectionMode = .relayPreferred
    try await store.updateSettings(studio)
    let firstRead = try await PairedHostStore(storage: storage).hosts()
    #expect(firstRead[0].relayCredentials == renewed)
    #expect(firstRead[0].connectionConfiguration.connectionMode == .relayPreferred)
    #expect(firstRead[1] == laptop)

    studio.connectionMode = .relayOnly
    try await store.updateSettings(studio)
    var moved = RelayTests.endpoint
    moved.cellUrl = "https://cell-2.test"
    try await store.updateRelay(for: studio.id, endpoint: moved, credentials: renewed)
    let saved = try await PairedHostStore(storage: storage).hosts()
    studio.relay = moved
    studio.relayCredentials = renewed
    #expect(saved == [studio, laptop])
    #expect(saved[0].connectionConfiguration.connectionMode == .relayOnly)
    #expect(saved[1].connectionMode == .automatic)

    try await store.remove(studio.id)
    let afterRemoval = try await store.updateRelay(for: studio.id, endpoint: moved, credentials: renewed)
    #expect(afterRemoval == [laptop])
  }

  @Test(arguments: [HostConnectionMode.relayPreferred, .relayOnly])
  func coldStartUsesSavedModeEvenWhenDirectIsReachable(mode: HostConnectionMode) async throws {
    let host = OrcaConnectionTests.echoHost()
    let offer = PairingOffer(
      endpoint: "ws://host.test:6768", deviceToken: host.acceptedToken, publicKeyB64: host.publicKeyB64)
    var paired = PairedHost(name: "Studio", offer: offer)
    paired.connectionMode = mode
    paired.relay = RelayTests.endpoint
    paired.relayCredentials = RelayTests.bundle()
    let saved = try JSONEncoder().encode(paired)
    let restored = try JSONDecoder().decode(PairedHost.self, from: saved)
    let connection = OrcaConnection(configuration: restored.connectionConfiguration, dialer: host)
    await connection.start()
    _ = try await connection.request("echo", 1, timeout: .seconds(2))
    #expect(host.dialedURLs.map { $0.host } == ["cell-1.test"])
    #expect(await connection.path == .relay)
    await connection.close()
  }

  @Test func preferRelayFallsBackThenTriesRelayAgainEvenAfterDirectSucceeded() async throws {
    let host = OrcaConnectionTests.echoHost()
    let online = LockedBox(false)
    host.relayAnswer = { _ -> (kind: String?, refusal: Int?) in
      if online.get() {
        return ("resume", nil)
      }
      return (nil, RelayCloseCode.hostOffline.rawValue)
    }
    let connection = OrcaConnection(configuration: configuration(.relayPreferred, for: host), dialer: host)
    await connection.start()
    _ = try await connection.request("echo", 1, timeout: .seconds(2))
    #expect(await connection.path == .direct)
    #expect(host.dialedURLs.map { $0.host } == ["cell-1.test", "host.test"])

    online.set(true)
    host.lastSocket?.drop()
    try await waitForDial(3, on: host, connection: connection)
    #expect(await connection.path == .relay)
    #expect(host.dialCount == 3)
    await connection.close()
  }

  @Test func relayOnlyRetriesOutageWithoutTouchingReachableDirectHost() async throws {
    let host = OrcaConnectionTests.echoHost()
    let first = LockedBox(true)
    host.relayAnswer = { _ in
      if first.get() {
        first.set(false)
        return (nil, RelayCloseCode.hostOffline.rawValue)
      }
      return ("resume", nil)
    }
    let connection = OrcaConnection(configuration: configuration(.relayOnly, for: host), dialer: host)
    await connection.start()
    try await waitForDial(2, on: host, connection: connection)
    host.lastSocket?.drop()
    try await waitForDial(3, on: host, connection: connection)
    #expect(host.dialedURLs.map { $0.host } == ["cell-1.test", "cell-1.test", "cell-1.test"])
    await connection.close()
  }

  @Test(arguments: [false, true])
  func relayOnlyPausesWithoutUsableCredentialsAndCanReturnToAutomatic(expired: Bool) async throws {
    let host = OrcaConnectionTests.echoHost()
    var config = configuration(.relayOnly, for: host)
    config.relayCredential = expired ? .resume(RelayTests.bundle(expiresAt: 0)) : nil
    let connection = OrcaConnection(configuration: config, dialer: host)
    await connection.start()
    await #expect(throws: RelayError.noUsableCredential) {
      try await connection.request("echo", timeout: .seconds(1))
    }
    #expect(await connection.state == .relayUnavailable)
    #expect(host.dialCount == 0)
    await connection.updateRouting(endpoint: config.endpoint, mode: .automatic)
    try await waitForDial(1, on: host, connection: connection)
    #expect(await connection.path == .direct)
    await connection.close()
  }

  @Test func manualRetryRechecksRefusedRelayWithoutChangingPairing() async throws {
    let host = OrcaConnectionTests.echoHost()
    let allowed = LockedBox(false)
    host.relayAnswer = { _ -> (kind: String?, refusal: Int?) in
      if allowed.get() {
        return ("resume", nil)
      }
      return (nil, RelayCloseCode.badCredential.rawValue)
    }
    let connection = OrcaConnection(configuration: configuration(.relayOnly, for: host), dialer: host)
    await connection.start()
    let deadline = ContinuousClock.now + .seconds(2)
    while await connection.state != .relayUnavailable, ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(5))
    }
    #expect(await connection.state == .relayUnavailable)
    allowed.set(true)
    await connection.nudge()
    #expect(host.dialCount == 1)
    await connection.nudge(retryRelay: true)
    try await waitForDial(2, on: host, connection: connection)
    #expect(await connection.path == .relay)
    #expect(host.dialedURLs.map { $0.host } == ["cell-1.test", "cell-1.test"])
    await connection.close()
  }

  @Test func manualRetryRestoresTheRelayCandidateInAutomaticMode() async throws {
    let host = OrcaConnectionTests.echoHost()
    host.directReachable = false
    let allowed = LockedBox(false)
    host.relayAnswer = { _ -> (kind: String?, refusal: Int?) in
      if allowed.get() {
        return ("resume", nil)
      }
      return (nil, RelayCloseCode.badCredential.rawValue)
    }
    var config = configuration(.automatic, for: host)
    config.reconnectBaseDelay = .seconds(20)
    let connection = OrcaConnection(configuration: config, dialer: host)
    await connection.start()
    let deadline = ContinuousClock.now + .seconds(2)
    while await connection.state != .reconnecting(attempt: 1), ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(5))
    }
    try #require(await connection.state == .reconnecting(attempt: 1))
    allowed.set(true)
    await connection.nudge(retryRelay: true)
    try await waitForDial(4, on: host, connection: connection)
    #expect(host.dialedURLs.map { $0.host } == ["host.test", "cell-1.test", "host.test", "cell-1.test"])
    #expect(await connection.path == .relay)
    await connection.close()
  }

  @Test func changingModeInterruptsASilentDirectHandshake() async throws {
    let host = OrcaConnectionTests.echoHost()
    host.directSilent = true
    var config = configuration(.automatic, for: host)
    config.directTimeoutWithRelay = .seconds(10)
    let connection = OrcaConnection(configuration: config, dialer: host)
    await connection.start()
    await eventually("initial direct dial") { host.dialCount == 1 }
    await connection.updateRouting(endpoint: "ws://edited.test:6768", mode: .relayOnly)
    try await waitForDial(2, on: host, connection: connection)
    #expect(host.dialedURLs.map { $0.host } == ["host.test", "cell-1.test"])
    await connection.updateRouting(endpoint: "ws://edited.test:6768", mode: .relayPreferred)
    _ = try await connection.request("echo", 2, timeout: .seconds(1))
    #expect(host.dialCount == 2)
    await connection.close()
  }

  @MainActor
  @Test func savingOnlyTheModeSwitchesAnActiveDirectSessionAndKeepsTheAddress() async throws {
    let host = OrcaConnectionTests.echoHost()
    let offer = PairingOffer(
      endpoint: "ws://host.test:6768", deviceToken: host.acceptedToken, publicKeyB64: host.publicKeyB64)
    var paired = PairedHost(name: "Studio", offer: offer)
    paired.relay = RelayTests.endpoint
    paired.relayCredentials = RelayTests.bundle()
    let session = HostSession(host: paired, clientId: "test", dialer: host, logStore: nil)
    session.start()
    defer { session.stop() }
    await eventually("direct at launch") { session.path == .direct && session.connectionState == .connected }
    paired.connectionMode = .relayPreferred
    session.update(paired)
    await eventually("relay after edit") { session.path == .relay && session.connectionState == .connected }
    #expect(session.host.endpoint == offer.endpoint)
    #expect(host.dialedURLs.map { $0.host } == ["host.test", "cell-1.test"])
  }
}
