import Foundation

// The sync worker is this same binary in a different mode. Doing the branch here — before
// SwiftUI builds anything — keeps the worker free of NSApplication and windows, and means the
// helper shares the app's code, bundle identifier and signature (so it inherits the Photos
// permission instead of needing its own).
if CommandLine.arguments.contains("--sync-worker") {
    SyncWorkerMain.run()
}

// Headless update paths, used by the release test: no NSApplication, no windows.
if CommandLine.arguments.contains("--update-check") || CommandLine.arguments.contains("--update-install") {
    UpdateCLI.run()
}

ImmiCloudApp.main()
