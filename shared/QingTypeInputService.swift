import AppKit
import Darwin

enum QingTypeInputService {
  static func launchConfiguration() -> NSWorkspace.OpenConfiguration {
    let configuration = NSWorkspace.OpenConfiguration()
    configuration.activates = false
    // A hidden launch can leave IMK composition active with no candidate UI.
    configuration.hides = false
    return configuration
  }

  static func running(bundleIdentifier: String = QingTypeAppInstallation.bundleID) -> [NSRunningApplication] {
    NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier)
      .filter { !hasExited($0.processIdentifier) }
  }

  static func hasExited(_ pid: pid_t) -> Bool {
    // AppKit can retain a quitting application after the process is gone.
    // Signal 0 only checks existence. Unknown or inaccessible PIDs stay blocked.
    pid > 0 && kill(pid, 0) == -1 && errno == ESRCH
  }
}
