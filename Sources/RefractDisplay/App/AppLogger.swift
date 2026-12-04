import os

enum AppLogger {
    private static let logger = Logger(subsystem: "local.kosei.RefractDisplay", category: "app")

    static func log(_ message: String) {
        logger.info("\(message, privacy: .public)")
    }
}
