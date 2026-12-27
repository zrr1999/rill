import RillCore
import Testing

@testable import RillClipboard

struct SystemClipboardSecretDetectorTests {
  private let value = String(repeating: "a7Bc", count: 10)

  @Test(arguments: [
    "sk-", "sk-proj-", "sk-ant-", "sk_live_", "rk_test_", "ghp_", "gho_", "ghu_", "ghs_", "ghr_",
    "github_pat_", "glpat-", "hf_", "xoxb-", "AIza",
  ])
  func detectsPrefixedKeysAndTokens(prefix: String) {
    #expect(SystemClipboardSecretDetector.containsSecret(in: prefix + value))
  }

  @Test(arguments: ["", "RSA ", "EC ", "DSA ", "OPENSSH ", "ENCRYPTED ", "PGP "])
  func detectsPrivateKeyHeaders(label: String) {
    let kind = label == "PGP " ? "PRIVATE KEY BLOCK" : "PRIVATE KEY"
    let header = "-----BEGIN \(label)\(kind)-----"
    #expect(SystemClipboardSecretDetector.containsSecret(in: "配置\n\(header)\n\(value)"))
  }

  @Test(arguments: [
    "Authorization: bearer ", "export SERVICE_API_KEY='", "x-api-key: ", #"{"access_token": ""#,
    "clientSecret = ", "AWS_SECRET_ACCESS_KEY=", "?token=", "refresh-token=", "authToken: ",
  ])
  func detectsCredentialsInsideLongerText(context: String) {
    #expect(SystemClipboardSecretDetector.containsSecret(in: "🔒\n\(context)\(value)\" \nend"))
  }

  @Test
  func detectsAccessKeyIDsAndSignedTokens() {
    let id = String(repeating: "A2", count: 8)
    #expect(SystemClipboardSecretDetector.containsSecret(in: "AKIA" + id))
    #expect(SystemClipboardSecretDetector.containsSecret(in: "ASIA" + id))
    #expect(SystemClipboardSecretDetector.containsSecret(in: "eyJ\(value).e30.\(value)"))
  }

  @Test(arguments: [
    "", "开发环境中配置 API Key 和 token", "let token = authenticationResult.accessToken",
    "api_key=YOUR_API_KEY_HERE", "Authorization: Bearer $ACCESS_TOKEN", "sk-short", "ghp_...",
    "task-1234567890123456789012345", "-----BEGIN PUBLIC KEY-----", "-----BEGIN CERTIFICATE-----",
    "f9c47bf1-c4f6-47ac-963e-a46e00e67028", String(repeating: "a1b2c3d4", count: 8),
  ])
  func keepsOrdinaryTextAndIdentifiers(text: String) {
    #expect(!SystemClipboardSecretDetector.containsSecret(in: text))
  }

  @Test
  func scansThroughTheTextLimitAfterRepeatedPartialPrefixes() {
    let limit = SystemClipboardStorageLimits.productDefault.maximumTextUTF8ByteCount
    let suffix = "\nsk-" + value
    let text = String(repeating: "-eyJ", count: (limit - suffix.utf8.count) / 4)
    #expect(!SystemClipboardSecretDetector.containsSecret(in: text))
    #expect(SystemClipboardSecretDetector.containsSecret(in: text + suffix))
  }
}
