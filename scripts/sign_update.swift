import CryptoKit
import Foundation

// Only the final, stapled DMG is signed. The verification key comes from the app inside it.
func signUpdate() throws {
  let arguments = CommandLine.arguments
  guard arguments.count == 3 else { throw SigningError.usage }
  let image = try Data(contentsOf: URL(fileURLWithPath: arguments[1]), options: .mappedIfSafe)
  let data = try Data(contentsOf: URL(fileURLWithPath: arguments[2]))
  guard !image.isEmpty,
    let info = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
    let version = info["RillVersionLabel"] as? String,
    version.wholeMatch(of: /[0-9]+\.[0-9]+\.[0-9]+(-nightly\.[0-9]{8}\.[0-9]+)?/) != nil,
    let build = info["CFBundleVersion"] as? String, let number = UInt64(build), number > 0,
    let publicKey = info["SUPublicEDKey"] as? String,
    let encoded = ProcessInfo.processInfo.environment["SPARKLE_PRIVATE_KEY"],
    let seed = Data(base64Encoded: encoded), seed.count == 32
  else { throw SigningError.invalidInput }
  let key = try Curve25519.Signing.PrivateKey(rawRepresentation: seed)
  guard key.publicKey.rawRepresentation.base64EncodedString() == publicKey else { throw SigningError.keyMismatch }
  let signature = try key.signature(for: image)
  let channel = version.contains("-nightly.") ? "<sparkle:channel>nightly</sparkle:channel>" : ""
  print(
    """
    <?xml version="1.0" encoding="utf-8"?>
    <rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
      <channel>
        <title>Rill</title>
        <item>
          <title>Rill \(version)</title>
          <sparkle:version>\(number)</sparkle:version>
          <sparkle:shortVersionString>\(version)</sparkle:shortVersionString>\(channel)
          <sparkle:minimumSystemVersion>26.0</sparkle:minimumSystemVersion>
          <enclosure url="https://github.com/zrr1999/rill/releases/download/v\(version)/Rill.dmg"
            type="application/octet-stream" length="\(image.count)" sparkle:edSignature="\(signature.base64EncodedString())"/>
        </item>
      </channel>
    </rss>
    """)
}

enum SigningError: Error {
  case usage, invalidInput, keyMismatch
}

do {
  try signUpdate()
} catch {
  FileHandle.standardError.write(Data("Could not sign the Rill update: \(error)\n".utf8))
  exit(1)
}
