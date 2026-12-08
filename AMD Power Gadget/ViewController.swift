//
//  ViewController.swift
//  AMD Power Gadget
//
//  Created by trulyspinach on 2/22/20.
//

import Cocoa
import IOKit

class ViewController: NSViewController, NSWindowDelegate {
    
    @IBOutlet weak var scrollView: NSScrollView!
    @IBOutlet weak var contentView: NSView!
    
    @IBOutlet weak var subtitleLabel: NSTextField!
    
    @IBOutlet weak var frequencyGraphView: GraphView!
    @IBOutlet weak var temperatureGraphView: GraphView!
    @IBOutlet weak var powerGraphView: GraphView!
    
    
    @IBOutlet weak var frequencyLabel: NSTextField!
    @IBOutlet weak var temperatureLabel: NSTextField!
    @IBOutlet weak var powerLabel: NSTextField!

    @IBOutlet weak var vsView: NSVisualEffectView!
    
    var timer : Timer?
    
    var freqLine : Int = 0
    var freqMaxLine : Int = 0
    var tempLine : Int = 0
    var pwrLine : Int = 0
    
    var timeStart : Double = 0
    static var activeSelf : ViewController?
    static func launch(forceFocus: Bool = false) {
        if let vc = ViewController.activeSelf {
            vc.view.window?.orderFrontRegardless()
        } else {
            let mainStoryboard = NSStoryboard.init(name: NSStoryboard.Name("Main"), bundle: nil)
            let controller = mainStoryboard.instantiateController(withIdentifier: NSStoryboard.SceneIdentifier("AMDPowerGadget")) as! NSWindowController
            controller.showWindow(self)
            if forceFocus { controller.window?.orderFrontRegardless() }
        }
    }
    
    override func viewDidLoad() {
        super.viewDidLoad()
        
        
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true, block: { (_) in
            self.sampleData(forced: true)
        })
        
        scrollView.scroll(NSPoint(x: 0,y: 0))
        
        
        subtitleLabel.stringValue = ProcessorModel.sysctlString(key: "machdep.cpu.brand_string")
        
        frequencyGraphView.setup()
        freqMaxLine = frequencyGraphView.addLine()
        freqLine = frequencyGraphView.addLine()
        
        powerGraphView.setup()
        pwrLine = powerGraphView.addLine()
        
        temperatureGraphView.setup()
        tempLine = temperatureGraphView.addLine()
        
        ViewController.activeSelf = self
        
        timeStart = Date.timeIntervalSinceReferenceDate
        
        toggleTranslucency(enabled: UserDefaults.standard.bool(forKey: "usetranslucency"))
        
        sampleData(forced: true)
        sampleData(forced: true)
        sampleData(forced: true)
        
        AppDelegate.updateDockIcon()
    }
    
    override func viewWillAppear() {
        view.window?.delegate = self
        view.window?.isMovableByWindowBackground = true
    }

    private var arranged = false

    /// 0.7.7 (FR-A9): The three graphs sit side by side instead of one above the other, so the
    /// window is wide and short instead of 770 pt tall, and it can be resized freely. The
    /// storyboard's single vertical column (fixed 370 pt wide) is rebuilt around the same views.
    private func arrangeGraphsHorizontally() {
        guard !arranged, let window = view.window,
              let oldColumn = frequencyGraphView.superview as? NSStackView,
              let header = oldColumn.arrangedSubviews.first,
              let footer = oldColumn.arrangedSubviews.last,
              header !== frequencyGraphView, footer !== powerGraphView else { return }
        arranged = true

        let graphs: [NSView] = [frequencyGraphView, temperatureGraphView, powerGraphView]
        for item in [header] + graphs + [footer] {
            oldColumn.removeArrangedSubview(item)
            item.removeFromSuperview()
        }

        let row = NSStackView(views: graphs)
        row.orientation = .horizontal
        row.distribution = .fillEqually
        row.alignment = .top
        row.spacing = 16
        row.translatesAutoresizingMaskIntoConstraints = false

        let column = NSStackView(views: [header, row, footer])
        column.orientation = .vertical
        column.alignment = .centerX
        column.spacing = 20
        column.translatesAutoresizingMaskIntoConstraints = false

        let document = FlippedDocumentView()
        document.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(column)
        scrollView.documentView = document
        let clip = scrollView.contentView
        NSLayoutConstraint.activate([
            document.leadingAnchor.constraint(equalTo: clip.leadingAnchor),
            document.trailingAnchor.constraint(equalTo: clip.trailingAnchor),
            document.topAnchor.constraint(equalTo: clip.topAnchor),
            column.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: 20),
            column.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -20),
            column.topAnchor.constraint(equalTo: document.topAnchor, constant: 20),
            column.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -20),
            header.widthAnchor.constraint(equalTo: column.widthAnchor),
            footer.heightAnchor.constraint(equalToConstant: 74),
            footer.widthAnchor.constraint(equalToConstant: 370),
            row.widthAnchor.constraint(equalTo: column.widthAnchor)
        ])

        let available = (window.screen ?? NSScreen.main)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1400, height: 900)
        let width = min(1240, available.width - 40)
        window.contentMinSize = NSSize(width: 760, height: 320)
        window.setContentSize(NSSize(width: width, height: 440))
        view.layoutSubtreeIfNeeded()
        let chromeHeight = window.frame.height - window.contentRect(forFrameRect: window.frame).height
        let height = min(document.fittingSize.height, available.height - chromeHeight - 20)
        window.setContentSize(NSSize(width: width, height: max(320, height)))
        window.center()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        arrangeGraphsHorizontally()
    }
    
    override var representedObject: Any? {
        didSet {
            // Update the view, if already loaded.
        }
    }
    
    func toggleTranslucency(enabled : Bool) {
        vsView.state = enabled ? .active : .inactive
        
        scrollView.drawsBackground = !enabled
    }
    
    func sampleData(forced : Bool){
        let numberOfCores = ProcessorModel.shared.getNumOfCore()
        let outputStr: [Float] = ProcessorModel.shared.getMetric(forced: forced)

        // 0.7.6 (FR-A2): Short or empty metric data (or zero cores) crashed here.
        let frequencies = ProcessorModel.shared.coreFrequencies(from: outputStr)
        guard outputStr.count >= 2, !frequencies.isEmpty else { return }
        let power = outputStr[0]
        let temperature = outputStr[1]
        
        let relTime = Date.timeIntervalSinceReferenceDate - timeStart
        if power < 1000 {
            powerGraphView.addData(forline: pwrLine, x: relTime, y: Double(power))
        }

        temperatureGraphView.addData(forline: tempLine, x: relTime, y: Double(temperature))
        
        let meanFre = Double(frequencies.reduce(0, +) / Float(frequencies.count))
        let maxFre = Double(frequencies.max() ?? 0)
        frequencyGraphView.addData(forline: freqMaxLine, x: relTime, y: maxFre)
        frequencyGraphView.addData(forline: freqLine, x: relTime, y: meanFre)
        
        frequencyLabel.stringValue = String(format: NSLocalizedString("Average of %d Cores: %.2f GHz, Max: %.2f GHz",
                                                                      comment: "Average and maximum core frequency summary"),
                                            numberOfCores, meanFre * 0.001, maxFre * 0.001)


        temperatureLabel.stringValue = String(format: NSLocalizedString("%.2f °C", comment: "Temperature reading"), temperature)
        powerLabel.stringValue = String(format: NSLocalizedString("%.2f Watt", comment: "Power consumption reading"), power)
    }
    
    @IBAction func launchPowerTool(_ sender: Any) {
        PowerToolViewController.launch()
    }

    func windowWillClose(_ notification: Notification) {
        // 0.7.6 (FR-A6): Stop sampling once the window is gone.
        timer?.invalidate()
        timer = nil
        ViewController.activeSelf = nil
        AppDelegate.updateDockIcon()
    }
    
    @IBAction func buttonPressed(_ sender: Any) {
        NSWorkspace.shared.open(URL(string: "https://github.com/trulyspinach/SMCAMDProcessor")!)
    }
    
    
}

/// A document view whose origin is its top-left corner, so scrolled content starts at the top.
final class FlippedDocumentView: NSView {
    override var isFlipped: Bool { true }
}
