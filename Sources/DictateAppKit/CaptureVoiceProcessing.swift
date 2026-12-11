import Foundation

/// Capture-unit factory boundary. Tests supply units that never touch devices.
struct CaptureInputUnit {
    var start: () throws -> Void
    var dispose: () -> Void
}

enum CaptureVoiceProcessing {
    enum Unit: String { case halout }
}
