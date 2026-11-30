import AppKit

MainActor.assumeIsolated {
    let application = NSApplication.shared
    let delegate = PrototypeApp()
    application.setActivationPolicy(.regular)
    application.delegate = delegate
    withExtendedLifetime(delegate) { application.run() }
}
