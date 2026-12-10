import Cocoa

enum AppMonitorPrefs {
    @Pref("appmonitor.gauges", default: 2) static var gauges: Int
    /// Rank daemons, agents and helpers that no application owns beside the applications.
    @Pref("appmonitor.showServices", default: true) static var showServices: Bool
    @Pref("appmonitor.refreshInterval", default: 2.0) private static var storedInterval: Double
    static let intervals: [Double] = [1, 2, 5, 10]
    static var refreshInterval: Double {
        get { intervals.contains(storedInterval) ? storedInterval : 2 }
        set { storedInterval = intervals.contains(newValue) ? newValue : 2 }
    }
}

final class AppMonitorModule: NSObject, Module {
    let id = "appmonitor"
    let name = "App Monitor"
    let summary = "See CPU and memory usage grouped by application."
    let symbolName = "chart.bar.fill"
    let tint = NSColor.systemOrange
    private(set) var isRunning = false
    private(set) var snapshot = AppMonitorSnapshot()
    private var timer: Timer?
    private var item: NSStatusItem?
    private var panel: AppMonitorPanel?
    private var sampler: AppSampler?
    private let queue = DispatchQueue(label: "mdeck.appmonitor", qos: .utility)
    private var generation = 0
    private var sampling = false
    private var spacingObserver: NSObjectProtocol?
    /// Bundle icons of services living inside an `.app`, looked up once on the main thread.
    private var serviceIcons: [String: NSImage] = [:]
    private lazy var genericServiceIcon = NSWorkspace.shared.icon(for: .unixExecutable)
    /// The panel was asked for: it appears with the first per-application sample.
    private var pendingOpen = false
    /// The previous refresh sampled every process, so CPU differences can continue from it.
    private var lastWasDetailed = false
    /// What the gauges show now: the image is not redrawn while this is unchanged.
    private var iconKey: [Int]?
    #if DEBUG
    /// `--appmonitor-test`: sample applications without opening the panel.
    var debugDetailed = false
    #endif
    var hasResources: Bool { timer != nil || item != nil || panel != nil || sampler != nil || sampling || spacingObserver != nil }

    func start() {
        guard !isRunning else { return }
        isRunning = true
        generation += 1
        sampler = AppSampler()
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item?.button?.target = self
        item?.button?.action = #selector(togglePanel)
        // Right-click (or Control-click) opens the module's settings.
        item?.button?.sendAction(on: [.leftMouseDown, .rightMouseDown])
        // The Ping dot starting or stopping changes the gauges' leading padding.
        spacingObserver = NotificationCenter.default.addObserver(
            forName: .moduleStateDidChange, object: nil, queue: .main
        ) { [weak self] _ in self?.updateIcon() }
        updateIcon()
        collect()
        restartTimer()
    }

    private func restartTimer() {
        timer?.invalidate()
        timer = nil
        guard isRunning else { return }
        let timer = Timer(timeInterval: AppMonitorPrefs.refreshInterval, repeats: true) { [weak self] _ in self?.collect() }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false
        generation += 1
        timer?.invalidate(); timer = nil
        pendingOpen = false
        lastWasDetailed = false
        iconKey = nil
        panel?.dispose(); panel = nil
        if let spacingObserver { NotificationCenter.default.removeObserver(spacingObserver) }
        spacingObserver = nil
        if let item { NSStatusBar.system.removeStatusItem(item) }
        item = nil
        // Drain the serial queue so disabling leaves no collection running.
        queue.sync {}
        sampler = nil
        sampling = false
        serviceIcons = [:]
        snapshot = AppMonitorSnapshot()
    }

    /// Per-application rankings are only on screen in the panel. While it is closed — nearly
    /// always — a refresh reads the two host-wide counters the gauges draw and nothing else: no
    /// walk over every process, no LaunchServices round trip on the main thread, no `/bin/ps`.
    private var wantsDetail: Bool {
        #if DEBUG
        if debugDetailed { return true }
        #endif
        return pendingOpen || panel?.isVisible == true
    }

    private func collect() {
        guard isRunning, !sampling, let sampler else { return }
        sampling = true
        let token = generation
        let detailed = wantsDetail
        // Differences against a sample taken before the panel was closed would average CPU
        // over the whole time it was closed: start over, and show "Measuring…" for a second.
        let fresh = detailed && !lastWasDetailed
        lastWasDetailed = detailed
        var apps: [MonitoredApp] = []
        if detailed {
            let running = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular && $0.bundleURL != nil && !$0.isTerminated }
            let groups = Dictionary(grouping: running, by: { $0.bundleURL!.path })
            apps = groups.values.map { roots -> MonitoredApp in
                let app = roots[0]
                return MonitoredApp(url: app.bundleURL!, name: app.localizedName ?? app.bundleURL!.deletingPathExtension().lastPathComponent,
                                    icon: app.icon ?? NSWorkspace.shared.icon(forFile: app.bundleURL!.path), roots: roots)
            }
        }
        let services = AppMonitorPrefs.showServices
        let serviceIcon = genericServiceIcon
        queue.async { [weak self] in
            var snapshot: AppMonitorSnapshot
            if detailed {
                if fresh { sampler.resetProcesses() }
                snapshot = sampler.sample(apps: apps, services: services, serviceIcon: serviceIcon)
            } else {
                snapshot = sampler.sampleHost()
            }
            DispatchQueue.main.async {
                guard let self, self.isRunning, self.generation == token else { return }
                self.sampling = false
                guard detailed else {
                    self.snapshot.cpu = snapshot.cpu
                    self.snapshot.memory = snapshot.memory
                    self.updateIcon()
                    // The panel was asked for while this gauge-only refresh was running.
                    if self.pendingOpen { self.collect() }
                    return
                }
                for index in snapshot.apps.indices where snapshot.apps[index].isService && snapshot.apps[index].url.pathExtension == "app" {
                    snapshot.apps[index].icon = self.icon(forBundle: snapshot.apps[index].url.path)
                }
                self.snapshot = snapshot
                self.updateIcon()
                self.showPendingPanel()
                self.panel?.update(snapshot)
                // The first sample after opening has no CPU differences yet: follow up quickly
                // rather than after a whole refresh interval.
                if !snapshot.ready {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                        guard let self, self.generation == token else { return }
                        self.collect()
                    }
                }
            }
        }
    }

    private func showPendingPanel() {
        guard pendingOpen else { return }
        pendingOpen = false
        guard let button = item?.button, let panel else { return }
        panel.update(snapshot)
        panel.show(under: button)
    }

    func updateIcon() {
        let mode = AppMonitorPrefs.gauges
        let values = mode == 0 ? [snapshot.cpu] : mode == 1 ? [snapshot.memory] : [snapshot.cpu, snapshot.memory]
        item?.button?.toolTip = String(format: "App Monitor · CPU %.0f%% · Memory %.0f%%", snapshot.cpu * 100, snapshot.memory * 100)
        // A bar is 14 pt tall, 28 pixels on a Retina display: an unchanged pixel height needs
        // no new image, and no menu bar redraw.
        let key = [mode, StatusItemSpacing.flushLeading ? 1 : 0] + values.map { Int((min(1, max(0, $0)) * 28).rounded()) }
        guard key != iconKey else { return }
        iconKey = key
        let image = NSImage(size: NSSize(width: values.count == 2 ? 21 : 11, height: 18), flipped: false) { rect in
            for (index, value) in values.enumerated() {
                let bar = NSRect(x: CGFloat(index * 10) + 1, y: 1, width: 7, height: 16)
                NSColor.labelColor.setStroke()
                NSBezierPath(roundedRect: bar, xRadius: 1.5, yRadius: 1.5).stroke()
                NSColor.labelColor.setFill()
                NSBezierPath(rect: NSRect(x: bar.minX + 1, y: 2, width: 5, height: 14 * CGFloat(min(1, max(0, value))))).fill()
            }
            return true
        }
        image.isTemplate = true
        StatusItemSpacing.setImage(image, of: item)
        item?.button?.setAccessibilityLabel("App Monitor")
    }

    #if DEBUG
    func debugShowPanel() {
        guard let button = item?.button else { return }
        if panel == nil { panel = AppMonitorPanel() }
        panel?.update(snapshot)
        panel?.show(under: button)
    }
    var debugPanel: NSWindow? { panel }
    /// The panel as it is after being opened then closed: it exists, but is not on screen.
    func debugCreateHiddenPanel(render: Bool) {
        if panel == nil { panel = AppMonitorPanel() }
        panel?.debugAlwaysRender = render
        // Rendering as if open needs what an open panel gets: per-application samples.
        debugDetailed = render
    }
    var debugStatusItem: NSStatusItem? { item }
    func debugVerifyPanelBehavior() -> Bool {
        debugShowPanel()
        guard let button = item?.button, let panel else { return false }
        let sizing = panel.debugVerifySizing()
        let excluded = panel.debugVerifyStatusClickExclusion()
        button.performClick(nil)
        let hidden = !panel.isVisible
        // Opening waits for a per-application sample, then a quick CPU follow-up.
        let gaugeOnly = !lastWasDetailed
        button.performClick(nil)
        let deadline = Date().addingTimeInterval(3)
        while !panel.isVisible && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        let opened = panel.isVisible && lastWasDetailed && !snapshot.apps.isEmpty
        while !snapshot.ready && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        return sizing && excluded && hidden && gaugeOnly && opened && snapshot.ready
    }
    func debugVerifyPinning() -> Bool {
        debugShowPanel()
        let result = panel?.debugVerifyPinning() ?? false
        debugShowPanel()
        return result
    }
    #endif

    private func icon(forBundle path: String) -> NSImage {
        if let icon = serviceIcons[path] { return icon }
        let icon = NSWorkspace.shared.icon(forFile: path)
        serviceIcons[path] = icon
        return icon
    }

    @objc private func togglePanel() {
        if let event = NSApp.currentEvent,
           event.type == .rightMouseDown || (event.type == .leftMouseDown && event.modifierFlags.contains(.control)) {
            panel?.close()
            SettingsWindowController.shared.show(page: id)
            return
        }
        if panel?.isVisible == true || pendingOpen { pendingOpen = false; panel?.close(); return }
        guard item?.button != nil else { return }
        if panel == nil { panel = AppMonitorPanel() }
        pendingOpen = true
        collect()
    }

    func makeSettingsView() -> NSView {
        let popup = NSPopUpButton(frame: .zero, pullsDown: false)
        popup.addItems(withTitles: ["CPU", "Memory", "CPU and Memory"])
        popup.selectItem(at: min(2, max(0, AppMonitorPrefs.gauges)))
        popup.target = self
        popup.action = #selector(gaugesChanged(_:))
        let refresh = NSPopUpButton(frame: .zero, pullsDown: false)
        refresh.addItems(withTitles: AppMonitorPrefs.intervals.map { "Every \(Int($0)) \($0 == 1 ? "second" : "seconds")" })
        refresh.selectItem(at: AppMonitorPrefs.intervals.firstIndex(of: AppMonitorPrefs.refreshInterval) ?? 1)
        refresh.target = self
        refresh.action = #selector(refreshChanged(_:))
        let services = ActionSwitch(isOn: AppMonitorPrefs.showServices) { [weak self] on in
            AppMonitorPrefs.showServices = on
            self?.collect()
        }
        return RowsView([
            sectionHeader("MENU BAR"),
            SettingsRow("Show gauges", popup),
            SettingsRow("Refresh interval", refresh),
            caption("CPU is a percentage of the Mac’s total capacity. Memory lists each application’s physical footprint, including its associated processes. Pin the panel to keep it open. Right-click the gauges to open these settings."),
            sectionHeader("PANEL"),
            SettingsRow("Show system services", services),
            caption("Also ranks the background processes no application owns, such as WindowServer, Spotlight or a menu bar helper, so the panel accounts for the total. Memory for system-owned services is their resident size."),
        ])
    }

    @objc private func refreshChanged(_ sender: NSPopUpButton) {
        guard AppMonitorPrefs.intervals.indices.contains(sender.indexOfSelectedItem) else { return }
        AppMonitorPrefs.refreshInterval = AppMonitorPrefs.intervals[sender.indexOfSelectedItem]
        restartTimer()
    }

    @objc private func gaugesChanged(_ sender: NSPopUpButton) {
        AppMonitorPrefs.gauges = sender.indexOfSelectedItem
        if isRunning { updateIcon() }
    }
}
