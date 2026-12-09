//
//  MetricGraphGrid.swift
//  AMD Power Gadget
//
//  0.7.7 (FR-A10): The live graphs of the former Power Gadget window, now in the main window
//  next to the controls: Frequency, Temperature, Power and Fan in a 2 x 2 grid that follows
//  the window's size. Colours are the ones the old storyboard graphs used; Fan is new.
//
//  Fan readings:
//    ASUS laptops with AsusSMC   F0Ac (CPU fan) and F1Ac (GPU fan, when the key exists)
//    Super I/O desktops          the fastest fan, once the SMC Fans window has found the chip
//                                (the chip probe needs approval, so it is not started here)
//

import Cocoa

final class MetricGraphGrid: NSView {

    private struct Palette {
        var background: (NSColor, NSColor)
        var fill1: NSColor
        var fill2: NSColor = NSColor(white: 0.157, alpha: 1)
        var line1: NSColor = .white
        var line2: NSColor = .white
        var top: CGFloat = 0.6
    }

    /// Line colours of the fan graph: CPU fan, GPU fan.
    private static let fanLineColors: [NSColor] = [.white, NSColor(srgbRed: 0.45, green: 0.86, blue: 0.78, alpha: 1)]

    private static func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> NSColor {
        NSColor(srgbRed: r, green: g, blue: b, alpha: 1)
    }

    private let frequencyGraph: GraphView
    private let temperatureGraph: GraphView
    private let powerGraph: GraphView
    private let fanGraph: GraphView
    private let frequencyLabel = MetricGraphGrid.valueLabel()
    private let temperatureLabel = MetricGraphGrid.valueLabel()
    private let powerLabel = MetricGraphGrid.valueLabel()
    private let fanLabel = MetricGraphGrid.valueLabel()

    private var frequencyMaxLine = 0, frequencyMeanLine = 0, temperatureLine = 0, powerLine = 0
    private var fanLines: [Int] = []

    private enum FanSource {
        case asus([AsusFan])
        case superIO
    }
    private let fanSource: FanSource
    private var superIOFanCount: Int?
    private let timeStart = Date.timeIntervalSinceReferenceDate

    override init(frame frameRect: NSRect) {
        let rgb = MetricGraphGrid.rgb
        frequencyGraph = MetricGraphGrid.graph(Palette(background: (rgb(0.204, 0.188, 0.2), rgb(0.341, 0.122, 0.247)),
                                                       fill1: rgb(0.309, 0.1, 0.09),
                                                       line1: rgb(0.607, 0.191, 0.176)))
        temperatureGraph = MetricGraphGrid.graph(Palette(background: (rgb(0.097, 0.125, 0.129), rgb(0.157, 0.217, 0.422)),
                                                         fill1: NSColor(white: 0.157, alpha: 1)))
        powerGraph = MetricGraphGrid.graph(Palette(background: (rgb(0.129, 0, 0), rgb(0.329, 0.325, 0.343)),
                                                   fill1: NSColor(white: 0.157, alpha: 1), top: 0.65))
        fanGraph = MetricGraphGrid.graph(Palette(background: (rgb(0.05, 0.13, 0.12), rgb(0.09, 0.32, 0.29)),
                                                 fill1: NSColor(white: 0.157, alpha: 1),
                                                 fill2: .clear,
                                                 line1: MetricGraphGrid.fanLineColors[0],
                                                 line2: MetricGraphGrid.fanLineColors[1]))

        if AsusSMC.shared.isLoaded {
            let smc = AppleSMCConnection()
            let fans = AsusFan.allCases.filter { smc?.keySize($0.speedKey) == 2 }
            fanSource = .asus(fans)
        } else {
            fanSource = .superIO
        }

        super.init(frame: frameRect)

        let cells: [(GraphView, String, NSTextField)] = [
            (frequencyGraph, NSLocalizedString("Frequency", comment: "Title of the frequency graph"), frequencyLabel),
            (temperatureGraph, NSLocalizedString("Temperature", comment: "Title of the temperature graph"), temperatureLabel),
            (powerGraph, NSLocalizedString("Power", comment: "Title of the power graph"), powerLabel),
            (fanGraph, NSLocalizedString("Fan", comment: "Title of the fan speed graph"), fanLabel)
        ]
        for (graph, title, label) in cells { MetricGraphGrid.addLabels(to: graph, title: title, value: label) }

        let top = MetricGraphGrid.row(frequencyGraph, temperatureGraph)
        let bottom = MetricGraphGrid.row(powerGraph, fanGraph)
        let column = NSStackView(views: [top, bottom])
        column.orientation = .vertical
        column.distribution = .fillEqually
        column.spacing = 12
        column.translatesAutoresizingMaskIntoConstraints = false
        addSubview(column)
        NSLayoutConstraint.activate([
            column.leadingAnchor.constraint(equalTo: leadingAnchor),
            column.trailingAnchor.constraint(equalTo: trailingAnchor),
            column.topAnchor.constraint(equalTo: topAnchor),
            column.bottomAnchor.constraint(equalTo: bottomAnchor),
            top.widthAnchor.constraint(equalTo: column.widthAnchor),
            bottom.widthAnchor.constraint(equalTo: column.widthAnchor)
        ])

        for graph in [frequencyGraph, temperatureGraph, powerGraph, fanGraph] { graph.setup() }
        frequencyMaxLine = frequencyGraph.addLine()
        frequencyMeanLine = frequencyGraph.addLine()
        temperatureLine = temperatureGraph.addLine()
        powerLine = powerGraph.addLine()
        switch fanSource {
        case .asus(let fans): fanLines = fans.map { _ in fanGraph.addLine() }
        case .superIO: fanLines = [fanGraph.addLine()]
        }
        if fanLines.isEmpty { fanLabel.stringValue = NSLocalizedString("No fan sensor", comment: "Fan graph label when no fan speed can be read") }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// Add one sample to every graph; call once a second.
    func sample(metric: [Float]) {
        let time = Date.timeIntervalSinceReferenceDate - timeStart
        let frequencies = ProcessorModel.shared.coreFrequencies(from: metric)
        if metric.count >= 2, !frequencies.isEmpty {
            let power = metric[0], temperature = metric[1]
            if power < 1000 { powerGraph.addData(forline: powerLine, x: time, y: Double(power)) }
            temperatureGraph.addData(forline: temperatureLine, x: time, y: Double(temperature))
            let mean = Double(frequencies.reduce(0, +) / Float(frequencies.count))
            let fastest = Double(frequencies.max() ?? 0)
            frequencyGraph.addData(forline: frequencyMaxLine, x: time, y: fastest)
            frequencyGraph.addData(forline: frequencyMeanLine, x: time, y: mean)
            frequencyLabel.stringValue = String(format: NSLocalizedString("Avg %.2f GHz, Max %.2f GHz (%d cores)", comment: "Frequency graph summary"),
                                                mean * 0.001, fastest * 0.001, frequencies.count)
            temperatureLabel.stringValue = String(format: NSLocalizedString("%.2f °C", comment: "Temperature reading"), temperature)
            powerLabel.stringValue = String(format: NSLocalizedString("%.2f Watt", comment: "Power consumption reading"), power)
        }
        sampleFans(time: time)
    }

    private func sampleFans(time: Double) {
        switch fanSource {
        case .asus(let fans):
            guard !fans.isEmpty else { return }
            // A stopped fan reads 0 and is left out of fanSpeeds.
            let speeds = AsusSMC.shared.readLiveReadings().fanSpeeds
            // Each fan's text takes its line's colour, as a legend.
            let style = NSMutableParagraphStyle()
            style.lineBreakMode = .byTruncatingTail
            let text = NSMutableAttributedString()
            for (line, fan) in zip(fanLines, fans) {
                let rpm = speeds[fan] ?? 0
                fanGraph.addData(forline: line, x: time, y: Double(rpm))
                if text.length > 0 { text.append(NSAttributedString(string: "   ", attributes: [.font: fanLabel.font as Any])) }
                let part = String(format: NSLocalizedString("%@ %d rpm", comment: "Fan name and speed in the fan graph"),
                                  fan == .cpu ? NSLocalizedString("CPU", comment: "Short CPU fan name") : NSLocalizedString("GPU", comment: "Short GPU fan name"),
                                  rpm)
                let color = MetricGraphGrid.fanLineColors[min(line, MetricGraphGrid.fanLineColors.count - 1)].withAlphaComponent(0.8)
                text.append(NSAttributedString(string: part, attributes: [.font: fanLabel.font as Any, .foregroundColor: color, .paragraphStyle: style]))
            }
            fanLabel.attributedStringValue = text

        case .superIO:
            guard SystemMonitorViewController.superIOConnected else {
                fanLabel.stringValue = NSLocalizedString("Open SMC Fans to start reading fans", comment: "Fan graph label before the Super I/O chip has been found")
                return
            }
            if superIOFanCount == nil {
                superIOFanCount = min(Int(ProcessorModel.shared.kernelGetUInt64(count: 1, selector: 91).first ?? 0), 32)
            }
            guard let count = superIOFanCount, count > 0, let line = fanLines.first else {
                fanLabel.stringValue = NSLocalizedString("No fan sensor", comment: "Fan graph label when no fan speed can be read")
                return
            }
            let rpms = ProcessorModel.shared.kernelGetUInt64(count: count, selector: 93).prefix(count)
            let fastest = Int(min(rpms.max() ?? 0, 100_000))
            fanGraph.addData(forline: line, x: time, y: Double(fastest))
            fanLabel.stringValue = String(format: NSLocalizedString("Fastest of %d: %d rpm", comment: "Fan graph label for Super I/O fans"), count, fastest)
        }
    }

    // MARK: - Building

    private static func graph(_ palette: Palette) -> GraphView {
        let graph = GraphView(frame: NSRect(x: 0, y: 0, width: 300, height: 300))
        graph.translatesAutoresizingMaskIntoConstraints = false
        graph.backgroundColor1 = palette.background.0
        graph.backgroundColor2 = palette.background.1
        graph.foregroundColor1_1 = palette.fill1
        graph.foregroundColor1_2 = .clear
        graph.foregroundColor2_1 = palette.fill2
        graph.foregroundColor2_2 = .clear
        graph.lineColor1 = palette.line1
        graph.lineColor2 = palette.line2
        graph.lineWidth = 1
        graph.dotRadius = 2
        graph.dotFillColor = .black
        graph.dotStrokeColor = .white
        graph.gridWidth = 1
        graph.gridColor = NSColor(srgbRed: 0.988, green: 1, blue: 0.99, alpha: 0.25)
        graph.viewTopPercentage = palette.top
        graph.viewBottomPercentage = 0.1
        graph.setContentHuggingPriority(.defaultLow, for: .horizontal)
        graph.setContentHuggingPriority(.defaultLow, for: .vertical)
        graph.widthAnchor.constraint(greaterThanOrEqualToConstant: 220).isActive = true
        graph.heightAnchor.constraint(greaterThanOrEqualToConstant: 160).isActive = true
        return graph
    }

    private static func row(_ left: NSView, _ right: NSView) -> NSStackView {
        let row = NSStackView(views: [left, right])
        row.orientation = .horizontal
        row.distribution = .fillEqually
        row.alignment = .height
        row.spacing = 12
        return row
    }

    private static func valueLabel() -> NSTextField {
        let label = NSTextField(labelWithString: " ")
        label.font = NSFont(name: "HelveticaNeue-Medium", size: 13) ?? .systemFont(ofSize: 13, weight: .medium)
        label.textColor = NSColor(white: 1, alpha: 0.55)
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        label.cell?.usesSingleLineMode = true
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return label
    }

    private static func addLabels(to graph: GraphView, title: String, value: NSTextField) {
        let titleLabel = NSTextField(labelWithString: title)
        titleLabel.font = NSFont(name: "HelveticaNeue-Bold", size: 22) ?? .boldSystemFont(ofSize: 22)
        titleLabel.textColor = .white
        let stack = NSStackView(views: [titleLabel, value])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        graph.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: graph.leadingAnchor, constant: 15),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: graph.trailingAnchor, constant: -15),
            stack.topAnchor.constraint(equalTo: graph.topAnchor, constant: 10)
        ])
    }
}
