import AppKit
import InputMethodKit
import RillInputMethodContracts
import RillInputMethodKit

@main
@MainActor
enum RillInputMethodMain {
  static func main() {
    let library = Bundle.main.bundleURL.appendingPathComponent(
      "Contents/Frameworks/librime.1.dylib")
    let arguments = Array(CommandLine.arguments.dropFirst())
    if arguments.first == "--refresh-dictionaries" {
      do {
        guard arguments.count <= 2 else { exit(64) }
        let directory = arguments.count == 2 ? URL(fileURLWithPath: arguments[1]) : InputMethodPaths.dataDirectory
        try RimeEngine.refreshInHelper(library: library, directory: directory)
      } catch RimeEngine.EngineError.alreadyRunning {
        guard arguments.count == 1 else { exit(75) }
        DistributedNotificationCenter.default().postNotificationName(RimeDictionaryExchange.notification, object: nil, userInfo: nil, deliverImmediately: true)
      } catch { exit(1) }
      return
    }
    if arguments.first == "--probe-profile" {
      do {
        guard arguments.count == 4 else { throw CocoaError(.fileReadInvalidFileName) }
        let inputs = try JSONDecoder().decode(
          [String].self, from: Data(contentsOf: URL(fileURLWithPath: arguments[2])))
        let results = try RimeProfileProbe.replay(
          library: library, directory: URL(fileURLWithPath: arguments[1]), inputs: inputs)
        try JSONEncoder().encode(results).write(
          to: URL(fileURLWithPath: arguments[3]), options: .atomic)
      } catch { exit(1) }
      return
    }
    let application = NSApplication.shared
    let lifecycle = InputMethodLifecycle()
    application.delegate = lifecycle
    application.setActivationPolicy(.accessory)
    let startup = Task {
      do {
        let engine = try await RimeEngine.startInputMethod(library: library, directory: InputMethodPaths.dataDirectory)
        RillInputController.engine = engine
        engine.observeSyncRequests()
        RillInputController.learning = try? InputMethodLearningClient()
        lifecycle.server = IMKServer(name: InputMethodPaths.connectionName, bundleIdentifier: InputMethodPaths.bundleIdentifier)
      } catch {
        NSLog("Rill input method cannot open its imported profile.")
        application.terminate(nil)
      }
    }
    withExtendedLifetime(lifecycle) { application.run() }
    startup.cancel()
    lifecycle.shutdown()
  }
}

@MainActor
private final class InputMethodLifecycle: NSObject, NSApplicationDelegate {
  var server: IMKServer?
  private var stopped = false
  func applicationWillTerminate(_ notification: Notification) { shutdown() }
  func shutdown() {
    guard !stopped else { return }
    stopped = true
    RillInputController.learning?.shutdown()
    RillInputController.engine?.shutdown()
    RillInputController.learning = nil
    RillInputController.engine = nil
  }
}
