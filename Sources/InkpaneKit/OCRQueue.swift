import CoreGraphics
import Dispatch
import Foundation

/// Where blocking Vision work (OCR) runs: a few threads of its own, outside Swift's cooperative
/// thread pool, shared by every caller in the process.
///
/// Vision's text recognizer (macOS 27.2) blocks its calling thread on a semaphore until work it
/// started on the cooperative pool has run, and requests for the same detector also wait for
/// each other on one of Vision's serial queues. Called from Swift concurrency (`Task.detached`,
/// any `async` function), each recognition holds a cooperative thread while it waits, and the
/// pool has one per core: as many recognitions at once as there are cores take every pool thread
/// and the process deadlocks, with nothing left to run the work they wait for. Work run here
/// waits on its own threads instead, and `run` suspends its caller rather than blocking it, so
/// the pool always has threads free.
///
/// `maxConcurrent` recognitions run at once; later ones wait in the queue, more urgent tasks
/// first (by the calling task's priority). Vision runs each detector's work one at a time
/// anyway, so more than two at once barely shortens a batch and only holds more threads.
///
/// The blocking entry points (`TextRecognizer.recognize`, `PrivacyFilter.apply`, …) are
/// `noasync`: from `async` code, call their `async` overloads, which come through here, or wrap
/// the blocking call in `run`.
public enum OCRQueue {
    /// How many blocking jobs run at once.
    public static let maxConcurrent = 2

    private static let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "app.inkpane.ocr"
        queue.maxConcurrentOperationCount = maxConcurrent
        return queue
    }()

    /// Runs `work` on the OCR threads and returns its result, without blocking the calling
    /// thread. `priority` (default: the calling task's) sets the thread's quality of service and
    /// the job's place in the queue.
    ///
    /// Not cancellable: once queued, `work` runs and its result is returned, as with the
    /// `Task.detached` jobs this replaces.
    public static func run<T: Sendable>(
        priority: TaskPriority? = nil, _ work: @escaping @Sendable () throws -> T
    ) async throws -> T {
        let priority = priority ?? Task.currentPriority
        return try await withCheckedThrowingContinuation { continuation in
            let operation = BlockOperation { continuation.resume(with: Result { try work() }) }
            operation.qualityOfService = qualityOfService(for: priority)
            operation.queuePriority = queuePriority(for: priority)
            queue.addOperation(operation)
        }
    }

    /// The same for work that can't fail.
    public static func run<T: Sendable>(priority: TaskPriority? = nil, _ work: @escaping @Sendable () -> T) async -> T {
        // `work` can't throw, so neither can this.
        try! await run(priority: priority) { () throws -> T in work() }
    }

    static func qualityOfService(for priority: TaskPriority) -> QualityOfService {
        switch priority {
        case .userInitiated...: .userInitiated
        case .medium...: .default
        case .utility...: .utility
        default: .background
        }
    }

    static func queuePriority(for priority: TaskPriority) -> Operation.QueuePriority {
        switch priority {
        case .high...: .high
        case .medium...: .normal
        case .utility...: .low
        default: .veryLow
        }
    }
}

extension TextRecognizer {
    /// Recognizes text in `image` on `OCRQueue`. Pass `captureFrame` (the global frame the image
    /// covers) to also get screen-space boxes.
    public func recognize(_ image: CGImage, captureFrame: Rect? = nil) async throws -> OCRResult {
        try await OCRQueue.run { try recognize(image, captureFrame: captureFrame) }
    }

    /// `recognize(_:captureFrame:locating:)` on `OCRQueue`.
    public func recognize(
        _ image: CGImage, captureFrame: Rect?, locating: (@Sendable (String) -> [Range<String.Index>])?
    ) async throws -> (result: OCRResult, located: [[Rect]]) {
        try await OCRQueue.run { try recognize(image, captureFrame: captureFrame, locating: locating) }
    }
}

extension PrivacyFilter {
    /// `apply(to:policy:ocr:excludedApps:)` on `OCRQueue`.
    public static func apply(
        to capture: Capture, policy: CapturePolicy, ocr: TextRecognizer?, excludedApps: [String] = []
    ) async throws -> Output {
        try await OCRQueue.run { try apply(to: capture, policy: policy, ocr: ocr, excludedApps: excludedApps) }
    }
}
