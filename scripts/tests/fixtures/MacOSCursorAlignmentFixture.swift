import AppKit
import QuartzCore

// The standalone build omits ComputerUseService and InputSimulation. The fixture
// never supplies a live anchor, so a request for a screen mapping is a test bug.
enum MouseButtonKind { case left, right }
func currentVisualCursorScreenMappings() -> [CGRect] { preconditionFailure("unexpected live anchor") }
func screenStatePointToAppKitGlobalPoint(fromScreenStatePoint: CGPoint, screenMappings: [CGRect]) -> CGPoint {
    preconditionFailure("unexpected live anchor")
}

private func distance(_ a: CGPoint, _ b: CGPoint) -> CGFloat { hypot(a.x - b.x, a.y - b.y) }

private enum Trial: String, CaseIterable {
    case animation, immediate, serial, parallel, slow
    var delayMS: Int {
        switch self {
        case .animation, .immediate: return 0
        case .serial, .parallel: return 2
        case .slow: return 24
        }
    }
}

private struct Result: Encodable {
    let round: Int
    let trial: String
    let simulatedAckMS: Int
    var animationMS = 0.0
    var tailMS = 0.0
    var totalMS = 0.0
    var frames = 0
    var frameMoves = 0
    var endpointMoves = 0
    var clicks = 0
    var coalesced = 0
    var framesWhileWaiting = 0
    var maxCallbackErrorPt: CGFloat = 0
    var maxPanelErrorPt: CGFloat = 0
    var maxFinalTipToTargetPt: CGFloat = 0
    var maxClickToLastMovePt: CGFloat = 0
    var pointerSamplesAwayFromStart = 0
}

// This is a private, flipped view in a never-shown window. Only direct method
// calls are used. Nothing enters NSApplication's event queue or WindowServer.
@MainActor
private final class Receiver: NSView {
    override var isFlipped: Bool { true }
    var lastMove = 0
    var lastPoint: CGPoint?
    var down = false
    var clicks = 0
    var expectedEnd = 0
    var acknowledged = 0
    var maxGap: CGFloat = 0

    private func read(_ event: NSEvent) -> CGPoint {
        precondition(window != nil && event.window === window && !window!.isVisible)
        return convert(event.locationInWindow, from: nil)
    }

    override func mouseMoved(with event: NSEvent) {
        precondition(!down && event.eventNumber > lastMove && lastMove == acknowledged)
        lastMove = event.eventNumber
        lastPoint = read(event)
    }

    override func mouseDown(with event: NSEvent) {
        precondition(!down && expectedEnd > 0 && lastMove == expectedEnd && acknowledged == expectedEnd)
        maxGap = max(maxGap, distance(read(event), lastPoint!))
        down = true
    }

    override func mouseUp(with event: NSEvent) {
        precondition(down && event.window === window)
        down = false
        clicks += 1
    }
}

@main @MainActor
final class CursorAlignmentFixture {
    static var active: CursorAlignmentFixture?
    private let mode: Trial
    private let window: NSWindow
    private let receiver: Receiver
    private let bitmap: NSGraphicsContext
    private var confirmation: Timer?
    private var pending: (id: Int, point: CGPoint)?
    private var result: Result
    private var lastTip: CGPoint?
    private var travelSamples: [CGPoint]?
    private var initialPointer: CGPoint?

    private init(mode: Trial, round: Int, bounds: CGRect) {
        self.mode = mode
        result = Result(round: round, trial: mode.rawValue, simulatedAckMS: mode.delayMS)
        window = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
        window.ignoresMouseEvents = true
        receiver = Receiver(frame: CGRect(origin: .zero, size: bounds.size))
        window.contentView = receiver
        let size = SoftwareCursorGlyphMetrics.windowSize
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width),
            pixelsHigh: Int(size.height), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
            isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        bitmap = NSGraphicsContext(bitmapImageRep: rep)!
    }

    private func event(_ type: NSEvent.EventType, at point: CGPoint, id: Int) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: window.convertPoint(fromScreen: point),
            modifierFlags: [], timestamp: CACurrentMediaTime(), windowNumber: window.windowNumber,
            context: nil, eventNumber: id, clickCount: type == .mouseMoved ? 0 : 1, pressure: 0)!
    }

    // Only the serial control and the end of a move may enter this loop.
    private func waitForReceipt() {
        let deadline = CACurrentMediaTime() + 1
        while let timer = confirmation {
            precondition(CACurrentMediaTime() < deadline, "reader timed out before click")
            RunLoop.current.run(mode: .default, before: timer.fireDate.addingTimeInterval(0.0001))
        }
    }

    private func acknowledge(_ id: Int) {
        precondition(id == receiver.lastMove && receiver.acknowledged < id)
        confirmation = nil
        receiver.acknowledged = id
        if let next = pending {
            pending = nil
            readMove(id: next.id, point: next.point)
        }
    }

    private func readMove(id: Int, point: CGPoint) {
        precondition(confirmation == nil)
        if id == receiver.expectedEnd { result.endpointMoves += 1 }
        else { result.frameMoves += 1 }
        receiver.mouseMoved(with: event(.mouseMoved, at: point, id: id))
        let expected = CGPoint(x: point.x - window.frame.minX, y: window.frame.maxY - point.y)
        result.maxCallbackErrorPt = max(result.maxCallbackErrorPt, distance(receiver.lastPoint!, expected))
        if mode == .immediate {
            acknowledge(id)
            return
        }
        // The existing animation pump runs this one-shot timer while the motion
        // continues. It never starts a second animation or a per-frame worker.
        let delay = Double(mode.delayMS) / 1000
        confirmation = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.acknowledge(id) }
        }
        if mode == .serial { waitForReceipt() }
    }

    func sample(view: NSView, tip: CGPoint) {
        precondition(view.window?.isVisible == false && !window.isVisible)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = bitmap
        view.draw(view.bounds)
        NSGraphicsContext.restoreGraphicsState()
        let anchor = SoftwareCursorGlyphMetrics.tipAnchor
        let origin = view.window!.frame.origin
        let placed = CGPoint(x: origin.x + anchor.x, y: origin.y + anchor.y)
        result.maxPanelErrorPt = max(result.maxPanelErrorPt, distance(placed, tip))
        result.frames += 1
        lastTip = tip
        travelSamples?.append(tip)
        if NSEvent.mouseLocation != initialPointer { result.pointerSamplesAwayFromStart += 1 }
        guard mode != .animation else { return }
        let id = result.frames + result.endpointMoves
        if confirmation == nil {
            readMove(id: id, point: tip)
        } else {
            if pending != nil { result.coalesced += 1 }
            result.framesWhileWaiting += 1
            pending = (id, tip)
        }
    }

    private func finish(at point: CGPoint) {
        // The last spring sample may still be a fraction of a point off. Keep
        // the exact target separate from the count of matched animation frames.
        let endpoint = result.frames + result.endpointMoves + 1
        receiver.expectedEnd = endpoint
        if confirmation == nil {
            readMove(id: endpoint, point: point)
        } else {
            if pending != nil { result.coalesced += 1 }
            pending = (endpoint, point)
        }
        waitForReceipt()
        receiver.mouseDown(with: event(.leftMouseDown, at: point, id: endpoint))
        receiver.mouseUp(with: event(.leftMouseUp, at: point, id: endpoint))
    }

    private func run(_ targets: [CGPoint]) -> Result {
        SoftwareCursorOverlay.reset()
        Self.active = self
        defer {
            Self.active = nil
            SoftwareCursorOverlay.reset()
        }
        initialPointer = NSEvent.mouseLocation
        let start = CACurrentMediaTime()
        for target in targets {
            let previous = result.frames
            let before = CACurrentMediaTime()
            SoftwareCursorOverlay.moveCursor(to: target, in: nil)
            let after = CACurrentMediaTime()
            precondition(result.frames > previous)
            result.animationMS += (after - before) * 1000
            result.maxFinalTipToTargetPt = max(result.maxFinalTipToTargetPt, distance(lastTip!, target))
            if mode != .animation { finish(at: target) }
            result.tailMS += (CACurrentMediaTime() - after) * 1000
        }
        result.totalMS = (CACurrentMediaTime() - start) * 1000
        result.clicks = receiver.clicks
        result.maxClickToLastMovePt = receiver.maxGap
        precondition(result.clicks == (mode == .animation ? 0 : targets.count))
        precondition(mode == .animation || result.frameMoves + result.coalesced == result.frames)
        precondition(result.clicks == result.endpointMoves && result.maxClickToLastMovePt < 0.001)
        precondition(result.maxCallbackErrorPt < 0.001 && !receiver.down && pending == nil)
        precondition(mode != .immediate || result.frameMoves == result.frames)
        precondition(mode != .slow || result.framesWhileWaiting > 0)
        return result
    }

    // Exercise the shipping worker separately from the simulated receiver.
    private func checkTravel(_ targets: [CGPoint]) throws {
        enum Failure: Error { case rejected }
        let started = DispatchSemaphore(value: 0), resume = DispatchSemaphore(value: 0)
        var seen = [CGPoint]()
        let travel = CursorTravel { point in
            seen.append(point)
            if seen.count == 1 {
                started.signal()
                precondition(resume.wait(timeout: .now() + 2) == .success)
            }
        }
        travel.submit(targets[0])
        precondition(started.wait(timeout: .now() + 2) == .success)
        for point in targets.dropFirst() { travel.submit(point) }
        resume.signal()
        try travel.finish()
        precondition(seen == [targets[0], targets.last!])

        let rejected = CursorTravel { _ in throw Failure.rejected }
        rejected.submit(.zero)
        do { try rejected.finish(); fatalError("lost post error") } catch Failure.rejected {}
        let cancelled = CursorTravel { _ in fatalError("posted after reset") }
        SoftwareCursorOverlay.reset()
        cancelled.submit(.zero)
        do { try cancelled.finish(); fatalError("ignored reset") } catch ComputerUseError.stateUnavailable {}
        try CursorTravel.play(nil, to: .zero) { _ in fatalError("unexpected move") }

        Self.active = self
        defer { Self.active = nil; SoftwareCursorOverlay.reset() }
        var counts = [Int]()
        for target in targets {
            travelSamples = []
            var sent = [CGPoint]()
            let endpoint = CGPoint(x: target.x - 2000, y: 1000 - target.y)
            try CursorTravel.play(VisualCursorTarget(point: target, window: nil), to: endpoint) { point in
                sent.append(point)
                Thread.sleep(forTimeInterval: 0.002)
            }
            // A coalesced stream must be an ordered subset of the rendered tips.
            var samples = travelSamples!.makeIterator()
            for point in sent {
                let tip = CGPoint(x: point.x + 2000, y: 1000 - point.y)
                while true {
                    guard let sample = samples.next() else { fatalError("unmatched input position") }
                    if distance(sample, tip) < 0.0001 { break }
                }
            }
            counts.append(sent.count)
        }
        precondition(counts.reduce(0, +) > 1)
        print("CursorTravel passed. Posted moves per target: \(counts)")
    }

    static func main() throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        guard let frame = NSScreen.main?.visibleFrame else { fatalError("macOS display required") }
        let bounds = frame.insetBy(dx: 90, dy: 90)
        precondition(bounds.width > 200 && bounds.height > 160)
        let targets = [(0.1, 0.5), (0.78, 0.84), (0.82, 0.72), (0.26, 0.2),
                       (0.52, 0.54), (0.56, 0.54), (0.9, 0.12)].map { x, y in
            CGPoint(x: bounds.minX + x * bounds.width, y: bounds.minY + y * bounds.height)
        }
        if CommandLine.arguments.contains("--travel") {
            try CursorAlignmentFixture(mode: .animation, round: 0, bounds: frame).checkTravel(targets)
            return
        }
        _ = CursorAlignmentFixture(mode: .parallel, round: 0, bounds: frame).run([targets[0]])
        var rows: [Result] = []
        let modes = Trial.allCases
        for round in 0..<modes.count {
            for i in modes.indices {
                let mode = modes[(i + round) % modes.count]
                rows.append(autoreleasepool {
                    CursorAlignmentFixture(mode: mode, round: round + 1, bounds: frame).run(targets)
                })
            }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        print(String(decoding: try encoder.encode(rows), as: UTF8.self))
    }
}
