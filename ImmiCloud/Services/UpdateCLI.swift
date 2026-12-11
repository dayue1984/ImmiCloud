import Foundation

/// Headless entry points, so the updater can be exercised without clicking through the UI:
///   ImmiCloud --update-check     print the latest release and whether it is newer
///   ImmiCloud --update-install   download, verify and replace the running bundle
enum UpdateCLI {
    static func run() -> Never {
        let install = CommandLine.arguments.contains("--update-install")

        Task { @MainActor in
            let service = UpdateService.shared
            do {
                guard let release = try await service.fetchLatestRelease() else {
                    print("releases: none published")
                    exit(3)
                }

                let current = AppVersion.marketing
                let newer = UpdateService.isNewer(release.version, than: current)
                print("current=\(current) latest=\(release.version) newer=\(newer) " +
                      "asset=\(release.assetURL.lastPathComponent) bytes=\(release.assetSize)")

                guard install else { exit(newer ? 0 : 10) }
                guard newer else { exit(10) }

                await service.install(release)
                if case .failed(let message) = service.phase {
                    print("install failed: \(message)")
                    exit(1)
                }
                // install() exits the process on success; getting here means it did not.
                print("unexpected phase after install")
                exit(2)
            } catch {
                print("error: \(error.localizedDescription)")
                exit(1)
            }
        }

        dispatchMain()
    }
}
