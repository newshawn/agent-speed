import Foundation

/// Command-line launch flags.
struct LaunchOptions: Sendable {
    var demo = false
    /// `--check-updates-now`: run a manual update check right after launch.
    var checkUpdatesNow = false
    /// `--install-update-now`: check, then install an available update without waiting for the button.
    var installUpdateNow = false

    static func parse(_ arguments: [String] = CommandLine.arguments) -> LaunchOptions {
        var options = LaunchOptions()
        for argument in arguments.dropFirst() {
            switch argument {
            case "--demo":
                options.demo = true
            case "--check-updates-now":
                options.checkUpdatesNow = true
            case "--install-update-now":
                options.installUpdateNow = true
            default:
                continue
            }
        }
        return options
    }
}
