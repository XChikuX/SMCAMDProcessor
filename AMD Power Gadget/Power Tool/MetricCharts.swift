//
//  MetricCharts.swift
//  AMD Power Gadget
//
//  0.7.7 (FR-A12): The live graphs of the main window (formerly GraphView and
//  CPUPowerStepView).
//
//  The graphs move the way the original GraphView and CPUPowerStepView did (their CALayers
//  animated these same properties):
//  - History: the last `PowerToolModel.maxHistoryPoints` samples. The x axis runs from the
//    second-oldest sample to the newest (the oldest sits just off the left edge), so the first
//    samples stretch across the whole width and close up as the history fills; until there
//    are three samples they sit at the left edge with the line running flat to the right. The
//    x axis glides to each new sample over a second, so the newest point slides in from the
//    right, and the y range eases to a new range (0.9 s, no overshoot).
//  - Cores: the bars glide to each new reading over half a second; the stripes stay put and
//    the top stripe is cut where the bar ends, so the height moves smoothly.
//
//  Speed: each graph computes its own motion (`Motion`). The moving parts (lines, area,
//  markers, core stripes) are Core Animation shape layers whose paths one shared 30 fps
//  display link (`ChartClock`) sets on every frame, so SwiftUI does no work per frame; the
//  clock stops once every motion has settled or the window is hidden. (SwiftUI's own
//  animations, or a Canvas redrawn per frame, re-run the view graph, layout and the window's
//  whole render at the display's full rate: about 12 ms of CPU per frame here.)
//  The still parts (grid labels, core numbers, speed-step rules, wells) are Equatable layers
//  that redraw only when they change, and the y axis snaps to whole grid steps, so it stays
//  put while the data moves inside it and eases only when the data crosses a grid line.
//  With Reduce Motion the graphs jump to each new value instead.
//
//  Colours come from the dynamic pastel palette (Theme.swift), so the graphs follow light,
//  dark and Increase Contrast. VoiceOver gets a summary per graph and one element per core.
//  This is content, so it carries no glass.
//

import AppKit
import QuartzCore
import SwiftUI

/// A content card: a titled block on a pastel surface (not glass).
struct MetricCard<Content: View>: View {
    let title: String
    let symbol: String
    let tint: Color
    var value: String = ""
    var detail: String = ""
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Label(title, systemImage: symbol)
                    .font(.headline)
                    .foregroundStyle(tint)
                Spacer(minLength: 8)
                if !detail.isEmpty {
                    Text(detail)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            if !value.isEmpty {
                Text(value)
                    .font(.system(.title, design: .rounded, weight: .semibold))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
            content
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(PastelCardBackground(tint: tint))
        .accessibilityElement(children: .contain)
    }
}

// MARK: - Shared drawing helpers

enum ChartScale {
    static func label(_ string: String) -> Text {
        Text(string).font(.caption2).foregroundStyle(Color.secondary)
    }

    /// A round step that splits `span` into about `parts` parts (1, 2, 2.5 or 5 times a power of ten).
    static func niceStep(_ span: Double, parts: Double = 3) -> Double {
        let raw = span / parts
        guard raw > 0, raw.isFinite else { return 1 }
        let magnitude = pow(10, floor(log10(raw)))
        for step in [1, 2, 2.5, 5] as [Double] where step * magnitude >= raw { return step * magnitude }
        return 10 * magnitude
    }
}

// MARK: - Motion

/// Numbers moving to a target, readable at any moment: linear over a fixed time, or an
/// ease-in-out over a fixed time. The graphs draw their own frames from it on the shared
/// `ChartClock`, instead of SwiftUI animating them at the display's full rate.
///
/// 0.7.7 (FR-A12): The y range used to follow the original's spring (stiffness 100, damping
/// 7), which overshot and wobbled; the user found it ugly. It now eases: a cubic from rest
/// (smoothstep) that starts gently, glides and settles without overshoot. A move that starts
/// while another is under way keeps its current speed (clamped so it cannot overshoot), so a
/// change of target never jerks.
struct Motion: Equatable {
    /// How long the y range takes to ease to a new range.
    static let yAxisDuration: TimeInterval = 0.9

    enum Curve: Equatable { case linear(TimeInterval), ease(TimeInterval) }

    let curve: Curve
    private(set) var target: [Double]
    private var from: [Double]
    /// Speed at `start`, in value per second (ease only).
    private var velocity: [Double]
    private var start: TimeInterval = -.infinity

    init(_ curve: Curve, value: [Double]) {
        self.curve = curve
        target = value
        from = value
        velocity = value.map { _ in 0 }
    }

    private var duration: TimeInterval {
        switch curve {
        case .linear(let seconds), .ease(let seconds): return seconds
        }
    }

    /// When the motion has settled.
    var end: TimeInterval { start + duration }

    func value(at time: TimeInterval) -> [Double] {
        let elapsed = time - start
        guard elapsed < duration else { return target }
        let u = max(elapsed, 0) / duration
        switch curve {
        case .linear:
            return zip(from, target).map { $0 + ($1 - $0) * u }
        case .ease(let seconds):
            // Cubic Hermite: from `from` at speed `velocity` to `target` at rest.
            let u2 = u * u, u3 = u2 * u
            let h00 = 2 * u3 - 3 * u2 + 1, h10 = u3 - 2 * u2 + u, h01 = 3 * u2 - 2 * u3
            return target.indices.map { i in h00 * from[i] + h10 * seconds * velocity[i] + h01 * target[i] }
        }
    }

    private func speed(at time: TimeInterval) -> [Double] {
        let elapsed = time - start
        guard elapsed >= 0, elapsed < duration, case .ease(let seconds) = curve else { return target.map { _ in 0 } }
        let u = elapsed / seconds, u2 = u * u
        let d00 = 6 * u2 - 6 * u, d10 = 3 * u2 - 4 * u + 1, d01 = 6 * u - 6 * u2
        return target.indices.map { i in (d00 * from[i] + d01 * target[i]) / seconds + d10 * velocity[i] }
    }

    /// Heads for `newTarget` from wherever the motion is at `time`; jumps there when not
    /// `animated` or when the number of values changes.
    mutating func move(to newTarget: [Double], at time: TimeInterval, animated: Bool) {
        guard newTarget != target else { return }
        if animated, newTarget.count == target.count {
            let current = value(at: time)
            let speeds = speed(at: time)
            // Keep the speed only toward the new target, and at most what a cubic can carry
            // without passing it (3 x distance over the duration).
            velocity = newTarget.indices.map { i in
                let distance = newTarget[i] - current[i]
                guard distance != 0, speeds[i] * distance > 0 else { return 0 }
                let limit = 3 * abs(distance) / duration
                return distance > 0 ? min(speeds[i], limit) : max(speeds[i], -limit)
            }
            from = current
            start = time
        } else {
            from = newTarget
            velocity = newTarget.map { _ in 0 }
            start = -.infinity
        }
        target = newTarget
    }
}

/// The one frame clock of all graphs: a display link at 30 frames a second, so every graph
/// draws in the same frame (separate clocks drift apart and together update the window at the
/// display's full rate). It runs only while a motion is under way and the window is visible.
/// 30 frames a second is smooth for these slow moves and half the work of a 60 Hz display.
@Observable
@MainActor
final class ChartClock {
    static let shared = ChartClock()
    static let framesPerSecond: Float = 30
    static var now: TimeInterval { Date.timeIntervalSinceReferenceDate }

    /// The time of the current frame, for SwiftUI views that move (the grid while the y range eases).
    private(set) var time: TimeInterval = ChartClock.now

    @ObservationIgnored private var until: TimeInterval = 0
    @ObservationIgnored private var link: CADisplayLink?
    @ObservationIgnored private let layers = NSHashTable<ChartLayerView>.weakObjects()
    @ObservationIgnored var isVisible = true {
        didSet {
            update()
            if isVisible && !oldValue { drawLayers(at: ChartClock.now) }
        }
    }

    /// Adds a layer-drawn graph; the clock draws it on every frame.
    func add(_ view: ChartLayerView) { layers.add(view) }

    private func drawLayers(at time: TimeInterval) {
        for view in layers.allObjects { view.draw(at: time) }
    }

    /// Keeps the clock running until `end` (a motion's end).
    func run(until end: TimeInterval) {
        guard end.isFinite, end > until else { return }
        until = end
        update()
    }

    private func update() {
        let needed = isVisible && ChartClock.now < until
        if needed, link == nil, let screen = NSScreen.main {
            let link = screen.displayLink(target: self, selector: #selector(tick))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 15, maximum: Self.framesPerSecond, preferred: Self.framesPerSecond)
            link.add(to: .main, forMode: .common)
            self.link = link
            time = ChartClock.now
        } else if !needed, let link {
            link.invalidate()
            self.link = nil
            time = ChartClock.now   // a last frame at the settled values
        }
    }

    @objc private func tick(_ link: CADisplayLink) {
        let now = ChartClock.now
        drawLayers(at: now)
        time = now
        if now >= until { update() }
    }
}

// MARK: - History graph

/// The recent history of one or more series: curved lines with a marker per sample, the first
/// series over a soft area.
struct HistoryChart: View {
    let series: [PowerToolModel.Series]
    let colors: [Color]
    /// Spoken name of the graph.
    let title: String
    /// The smallest value range the y axis shows, so a steady reading is not blown up into noise.
    var minimumSpan: Double = 1
    var format: (Double) -> String = { String(format: "%.0f", $0) }
    var height: CGFloat = 132

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var x = Motion(.linear(1), value: [0, 0])
    @State private var y = Motion(.ease(Motion.yAxisDuration), value: [0, 1])

    /// The x axis as `x = time * scale + offset`, in plot widths: the second-oldest sample at 0
    /// and the newest at 1 (the original's dataXScale and xOffset). Zero until there are three
    /// samples, which puts them all at the left edge.
    private var xTarget: [Double] {
        let times = series.first?.points.map(\.time) ?? []
        guard times.count > 2, let last = times.last, last > times[1] else { return [0, 0] }
        let scale = 1 / (last - times[1])
        return [scale, -times[1] * scale]
    }

    /// The y axis: the data's range, at least `minimumSpan`, with a quarter of headroom, never
    /// below zero for data that is not, and widened to whole grid steps. Snapping to the grid
    /// keeps the axis still while the data moves inside it; it eases only when the data
    /// crosses a grid line.
    private var yScale: (range: [Double], step: Double)? {
        var low = Double.infinity, high = -Double.infinity
        for line in series {
            for point in line.points {
                low = min(low, point.value)
                high = max(high, point.value)
            }
        }
        guard low <= high else { return nil }
        let middle = (low + high) / 2
        let span = max(high - low, minimumSpan) * 1.25
        var bottom = middle - span / 2, top = middle + span / 2
        if low >= 0, bottom < 0 { top -= bottom; bottom = 0 }
        let step = ChartScale.niceStep(top - bottom)
        bottom = (bottom / step + 1e-9).rounded(.down) * step
        top = (top / step - 1e-9).rounded(.up) * step
        return ([bottom, top], step)
    }

    var body: some View {
        let scale = yScale
        let xTarget = self.xTarget
        let yTarget = scale?.range ?? [0, 1]
        HistoryFrame(x: x, y: y, step: scale?.step ?? 1, hasData: scale != nil,
                     series: series, colors: colors, format: format)
            .frame(height: height)
            .onChange(of: xTarget, initial: true) { old, new in
                x.move(to: new, at: ChartClock.now, animated: !reduceMotion && old != new)
                ChartClock.shared.run(until: x.end)
            }
            .onChange(of: yTarget, initial: true) { old, new in
                y.move(to: new, at: ChartClock.now, animated: !reduceMotion && old != new && old != [0, 1])
                ChartClock.shared.run(until: y.end)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(title)
            .accessibilityValue(series.compactMap { line in
                line.points.last.map { "\(line.name) \(format($0.value))" }
            }.joined(separator: ", "))
    }
}

/// A history graph: the grid in SwiftUI (it follows the clock only while the y range eases)
/// and the lines in Core Animation layers that the clock moves every frame.
private struct HistoryFrame: View {
    let x: Motion
    let y: Motion
    let step: Double
    let hasData: Bool
    let series: [PowerToolModel.Series]
    let colors: [Color]
    let format: (Double) -> String

    var body: some View {
        ZStack {
            HistoryGridFrame(y: y, step: step, hasData: hasData, format: format)
            if hasData {
                HistoryLinesLayer(series: series, colors: colors, x: x, y: y)
            }
        }
    }
}

/// The grid at the clock's time while the y range eases, at its target otherwise (then it
/// does not read the clock and is not redrawn on the frames of the x glide).
private struct HistoryGridFrame: View {
    let y: Motion
    let step: Double
    let hasData: Bool
    let format: (Double) -> String

    var body: some View {
        let t = ChartClock.now < y.end ? ChartClock.shared.time : y.end
        let yNow = y.value(at: t)
        HistoryGrid(hasData: hasData, low: yNow[0], high: yNow[1],
                    ticks: HistoryGrid.ticks(low: yNow[0], high: yNow[1], step: step, format: format))
            .equatable()
    }
}

/// Plot area shared by the grid and the lines.
private func historyPlotRect(_ size: CGSize) -> CGRect {
    CGRect(x: 4, y: 8, width: max(size.width - 40 - 8, 1), height: max(size.height - 16, 1))
}

/// Grid lines and their labels. Equatable, so it redraws only when the y range moves (a
/// ease), not on every frame of the x glide.
private struct HistoryGrid: View, Equatable {
    struct Tick: Equatable { let value: Double; let label: String }

    let hasData: Bool
    let low: Double
    let high: Double
    let ticks: [Tick]

    static func ticks(low: Double, high: Double, step: Double, format: (Double) -> String) -> [Tick] {
        guard step > 0, high > low else { return [] }
        var result: [Tick] = []
        // One step beyond each edge, so labels fade out instead of popping while the range eases.
        var value = ((low / step).rounded(.up) - 1) * step
        while value <= high + step, result.count < 24 {
            result.append(Tick(value: value, label: format(abs(value) < step * 1e-6 ? 0 : value)))
            value += step
        }
        return result
    }

    var body: some View {
        Canvas { context, size in
            let plot = historyPlotRect(size)
            guard hasData else {
                context.draw(context.resolve(ChartScale.label(NSLocalizedString("Waiting…", comment: "Graph placeholder before the first sample"))),
                             at: CGPoint(x: plot.midX, y: plot.midY), anchor: .center)
                return
            }
            let span = max(high - low, 1e-6)
            var lines = Path()
            for tick in ticks {
                let lineY = plot.maxY - plot.height * CGFloat((tick.value - low) / span)
                let edge = min(lineY - plot.minY, plot.maxY - lineY)
                let fade = Double(min(max((edge + 7) / 7, 0), 1))
                guard fade > 0 else { continue }
                if edge >= -0.5 {
                    lines.move(to: CGPoint(x: plot.minX, y: lineY))
                    lines.addLine(to: CGPoint(x: plot.maxX, y: lineY))
                }
                var label = context
                label.opacity = fade
                label.draw(label.resolve(ChartScale.label(tick.label)), at: CGPoint(x: plot.maxX + 8, y: lineY), anchor: .leading)
            }
            context.stroke(lines, with: .color(Pastel.grid.opacity(0.16)), lineWidth: 0.5)
        }
    }
}

// MARK: - Layer drawing

/// A graph's moving part, drawn with Core Animation shape layers. The clock sets new paths on
/// every frame; building a path takes microseconds and Core Animation rasterises it outside
/// the app, so a frame costs almost nothing here (a SwiftUI Canvas redraw re-runs the view
/// graph, layout and the window's whole render). Colours are resolved for the view's
/// appearance, so they follow Light, Dark and Increase Contrast.
class ChartLayerView: NSView {
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override var wantsUpdateLayer: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        ChartClock.shared.add(self)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// Draws the frame at `time`. Subclasses set their layers' paths.
    func draw(at time: TimeInterval) {}

    /// Re-resolves colours. Subclasses set their layers' colours.
    func applyColors() {}

    override func layout() {
        super.layout()
        redraw()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        redraw()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        let scale = window?.backingScaleFactor ?? 2
        func apply(_ layer: CALayer) {
            layer.contentsScale = scale
            layer.sublayers?.forEach(apply)
            if let mask = layer.mask { apply(mask) }
        }
        layer.map(apply)
    }

    /// Colours and the current frame, without implicit animations.
    func redraw() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        effectiveAppearance.performAsCurrentDrawingAppearance { applyColors() }
        draw(at: ChartClock.now)
        CATransaction.commit()
    }

    /// A colour of the palette for this view's appearance.
    static func cgColor(_ color: Color, opacity: CGFloat = 1) -> CGColor {
        NSColor(color).cgColor.copy(alpha: NSColor(color).cgColor.alpha * opacity) ?? NSColor(color).cgColor
    }

    static func shapeLayer() -> CAShapeLayer {
        let layer = CAShapeLayer()
        layer.actions = ["path": NSNull(), "fillColor": NSNull(), "strokeColor": NSNull(), "bounds": NSNull(), "position": NSNull(), "frame": NSNull()]
        layer.contentsScale = NSScreen.main?.backingScaleFactor ?? 2
        return layer
    }
}

/// The lines, the area and the markers of a history graph.
private struct HistoryLinesLayer: NSViewRepresentable {
    let series: [PowerToolModel.Series]
    let colors: [Color]
    let x: Motion
    let y: Motion

    func makeNSView(context: Context) -> HistoryLinesView { HistoryLinesView(frame: .zero) }

    func updateNSView(_ view: HistoryLinesView, context: Context) {
        view.update(series: series, colors: colors, x: x, y: y)
    }
}

private final class HistoryLinesView: ChartLayerView {
    private var series: [PowerToolModel.Series] = []
    private var colors: [Color] = []
    private var x = Motion(.linear(1), value: [0, 0])
    private var y = Motion(.ease(Motion.yAxisDuration), value: [0, 1])

    /// Clips the lines to the plot (the oldest sample sits off its left edge).
    private let clip = CALayer()
    private let area = CAGradientLayer()
    private let areaMask = ChartLayerView.shapeLayer()
    /// Per series: line, markers, newest-sample dot.
    private var lines: [(line: CAShapeLayer, markers: CAShapeLayer, dot: CAShapeLayer)] = []

    override init(frame: NSRect) {
        super.init(frame: frame)
        clip.masksToBounds = true
        clip.actions = ["bounds": NSNull(), "position": NSNull(), "frame": NSNull(), "sublayers": NSNull()]
        area.actions = ["bounds": NSNull(), "position": NSNull(), "frame": NSNull(), "colors": NSNull()]
        area.mask = areaMask
        area.startPoint = CGPoint(x: 0.5, y: 0)
        area.endPoint = CGPoint(x: 0.5, y: 1)
        layer?.addSublayer(clip)
    }

    func update(series: [PowerToolModel.Series], colors: [Color], x: Motion, y: Motion) {
        let rebuild = series.count != lines.count || colors != self.colors
        self.series = series
        self.colors = colors
        self.x = x
        self.y = y
        if rebuild {
            lines.forEach { $0.line.removeFromSuperlayer(); $0.markers.removeFromSuperlayer(); $0.dot.removeFromSuperlayer() }
            area.removeFromSuperlayer()
            lines = series.map { _ in (Self.shapeLayer(), Self.shapeLayer(), Self.shapeLayer()) }
            // Drawn from the last series up, so the first ends on top; the area sits under all.
            clip.addSublayer(area)
            for layers in lines.reversed() {
                layers.line.fillColor = nil
                layers.line.lineWidth = 1.75
                layers.line.lineCap = .round
                layers.line.lineJoin = .round
                layers.markers.lineWidth = 1.2
                clip.addSublayer(layers.line)
                clip.addSublayer(layers.markers)
                clip.addSublayer(layers.dot)
            }
        }
        redraw()
    }

    override func applyColors() {
        let surface = Self.cgColor(Pastel.surface)
        for (index, layers) in lines.enumerated() {
            let color = colors.isEmpty ? Self.cgColor(.primary) : Self.cgColor(colors[min(index, colors.count - 1)])
            layers.line.strokeColor = color
            layers.markers.strokeColor = color
            layers.markers.fillColor = surface
            layers.dot.fillColor = color
        }
        if let first = colors.first {
            area.colors = [Self.cgColor(first, opacity: 0.20), Self.cgColor(first, opacity: 0.01)]
        }
    }

    override func draw(at time: TimeInterval) {
        guard !lines.isEmpty else { return }
        let plot = historyPlotRect(bounds.size)
        let clipRect = plot.insetBy(dx: 0, dy: -6)
        clip.frame = clipRect
        area.frame = clip.bounds
        areaMask.frame = clip.bounds
        // Gradient from the plot's top to its bottom, in the clip layer's (flipped) units.
        area.startPoint = CGPoint(x: 0.5, y: 6 / clipRect.height)
        area.endPoint = CGPoint(x: 0.5, y: (6 + plot.height) / clipRect.height)

        let xs = x.value(at: time), ys = y.value(at: time)
        let low = ys[0], span = max(ys[1] - ys[0], 1e-6), scale = xs[0], offset = xs[1]
        // Plot coordinates in the clip layer.
        let left: CGFloat = 0, top: CGFloat = 6, width = plot.width, height = plot.height
        let bottom = top + height, right = width
        let markerRadius: CGFloat = 2.2

        for (index, line) in series.enumerated() where index < lines.count {
            let layers = lines[index]
            let points = line.points.map {
                CGPoint(x: left + width * CGFloat($0.time * scale + offset),
                        y: bottom - height * CGFloat(($0.value - low) / span))
            }
            guard let first = points.first, let last = points.last else {
                layers.line.path = nil; layers.markers.path = nil; layers.dot.path = nil
                continue
            }
            // The line of the original GraphView: a cubic through each sample with both control
            // points 20 % of the way along, level with their sample, so it never overshoots. As
            // in the original, it runs on, level, from the newest sample to the right edge,
            // which shows while a new sample slides in.
            let path = CGMutablePath()
            path.move(to: first)
            var previous = first
            for point in points.dropFirst() {
                let dx = point.x - previous.x
                path.addCurve(to: point,
                              control1: CGPoint(x: previous.x + dx * 0.2, y: previous.y),
                              control2: CGPoint(x: point.x - dx * 0.2, y: point.y))
                previous = point
            }
            let end = CGPoint(x: max(right + 2, last.x), y: last.y)
            path.addLine(to: end)
            layers.line.path = path
            if index == 0 {
                let fill = path.mutableCopy() ?? CGMutablePath()
                fill.addLine(to: CGPoint(x: end.x, y: bottom + 6))
                fill.addLine(to: CGPoint(x: first.x, y: bottom + 6))
                fill.closeSubpath()
                areaMask.path = fill
            }
            let markers = CGMutablePath()
            for p in points where p.x > left - markerRadius {
                markers.addEllipse(in: CGRect(x: p.x - markerRadius, y: p.y - markerRadius, width: markerRadius * 2, height: markerRadius * 2))
            }
            layers.markers.path = markers
            layers.dot.path = CGPath(ellipseIn: CGRect(x: last.x - 3.5, y: last.y - 3.5, width: 7, height: 7), transform: nil)
        }
    }
}

/// A small legend for multi-series graphs: colour swatch plus name. The names carry the
/// meaning; the colour only links them to the lines.
struct ChartLegend: View {
    let items: [(String, Color)]

    var body: some View {
        HStack(spacing: 14) {
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                HStack(spacing: 6) {
                    Capsule().fill(item.1).frame(width: 14, height: 4)
                    Text(item.0).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .accessibilityHidden(true)
    }
}

// MARK: - Core activity

/// One striped column per core: Effective Frequency, with Demand (the core's load, drawn on
/// the same scale) over its lower part, a held peak stripe, and the speed steps as rules.
struct CoreActivityView: View {
    let cores: [PowerToolModel.Core]
    let steps: [PowerToolModel.SpeedStep]

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var bars = Motion(.linear(0.5), value: [])

    private var ceiling: Double {
        let top = max(Double(steps.map(\.clock).max() ?? 0), Double(cores.map(\.peak).max() ?? 0))
        return max(1000, (top * 1.08 / 500).rounded(.up) * 500)
    }

    /// Bar heights as fractions of the plot: frequencies, then demand, then peaks.
    private func targets(ceiling: Double) -> [Double] {
        cores.map { min(Double($0.frequency) / ceiling, 1) } +
        cores.map { min(Double($0.load * $0.frequency) / ceiling, 1) } +
        cores.map { min(Double($0.peak) / ceiling, 1) }
    }

    var body: some View {
        let ceiling = self.ceiling
        let target = targets(ceiling: ceiling)
        let count = cores.count
        ZStack {
            CoreFrame(count: count, ceiling: ceiling, clocks: steps.map(\.clock))
                .equatable()
            CoreBarsFrame(bars: bars, count: count)
        }
        .frame(height: CoreLayout.plotHeight + CoreLayout.footer)
        .onChange(of: target, initial: true) { old, new in
            bars.move(to: new, at: ChartClock.now, animated: !reduceMotion && old != new)
            ChartClock.shared.run(until: bars.end)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(NSLocalizedString("Core activity", comment: "Accessibility label of the per-core chart"))
        .accessibilityChildren {
            HStack {
                ForEach(cores) { core in
                    Color.clear
                        .accessibilityLabel(String(format: NSLocalizedString("Core %d", comment: "Chart accessibility: core number"), core.id))
                        .accessibilityValue(String(format: NSLocalizedString("%d MHz, %d%% load", comment: "Chart accessibility: core frequency and load"),
                                                   Int(core.frequency), Int(core.load * 100)))
                }
            }
        }
    }
}

/// The striped bars, in Core Animation layers that the clock moves every frame.
private struct CoreBarsFrame: NSViewRepresentable {
    let bars: Motion
    let count: Int

    func makeNSView(context: Context) -> CoreStripesView { CoreStripesView(frame: .zero) }

    func updateNSView(_ view: CoreStripesView, context: Context) {
        view.update(bars: bars, count: count)
    }
}

/// Geometry shared by the core chart's layers.
private enum CoreLayout {
    static let gutter: CGFloat = 64
    static let plotHeight: CGFloat = 190
    static let footer: CGFloat = 16
    static let pitch: CGFloat = 4
    static let stripe: CGFloat = 2

    static func plot(_ size: CGSize) -> CGRect {
        CGRect(x: gutter, y: 6, width: max(size.width - gutter, 1), height: plotHeight - 6)
    }

    /// (slot width, column width) for `count` columns.
    static func columns(_ plot: CGRect, count: Int) -> (slot: CGFloat, column: CGFloat) {
        let slot = plot.width / CGFloat(max(count, 1))
        return (slot, max(slot - 3, 2))
    }
}

/// The still parts of the core chart: wells, core numbers and the speed-step rules. Equatable,
/// so it is drawn once and not on every frame of the bars.
private struct CoreFrame: View, Equatable {
    let count: Int
    let ceiling: Double
    let clocks: [Float]

    var body: some View {
        Canvas { context, size in
            let plot = CoreLayout.plot(size)
            let (slot, column) = CoreLayout.columns(plot, count: count)
            var wells = Path()
            for index in 0..<max(count, 1) {
                wells.addRoundedRect(in: CGRect(x: plot.minX + slot * CGFloat(index) + 1.5, y: plot.minY, width: column, height: plot.height),
                                     cornerSize: CGSize(width: 4, height: 4), style: .continuous)
            }
            context.fill(wells, with: .color(Pastel.grid.opacity(0.07)))
            for index in 0..<count {
                context.draw(context.resolve(ChartScale.label("\(index)")),
                             at: CGPoint(x: plot.minX + slot * CGFloat(index) + 1.5 + column / 2, y: plot.maxY + 3), anchor: .top)
            }
            for clock in clocks {
                let y = plot.maxY - plot.height * CGFloat(min(Double(clock) / ceiling, 1))
                var line = Path()
                line.move(to: CGPoint(x: plot.minX, y: y))
                line.addLine(to: CGPoint(x: plot.maxX, y: y))
                context.stroke(line, with: .color(Pastel.grid.opacity(0.45)), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                context.draw(context.resolve(Text(String(format: NSLocalizedString("%d MHz", comment: "Speed step rule label in the core chart"), Int(clock)))
                                .font(.caption.weight(.medium)).monospacedDigit().foregroundStyle(Color.secondary)),
                             at: CGPoint(x: plot.minX - 8, y: y), anchor: .trailing)
            }
        }
        .allowsHitTesting(false)
    }
}

/// The striped bars at one frame of their glide. Stripes sit on a fixed 4 pt pitch from the
/// bottom; the top stripe of a bar is cut where the bar ends, so the height moves smoothly.
/// Demand covers the lower part of each column, so Effective Frequency only draws above it.
private final class CoreStripesView: ChartLayerView {
    private var bars = Motion(.linear(0.5), value: [])
    private var count = 0
    private let demand = ChartLayerView.shapeLayer()
    private let frequency = ChartLayerView.shapeLayer()
    private let peak = ChartLayerView.shapeLayer()

    override init(frame: NSRect) {
        super.init(frame: frame)
        [demand, frequency, peak].forEach { layer?.addSublayer($0) }
    }

    func update(bars: Motion, count: Int) {
        self.bars = bars
        self.count = count
        redraw()
    }

    override func applyColors() {
        demand.fillColor = Self.cgColor(Pastel.coral)
        frequency.fillColor = Self.cgColor(Pastel.sky)
        peak.fillColor = Self.cgColor(Pastel.sky, opacity: 0.55)
    }

    override func draw(at time: TimeInterval) {
        let values = bars.value(at: time)
        guard values.count >= 3 * count, count > 0 else {
            demand.path = nil; frequency.path = nil; peak.path = nil
            return
        }
        let plot = CoreLayout.plot(bounds.size)
        let (slot, column) = CoreLayout.columns(plot, count: count)
        let pitch = CoreLayout.pitch, stripe = CoreLayout.stripe
        let demandPath = CGMutablePath(), frequencyPath = CGMutablePath(), peakPath = CGMutablePath()

        /// Stripes of the column at `x` between heights `from` and `to` (points above the bottom).
        func addStripes(_ path: CGMutablePath, x: CGFloat, from: CGFloat, to: CGFloat) {
            guard to > from else { return }
            var bottom = (from / pitch).rounded(.down) * pitch   // stripe k covers [k*pitch, k*pitch + stripe]
            while bottom < to {
                let low = max(bottom, from), high = min(bottom + stripe, to)
                if high > low {
                    path.addRect(CGRect(x: x, y: plot.maxY - high, width: column, height: high - low))
                }
                bottom += pitch
            }
        }

        for index in 0..<count {
            let x = plot.minX + slot * CGFloat(index) + 1.5
            let f = plot.height * CGFloat(max(min(values[index], 1), 0))
            let d = min(plot.height * CGFloat(max(min(values[count + index], 1), 0)), f)
            addStripes(demandPath, x: x, from: 0, to: d)
            addStripes(frequencyPath, x: x, from: d, to: f)
            // Peak: the stripe at the held peak, while it is above the bar.
            let p = plot.height * CGFloat(max(min(values[2 * count + index], 1), 0))
            if p > f + pitch {
                let bottom = ((p - stripe) / pitch).rounded(.down) * pitch
                peakPath.addRect(CGRect(x: x, y: max(plot.maxY - bottom - stripe, plot.minY), width: column, height: stripe))
            }
        }
        for layer in [demand, frequency, peak] { layer.frame = bounds }
        demand.path = demandPath
        frequency.path = frequencyPath
        peak.path = peakPath
    }
}
