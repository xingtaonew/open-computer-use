import Foundation

struct VisualCursorTarget: Equatable, Sendable {
    let point: CGPoint
    let window: CursorTargetWindow?
    let generation = VisualCursorSupport.generation
    /// The same point expressed relative to the window frame the snapshot
    /// reported. The overlay keeps it so a window that moves before or during
    /// the action can be re-derived instead of drawing on the display the
    /// window just left.
    var anchor: CursorRestingAnchor? = nil

    func requireCurrent() throws {
        guard VisualCursorSupport.isCurrent(generation) else {
            throw ComputerUseError.stateUnavailable("Cursor movement was cancelled before the click.")
        }
    }
}

/// One animation owns one poster. Only the serial worker touches the event
/// source during travel. The caller takes it back after the final barrier.
final class CursorTravel: @unchecked Sendable {
    private let worker = DispatchQueue(label: "ocu.cursor.travel", qos: .userInitiated)
    private let lock = NSLock()
    private var pending: CGPoint?
    private var running = false
    private var failure: Error?
    private let generation: UInt64
    private let post: (CGPoint) throws -> Void

    init(generation: UInt64 = VisualCursorSupport.generation, post: @escaping (CGPoint) throws -> Void) {
        self.generation = generation
        self.post = post
    }

    func submit(_ point: CGPoint) {
        lock.lock()
        defer { lock.unlock() }
        guard failure == nil else { return }
        pending = point
        guard !running else { return }
        running = true
        worker.async { self.drain() }
    }

    private func drain() {
        while true {
            lock.lock()
            guard let point = pending, VisualCursorSupport.isCurrent(generation) else {
                running = false
                lock.unlock()
                return
            }
            pending = nil
            lock.unlock()
            do {
                try post(point)
            } catch {
                lock.withLock {
                    failure = error
                    pending = nil
                    running = false
                }
                return
            }
        }
    }

    func finish() throws {
        try worker.sync {
            if let failure { throw failure }
            guard VisualCursorSupport.isCurrent(generation) else {
                throw ComputerUseError.stateUnavailable("Cursor movement was cancelled before the click.")
            }
        }
    }

    static func play(_ cursor: VisualCursorTarget?, to endpoint: CGPoint,
                     post: @escaping (CGPoint) throws -> Void) throws {
        guard let cursor, VisualCursorSupport.isEnabled else { return }
        let travel = CursorTravel(generation: cursor.generation, post: post)
        let draw: @MainActor @Sendable () -> Bool = {
            guard VisualCursorSupport.isCurrent(travel.generation) else { return false }
            return SoftwareCursorOverlay.moveCursor(to: cursor.point, in: cursor.window, anchor: cursor.anchor) { tip in
                // AppKit and Quartz use points with opposite vertical axes.
                // Referencing the same endpoint also handles negative display origins.
                let point = CGPoint(x: endpoint.x + (tip.x - cursor.point.x),
                                    y: endpoint.y - (tip.y - cursor.point.y))
                if point != endpoint { travel.submit(point) }
            }
        }
        let arrived = Thread.isMainThread ? MainActor.assumeIsolated(draw) : DispatchQueue.main.sync(execute: draw)
        try travel.finish()
        guard arrived else {
            throw ComputerUseError.stateUnavailable("Cursor target changed before the click. Refresh app state.")
        }
        // The original click sequence sends the precise final move, even on
        // short trips or when the last spring sample is slightly off target.
    }
}
