import Foundation

/// Where the app and its widgets share files. An unsigned IPA gets its app groups from whoever signs it, under names of
/// their own, so the group is read from this executable's code signature.
enum AppGroup {
  /// The group in this project's entitlements. A simulator's signature carries none to read.
  private static let own = "group.com.thm.orcaios"

  /// Nil when the signature grants no group.
  static let container: URL? = {
    let granted = Bundle.main.executableURL.map(signedGroups) ?? []
    return (granted.sorted() + [own]).lazy
      .compactMap { FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: $0) }.first
  }()

  /// The app groups among the entitlements in a thin 64-bit Mach-O's signature.
  private static func signedGroups(_ executable: URL) -> [String] {
    guard let data = try? Data(contentsOf: executable, options: .alwaysMapped) else { return [] }
    func word(_ offset: Int, bigEndian: Bool = false) -> Int? {
      guard offset >= 0, offset + 4 <= data.count else { return nil }
      let value = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self) }
      return Int(bigEndian ? UInt32(bigEndian: value) : UInt32(littleEndian: value))
    }
    guard word(0) == 0xfeed_facf, let commands = word(16) else { return [] }
    var command = 32
    for _ in 0..<commands {
      guard let kind = word(command), let size = word(command + 4), size >= 8 else { return [] }
      guard kind == 0x1d else {  // LC_CODE_SIGNATURE
        command += size
        continue
      }
      // A signature is an index of blobs; its own numbers are big-endian.
      guard let signature = word(command + 8), word(signature, bigEndian: true) == 0xfade_0cc0,
        let blobs = word(signature + 8, bigEndian: true)
      else { return [] }
      for index in 0..<blobs {
        guard let offset = word(signature + 16 + index * 8, bigEndian: true) else { return [] }
        let blob = signature + offset
        guard word(blob, bigEndian: true) == 0xfade_7171, let length = word(blob + 4, bigEndian: true), length > 8,
          blob + length <= data.count
        else { continue }
        let entitlements = try? PropertyListSerialization.propertyList(from: data.subdata(in: blob + 8..<blob + length), format: nil)
        return (entitlements as? [String: Any])?["com.apple.security.application-groups"] as? [String] ?? []
      }
      return []
    }
    return []
  }
}
