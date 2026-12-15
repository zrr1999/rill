import Foundation

package enum ProjectEditor: String, CaseIterable, Sendable {
  case cursor = "Cursor"
  case vsCode = "VS Code"
}

/// Identity includes the remote endpoint. No filesystem lookup is needed to
/// normalize a history entry, even for an unmounted volume or an offline host.
package struct RecentProject: Hashable, Sendable {
  package let path: String
  package let remoteAuthority: String?
  package let remoteName: String?
  package let isWorkspace: Bool

  package init?(uri: String, isWorkspace: Bool = false, remoteAuthority: String? = nil) {
    guard !uri.isEmpty, uri.utf8.count <= 16_384, let components = URLComponents(string: uri),
      components.query == nil, components.fragment == nil, components.user == nil,
      components.password == nil, components.port == nil,
      let decoded = components.percentEncodedPath.removingPercentEncoding, decoded == components.path,
      decoded.hasPrefix("/"), decoded.rangeOfCharacter(from: .controlCharacters) == nil
    else { return nil }
    let segments = decoded.split(separator: "/").filter { $0 != "." }
    guard !segments.contains(".."),
      !isWorkspace || segments.last?.lowercased().hasSuffix(".code-workspace") == true
    else { return nil }
    switch components.scheme?.lowercased() {
    case "file":
      guard (components.host ?? "").isEmpty || components.host == "localhost", remoteAuthority == nil else { return nil }
      self.remoteAuthority = nil
      self.remoteName = nil
    case "vscode-remote":
      guard let host = components.host, remoteAuthority == nil || remoteAuthority == host,
        let separator = host.firstIndex(of: "+"), host.index(after: separator) < host.endIndex,
        ["ssh-remote", "attached-container", "dev-container"].contains(host[..<separator]),
        host.utf8.allSatisfy({ (33...126).contains($0) }), !host.contains(where: { "/\\?#%".contains($0) })
      else { return nil }
      self.remoteAuthority = host
      remoteName = Self.displayName(String(host[host.index(after: separator)...]))
    default:
      return nil
    }
    path = "/" + segments.joined(separator: "/")
    self.isWorkspace = isWorkspace
  }

  /// Some extensions store connection details as a hex-encoded JSON object.
  /// Only the display name is searchable. Preserve the original authority for opening.
  private static func displayName(_ value: String) -> String {
    guard value.hasPrefix("7b"), value.utf8.count.isMultiple(of: 2) else { return value }
    var remaining = value[...]
    var data = Data()
    while !remaining.isEmpty {
      guard let byte = UInt8(remaining.prefix(2), radix: 16) else { return value }
      data.append(byte)
      remaining = remaining.dropFirst(2)
    }
    guard let fields = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let name = (fields["hostName"] ?? fields["containerName"]) as? String,
      !name.isEmpty, name.rangeOfCharacter(from: .controlCharacters) == nil
    else { return value }
    return name
  }

  package var localURL: URL? {
    guard remoteAuthority == nil else { return nil }
    return URL(filePath: path, directoryHint: isWorkspace ? .notDirectory : .isDirectory)
  }

  package var name: String {
    let component = (path as NSString).lastPathComponent
    return isWorkspace ? (component as NSString).deletingPathExtension : component
  }
}
