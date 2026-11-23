import Dispatch
import Foundation
import os
import Testing

@testable import InkpaneKit

/// More recognitions at once than there are cooperative threads. Before `OCRQueue`, each one
/// blocked a cooperative thread inside Vision, which waits for work of its own on that pool, so
/// this hung for good (one thread on a semaphore in TextRecognition, the rest on Vision's serial
/// detector queue). The waits below run on a dispatch thread, not the pool: a starved pool can't
/// run the test's own code or its time limit, so a hang stops the test process with a message
/// instead of hanging the run.
@Suite struct OCRConcurrencyTests {
    static var count: Int { ProcessInfo.processInfo.activeProcessorCount + 2 }

    @Test(.timeLimit(.minutes(2))) func moreRecognitionsThanCoresFinish() async throws {
        let image = try ImageUtilities.loadImage(at: Fixtures.ocrSample)
        let expected = try await TextRecognizer().recognize(image)
        let results = await waitOffPool { done in
            for _ in 0..<Self.count {
                Task.detached { done(await result { try await TextRecognizer().recognize(image) }) }
            }
        }
        #expect(results.count == Self.count)
        for result in results { #expect(Self.reading(try result.get()) == Self.reading(expected)) }
    }

    @Test(.timeLimit(.minutes(2))) func moreRedactionsThanCoresFinish() async throws {
        let image = try ImageUtilities.loadImage(at: Fixtures.ocrSample)
        let capture = Capture(image: image, kind: .region, frame: Rect(x: 0, y: 0, width: 800, height: 300), scale: 1)
        let policy = CapturePolicy(redaction: RedactionOptions(emails: true, phoneNumbers: true, secureFields: false))
        let expected = try await PrivacyFilter.apply(to: capture, policy: policy, ocr: TextRecognizer()).ocr
        let results = await waitOffPool { done in
            for _ in 0..<Self.count {
                Task.detached { done(await result { try await PrivacyFilter.apply(to: capture, policy: policy, ocr: TextRecognizer()).ocr }) }
            }
        }
        #expect(results.count == Self.count)
        for result in results { #expect(Self.reading(try result.get()) == Self.reading(expected)) }
    }

    /// What must match between readings: the lines' text and where they are (to the pixel).
    /// Confidences aren't compared: Vision may schedule the same image differently under load.
    static func reading(_ result: OCRResult?) -> [String] {
        (result?.lines ?? []).map { line in
            let box = line.pixelBox
            return "\(line.text) @ \(Int(box.x.rounded())),\(Int(box.y.rounded())) \(Int(box.width.rounded()))×\(Int(box.height.rounded()))"
        }
    }

    @Test func runsAtMostMaxConcurrentJobs() async throws {
        let running = OSAllocatedUnfairLock(initialState: (now: 0, most: 0))
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<(OCRQueue.maxConcurrent * 4) {
                group.addTask {
                    try await OCRQueue.run {
                        running.withLock { $0.now += 1; $0.most = max($0.most, $0.now) }
                        // Stay until the queue is full (or a second passes), so the jobs overlap
                        // even on a busy machine; more than the limit would show up in `most`.
                        let deadline = Date().addingTimeInterval(1)
                        while running.withLock({ $0.now }) < OCRQueue.maxConcurrent, Date() < deadline {
                            Thread.sleep(forTimeInterval: 0.005)
                        }
                        Thread.sleep(forTimeInterval: 0.02)
                        running.withLock { $0.now -= 1 }
                    }
                }
            }
            try await group.waitForAll()
        }
        #expect(running.withLock { $0.most } == OCRQueue.maxConcurrent)
    }

    @Test func runReturnsAndThrows() async throws {
        #expect(await OCRQueue.run { 42 } == 42)
        await #expect(throws: InkpaneError.imageEncodingFailed) { try await OCRQueue.run { throw InkpaneError.imageEncodingFailed } }
    }

    @Test func prioritiesMapToQueueOrderAndQoS() {
        #expect(OCRQueue.queuePriority(for: .userInitiated) == .high)
        #expect(OCRQueue.queuePriority(for: .medium) == .normal)
        #expect(OCRQueue.queuePriority(for: .utility) == .low)
        #expect(OCRQueue.queuePriority(for: .background) == .veryLow)
        #expect(OCRQueue.qualityOfService(for: .userInitiated) == .userInitiated)
        #expect(OCRQueue.qualityOfService(for: .utility) == .utility)
    }

    /// Starts `Self.count` jobs through `start` and waits for all of them on a dispatch thread.
    /// After a minute it stops the process: with the pool starved nothing else would.
    private func waitOffPool<T: Sendable>(
        _ start: (@escaping @Sendable (T) -> Void) -> Void
    ) async -> [T] {
        let group = DispatchGroup()
        let results = OSAllocatedUnfairLock<[T]>(initialState: [])
        for _ in 0..<Self.count { group.enter() }
        start { result in
            results.withLock { $0.append(result) }
            group.leave()
        }
        let count = Self.count
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                guard group.wait(timeout: .now() + 60) == .success else {
                    fatalError("OCR deadlocked: \(count) concurrent recognitions didn't finish in a minute")
                }
                continuation.resume()
            }
        }
        return results.withLock { $0 }
    }
}

private func result<T>(_ body: () async throws -> T) async -> Result<T, any Error> {
    do { return .success(try await body()) } catch { return .failure(error) }
}
