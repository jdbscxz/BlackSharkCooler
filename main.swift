import Cocoa
import SwiftUI
import Charts
import CoreBluetooth

// MARK: - Protocol (Black Shark MagCooler 6 Pro, F530/F531/F532 A5-framed)

enum CoolerMode: String, CaseIterable, Identifiable {
    case overclock = "超频"
    case smart     = "智享"
    case silent    = "静音"

    var id: String { rawValue }

    var subtitle: String {
        switch self {
        case .overclock: return "满血制冷"
        case .smart:     return "智能温控"
        case .silent:    return "低噪运行"
        }
    }

    var icon: String {
        switch self {
        case .overclock: return "flame.fill"
        case .smart:     return "sparkles"
        case .silent:    return "leaf.fill"
        }
    }

    var accentColor: Color {
        switch self {
        case .overclock: return .orange
        case .smart:     return .cyan
        case .silent:    return .green
        }
    }

    var command: Data {
        switch self {
        case .overclock: return Data([0xA5, 0x06, 0x40, 0x00, 0x00, 0xEB])
        case .smart:     return Data([0xA5, 0x06, 0x40, 0x01, 0x00, 0xEC])
        case .silent:    return Data([0xA5, 0x06, 0x40, 0x02, 0x00, 0xED])
        }
    }
}

enum LEDCommand {
    static let on  = Data([0xA5, 0x05, 0x10, 0x00, 0xBA])
    static let off = Data([0xA5, 0x05, 0x10, 0x03, 0xBD])
}

enum CoolingPowerCommand {
    static let resume     = Data([0xA5, 0x05, 0x06, 0x00, 0xB0])
    static let pause      = Data([0xA5, 0x05, 0x06, 0x01, 0xB1])
    static let queryState = Data([0xA5, 0x04, 0x07, 0xB0])
}

enum StateQueryCommand {
    static let coolingMode = Data([0xA5, 0x04, 0x41, 0xEA])
    static let ledState    = Data([0xA5, 0x04, 0x11, 0xBA])
}

struct CoolerTelemetry: Equatable, Identifiable {
    let id = UUID()
    let coldTempC: Int
    let hotTempC: Int
    let fanRPM: Int
    let powerWatts: Int
    let updatedAt: Date
}

enum ChartMetric: String, CaseIterable, Identifiable {
    case coldTemp = "冷面"
    case hotTemp  = "热端"
    case power    = "功率"
    case rpm      = "转速"

    var id: String { rawValue }

    var unit: String {
        switch self {
        case .coldTemp, .hotTemp: return "°C"
        case .power: return "W"
        case .rpm: return "RPM"
        }
    }

    var color: Color {
        switch self {
        case .coldTemp: return .cyan
        case .hotTemp:  return .orange
        case .power:    return .purple
        case .rpm:      return .blue
        }
    }

    func value(for pt: CoolerTelemetry) -> Int {
        switch self {
        case .coldTemp: return pt.coldTempC
        case .hotTemp:  return pt.hotTempC
        case .power:    return pt.powerWatts
        case .rpm:      return pt.fanRPM
        }
    }
}

// MARK: - BLE Manager

@MainActor
final class CoolerBLEManager: NSObject, ObservableObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    nonisolated static let serviceUUID = CBUUID(string: "0000F530-1212-EFDE-1523-785FEABCD123")
    nonisolated static let notifyUUID  = CBUUID(string: "0000F531-1212-EFDE-1523-785FEABCD123")
    nonisolated static let writeUUID   = CBUUID(string: "0000F532-1212-EFDE-1523-785FEABCD123")
    static let telemetryPollCommand = Data([0xA5, 0x04, 0x05, 0xAE])
    private static let lastPeripheralKey = "LastBlackShark6ProUUID"

    enum ConnectionState: Equatable {
        case bluetoothUnavailable(String)
        case scanning
        case connecting
        case connected(String)
        case disconnected

        var isConnected: Bool {
            if case .connected = self { return true }
            return false
        }

        var statusLabel: String {
            switch self {
            case .connected: return "已连接"
            case .scanning: return "正在扫描..."
            case .connecting: return "正在连接..."
            case .disconnected: return "未连接"
            case .bluetoothUnavailable(let msg): return msg
            }
        }

        var statusColor: Color {
            switch self {
            case .connected: return .green
            case .scanning, .connecting: return .orange
            case .disconnected, .bluetoothUnavailable: return .secondary
            }
        }
    }

    var onStatusBarUpdate: (() -> Void)?

    @Published private(set) var state: ConnectionState = .disconnected {
        didSet { onStatusBarUpdate?() }
    }
    @Published private(set) var telemetry: CoolerTelemetry? {
        didSet { onStatusBarUpdate?() }
    }
    @Published private(set) var history: [CoolerTelemetry] = []
    private let maxHistoryCount = 120 // ~4 minutes at 2s polling
    @Published private(set) var selectedMode: CoolerMode?
    @Published private(set) var ledEnabled: Bool?
    @Published private(set) var isCoolingPaused: Bool = false {
        didSet { onStatusBarUpdate?() }
    }
    @Published private(set) var deviceName: String = "黑鲨冰封 6 Pro"

    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var writeChar: CBCharacteristic?
    private var notifyChar: CBCharacteristic?
    private var pollTimer: Timer?
    private var reconnectWorkItem: DispatchWorkItem?

    override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: .main)
    }

    func startScanOrReconnect() {
        reconnectWorkItem?.cancel()
        guard central.state == .poweredOn else {
            updateBluetoothStateMessage()
            return
        }

        if let p = peripheral {
            central.cancelPeripheralConnection(p)
            peripheral = nil
            writeChar = nil
            notifyChar = nil
        }
        stopPolling()
        telemetry = nil
        isCoolingPaused = false
        selectedMode = nil
        ledEnabled = nil

        if let savedStr = UserDefaults.standard.string(forKey: Self.lastPeripheralKey),
           let savedUUID = UUID(uuidString: savedStr),
           let known = central.retrievePeripherals(withIdentifiers: [savedUUID]).first {
            state = .connecting
            peripheral = known
            known.delegate = self
            central.connect(known, options: nil)
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                if case .connecting = self.state {
                    self.beginScan()
                }
            }
            reconnectWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 4.0, execute: work)
            return
        }

        beginScan()
    }

    private func beginScan() {
        guard central.state == .poweredOn else { return }
        if let p = peripheral, p.state != .connected {
            central.cancelPeripheralConnection(p)
            peripheral = nil
        }
        state = .scanning
        central.scanForPeripherals(withServices: nil, options: [
            CBCentralManagerScanOptionAllowDuplicatesKey: true
        ])
    }

    func sendMode(_ mode: CoolerMode) {
        guard writePayload(mode.command) else { return }
        selectedMode = mode
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            self?.queryCoolingState()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            self?.pollTelemetry()
        }
    }

    func sendLED(enabled: Bool) {
        let cmd = enabled ? LEDCommand.on : LEDCommand.off
        guard writePayload(cmd) else { return }
        ledEnabled = enabled
    }

    func setCoolingPaused(_ paused: Bool) {
        let cmd = paused ? CoolingPowerCommand.pause : CoolingPowerCommand.resume
        guard writePayload(cmd) else { return }
        isCoolingPaused = paused
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            self?.queryCoolingState()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak self] in
            self?.pollTelemetry()
        }
    }

    func toggleCoolingPaused() {
        setCoolingPaused(!isCoolingPaused)
    }

    func queryCoolingState() {
        writePayload(CoolingPowerCommand.queryState)
    }

    private func syncDeviceState() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            self?.queryCoolingState()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.30) { [weak self] in
            self?.writePayload(StateQueryCommand.coolingMode)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
            self?.writePayload(StateQueryCommand.ledState)
        }
    }

    @discardableResult
    private func writePayload(_ data: Data) -> Bool {
        guard let p = peripheral, p.state == .connected, let w = writeChar else {
            return false
        }
        p.writeValue(data, for: w, type: .withoutResponse)
        return true
    }

    private func startPolling() {
        stopPolling()
        pollTelemetry()
        syncDeviceState()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.pollTelemetry()
            }
        }
    }

    private func stopPolling() {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    func pollTelemetry() {
        writePayload(Self.telemetryPollCommand)
    }

    private func updateBluetoothStateMessage() {
        switch central.state {
        case .poweredOff:
            state = .bluetoothUnavailable("蓝牙已关闭")
        case .unauthorized:
            state = .bluetoothUnavailable("无蓝牙权限")
        case .unsupported:
            state = .bluetoothUnavailable("不支持蓝牙")
        default:
            state = .bluetoothUnavailable("蓝牙初始化中")
        }
    }

    // MARK: - CBCentralManagerDelegate

    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        Task { @MainActor in
            if central.state == .poweredOn {
                self.startScanOrReconnect()
            } else {
                self.stopPolling()
                self.telemetry = nil
                self.updateBluetoothStateMessage()
            }
        }
    }

    nonisolated func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        let localName = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        let gapName = peripheral.name
        let candidate = (localName ?? gapName ?? "").lowercased()
        let compact = candidate.replacingOccurrences(of: " ", with: "")
        let is6Pro = compact.contains("magcooler6pro") || compact.contains("funcooler6pro") ||
                     (candidate.contains("black shark") && candidate.contains("6pro"))

        guard is6Pro else { return }

        Task { @MainActor in
            guard self.peripheral == nil || self.peripheral?.state == .disconnected else { return }
            self.central.stopScan()
            self.peripheral = peripheral
            peripheral.delegate = self
            self.state = .connecting
            UserDefaults.standard.set(peripheral.identifier.uuidString, forKey: Self.lastPeripheralKey)
            self.central.connect(peripheral, options: nil)
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        let name = peripheral.name ?? "Black Shark MagCooler 6Pro"
        Task { @MainActor in
            self.reconnectWorkItem?.cancel()
            self.deviceName = name
            self.state = .connected(name)
            peripheral.discoverServices([Self.serviceUUID])
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        Task { @MainActor in
            self.peripheral = nil
            self.state = .disconnected
            self.scheduleReconnect()
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        Task { @MainActor in
            self.stopPolling()
            self.writeChar = nil
            self.notifyChar = nil
            self.telemetry = nil
            self.isCoolingPaused = false
            self.selectedMode = nil
            self.ledEnabled = nil
            self.peripheral = nil
            self.state = .disconnected
            self.scheduleReconnect()
        }
    }

    private func scheduleReconnect() {
        reconnectWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.beginScan()
        }
        reconnectWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: work)
    }

    // MARK: - CBPeripheralDelegate

    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard error == nil, let services = peripheral.services else { return }
        for service in services where service.uuid == Self.serviceUUID {
            peripheral.discoverCharacteristics([Self.notifyUUID, Self.writeUUID], for: service)
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard error == nil, let chars = service.characteristics else { return }
        Task { @MainActor in
            for c in chars {
                if c.uuid == Self.notifyUUID {
                    self.notifyChar = c
                    peripheral.setNotifyValue(true, for: c)
                } else if c.uuid == Self.writeUUID {
                    self.writeChar = c
                }
            }
            if self.writeChar != nil && self.notifyChar?.isNotifying == true {
                self.startPolling()
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard error == nil, characteristic.isNotifying else { return }
        Task { @MainActor in
            if self.writeChar != nil {
                self.startPolling()
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard error == nil, let data = characteristic.value else { return }
        let bytes = [UInt8](data)
        guard bytes.count >= 5, bytes[0] == 0xA5 else { return }

        let checksum = bytes.dropLast().reduce(0) { ($0 + Int($1)) & 0xFF }
        guard UInt8(checksum) == bytes[bytes.count - 1] else { return }

        switch bytes[2] {
        case 0x05:
            guard bytes.count >= 10 else { return }
            let parsed = CoolerTelemetry(
                coldTempC: Int(Int8(bitPattern: bytes[3])),
                hotTempC: Int(Int8(bitPattern: bytes[4])),
                fanRPM: Int(bytes[5]) | (Int(bytes[6]) << 8),
                powerWatts: Int(bytes[7]),
                updatedAt: Date()
            )
            Task { @MainActor in
                self.telemetry = parsed
                self.history.append(parsed)
                if self.history.count > self.maxHistoryCount {
                    self.history.removeFirst(self.history.count - self.maxHistoryCount)
                }
            }

        case 0x07:
            let paused = bytes[3] == 0x01
            Task { @MainActor in
                self.isCoolingPaused = paused
            }

        case 0x41:
            let mode: CoolerMode?
            switch bytes[3] {
            case 0x00: mode = .overclock
            case 0x01: mode = .smart
            case 0x02: mode = .silent
            default:   mode = nil
            }
            if let mode {
                Task { @MainActor in
                    self.selectedMode = mode
                }
            }

        case 0x11:
            let enabled: Bool?
            switch bytes[3] {
            case 0x00: enabled = true
            case 0x03: enabled = false
            default:   enabled = nil
            }
            if let enabled {
                Task { @MainActor in
                    self.ledEnabled = enabled
                }
            }

        default:
            break
        }
    }

    func clearHistory() {
        history.removeAll()
    }
}

// MARK: - SwiftUI Dashboard View

struct MetricCard: View {
    let title: String
    let value: String
    let unit: String
    let icon: String
    let accent: Color
    let progress: Double? // 0.0 ... 1.0

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(accent)
                Text(title)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                Spacer()
            }

            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(value)
                    .font(.system(size: 26, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.primary)
                Text(unit)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
            }

            if let progress {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(Color.primary.opacity(0.08))
                        Capsule()
                            .fill(accent.gradient)
                            .frame(width: max(4, geo.size.width * min(1, max(0, progress))))
                    }
                }
                .frame(height: 5)
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.07), lineWidth: 1)
        )
    }
}

// MARK: - SwiftUI Chart Card

struct TelemetryChartCard: View {
    let history: [CoolerTelemetry]
    @Binding var selectedMetric: ChartMetric
    var onClear: (() -> Void)?

    private var values: [Int] {
        history.map { selectedMetric.value(for: $0) }
    }

    private var yDomain: ClosedRange<Double> {
        let lo = Double(values.min() ?? 0)
        let hi = Double(values.max() ?? 10)
        switch selectedMetric {
        case .coldTemp, .hotTemp:
            let pad = max(2.0, (hi - lo) * 0.25)
            let minSpan = 6.0
            let center = (lo + hi) / 2.0
            let half = max(minSpan / 2.0, (hi - lo) / 2.0 + pad)
            return floor(center - half)...ceil(center + half)
        case .power:
            let minVal = max(0.0, floor(lo - 3.0))
            let maxVal = max(minVal + 10.0, ceil(hi + 3.0))
            return minVal...maxVal
        case .rpm:
            let minVal = max(0.0, floor((lo - 300.0) / 100.0) * 100.0)
            let maxVal = max(minVal + 1000.0, ceil((hi + 300.0) / 100.0) * 100.0)
            return minVal...maxVal
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("实时曲线")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)

                Spacer()

                Picker("", selection: $selectedMetric) {
                    ForEach(ChartMetric.allCases) { m in
                        Text(m.rawValue).tag(m)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 176)
                .controlSize(.small)

                if !history.isEmpty, let onClear {
                    Button {
                        onClear()
                    } label: {
                        Image(systemName: "trash")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("清空曲线记录")
                }
            }

            if history.count < 2 {
                VStack(spacing: 6) {
                    Image(systemName: "chart.xyaxis.line")
                        .font(.system(size: 20))
                        .foregroundStyle(.tertiary)
                    Text(history.isEmpty ? "连接散热器后自动绘制实时曲线" : "正在采集第 2 个数据点...")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .frame(height: 118)
            } else {
                chartBody
                    .frame(height: 118)
            }

            // Mini Legend + Min/Max Stats
            HStack(spacing: 8) {
                HStack(spacing: 4) {
                    Circle()
                        .fill(selectedMetric.color)
                        .frame(width: 6, height: 6)
                    if let lo = values.min(), let hi = values.max() {
                        Text("低 \(lo)\(selectedMetric.unit) · 高 \(hi)\(selectedMetric.unit)")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    } else {
                        Text("\(selectedMetric.rawValue) (\(selectedMetric.unit))")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Text("\(history.count) 点 · 近 4 分钟")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                    .monospacedDigit()
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.07), lineWidth: 1)
        )
    }

    @ViewBuilder
    private var chartBody: some View {
        let color = selectedMetric.color
        let yMin = yDomain.lowerBound
        Chart {
            ForEach(history) { pt in
                let val = Double(selectedMetric.value(for: pt))
                AreaMark(
                    x: .value("时间", pt.updatedAt),
                    yStart: .value("基线", yMin),
                    yEnd: .value(selectedMetric.rawValue, val)
                )
                .interpolationMethod(.catmullRom)
                .foregroundStyle(
                    LinearGradient(
                        colors: [color.opacity(0.32), color.opacity(0.02)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )

                LineMark(
                    x: .value("时间", pt.updatedAt),
                    y: .value(selectedMetric.rawValue, val)
                )
                .interpolationMethod(.catmullRom)
                .foregroundStyle(color)
                .lineStyle(StrokeStyle(lineWidth: 2.2, lineCap: .round, lineJoin: .round))
            }

            if let last = history.last {
                PointMark(
                    x: .value("时间", last.updatedAt),
                    y: .value(selectedMetric.rawValue, Double(selectedMetric.value(for: last)))
                )
                .foregroundStyle(color)
                .symbolSize(30)
            }
        }
        .chartYScale(domain: yDomain)
        .chartXAxis {
            AxisMarks(values: .automatic(desiredCount: 3)) { _ in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5, dash: [3]))
                    .foregroundStyle(Color.primary.opacity(0.08))
                AxisValueLabel(format: .dateTime.minute().second())
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
            }
        }
        .chartYAxis {
            AxisMarks(position: .leading, values: .automatic(desiredCount: 4)) { _ in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5, dash: [3]))
                    .foregroundStyle(Color.primary.opacity(0.08))
                AxisValueLabel()
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
            }
        }
        .chartLegend(.hidden)
    }
}

struct CoolerDashboardView: View {
    @ObservedObject var ble: CoolerBLEManager
    var isPopover: Bool = false
    var onOpenWindow: (() -> Void)?
    var onQuit: (() -> Void)?
    @State private var selectedChart: ChartMetric = .coldTemp

    private var coldProgress: Double {
        guard let c = ble.telemetry?.coldTempC else { return 0 }
        // Lower cold-side temp => higher cooling progress (-10°C = 1.0, 35°C = 0.05)
        return min(1.0, max(0.05, Double(35 - c) / 45.0))
    }

    private var hotProgress: Double {
        guard let h = ble.telemetry?.hotTempC else { return 0 }
        return min(1.0, max(0.05, Double(h - 20) / 45.0))
    }

    private var rpmProgress: Double {
        guard let rpm = ble.telemetry?.fanRPM else { return 0 }
        return min(1.0, max(0.0, Double(rpm) / 6000.0))
    }

    private var powerProgress: Double {
        guard let w = ble.telemetry?.powerWatts else { return 0 }
        return min(1.0, max(0.0, Double(w) / 35.0))
    }

    var body: some View {
        VStack(spacing: 14) {
            // Header
            HStack(spacing: 10) {
                let isPaused = ble.state.isConnected && ble.isCoolingPaused
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: isPaused ? [Color.orange, Color.orange.opacity(0.65)] : [Color.cyan, Color.blue],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .frame(width: 36, height: 36)
                    Image(systemName: isPaused ? "pause.fill" : "snowflake")
                        .font(.system(size: isPaused ? 16 : 18, weight: .semibold))
                        .foregroundStyle(.white)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text("黑鲨冰封 6 Pro")
                        .font(.system(size: 15, weight: .semibold))
                    HStack(spacing: 5) {
                        Circle()
                            .fill(isPaused ? Color.orange : ble.state.statusColor)
                            .frame(width: 7, height: 7)
                        Text(isPaused ? "制冷已暂停" : ble.state.statusLabel)
                            .font(.system(size: 12))
                            .foregroundStyle(isPaused ? .orange : .secondary)
                    }
                }

                Spacer()

                HStack(spacing: 6) {
                    Button {
                        ble.toggleCoolingPaused()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: isPaused ? "play.fill" : "pause.fill")
                                .font(.system(size: 11, weight: .semibold))
                            Text(isPaused ? "启动" : "暂停")
                                .font(.system(size: 12, weight: .semibold))
                        }
                        .padding(.horizontal, 10)
                        .frame(height: 28)
                        .background(
                            Capsule()
                                .fill(
                                    isPaused
                                        ? AnyShapeStyle(Color.cyan.gradient)
                                        : AnyShapeStyle(Color.orange.opacity(0.14))
                                )
                        )
                        .overlay(
                            Capsule()
                                .strokeBorder(
                                    isPaused ? Color.cyan : Color.orange.opacity(0.45),
                                    lineWidth: 1
                                )
                        )
                        .foregroundStyle(isPaused ? .white : .orange)
                    }
                    .buttonStyle(.plain)
                    .disabled(!ble.state.isConnected)
                    .opacity(ble.state.isConnected ? 1.0 : 0.45)
                    .help(isPaused ? "恢复半导体制冷" : "暂停半导体制冷（风扇保持散热）")

                    Button {
                        ble.startScanOrReconnect()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 13, weight: .semibold))
                            .frame(width: 28, height: 28)
                    }
                    .buttonStyle(.bordered)
                    .clipShape(Circle())
                    .help("重新扫描 / 连接")
                }
            }

            // 2x2 Telemetry Grid
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                MetricCard(
                    title: "冷面温度",
                    value: ble.telemetry.map { "\($0.coldTempC)" } ?? "--",
                    unit: "°C",
                    icon: "thermometer.snowflake",
                    accent: .cyan,
                    progress: ble.telemetry == nil ? 0 : coldProgress
                )
                MetricCard(
                    title: "热端温度",
                    value: ble.telemetry.map { "\($0.hotTempC)" } ?? "--",
                    unit: "°C",
                    icon: "thermometer.sun.fill",
                    accent: .orange,
                    progress: ble.telemetry == nil ? 0 : hotProgress
                )
                MetricCard(
                    title: "风扇转速",
                    value: ble.telemetry.map { "\($0.fanRPM)" } ?? "--",
                    unit: "RPM",
                    icon: "fan.fill",
                    accent: .blue,
                    progress: ble.telemetry == nil ? 0 : rpmProgress
                )
                MetricCard(
                    title: "实时功率",
                    value: ble.telemetry.map { "\($0.powerWatts)" } ?? "--",
                    unit: "W",
                    icon: "bolt.fill",
                    accent: .purple,
                    progress: ble.telemetry == nil ? 0 : powerProgress
                )
            }

            // Live Chart Card
            TelemetryChartCard(
                history: ble.history,
                selectedMetric: $selectedChart,
                onClear: { ble.clearHistory() }
            )

            // Cooling Mode Selector
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("散热模式")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    if ble.state.isConnected && ble.isCoolingPaused {
                        Text("制冷已暂停 · 风扇散热中")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.orange)
                    }
                }

                HStack(spacing: 8) {
                    ForEach(CoolerMode.allCases) { mode in
                        let isSelected = ble.selectedMode == mode
                        Button {
                            ble.sendMode(mode)
                        } label: {
                            VStack(spacing: 5) {
                                Image(systemName: mode.icon)
                                    .font(.system(size: 16, weight: .semibold))
                                    .foregroundStyle(isSelected ? .white : mode.accentColor)
                                Text(mode.rawValue)
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(isSelected ? .white : .primary)
                                Text(mode.subtitle)
                                    .font(.system(size: 10))
                                    .foregroundStyle(isSelected ? .white.opacity(0.85) : .secondary)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                            .background(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .fill(
                                        isSelected
                                            ? AnyShapeStyle(mode.accentColor.gradient)
                                            : AnyShapeStyle(Color(nsColor: .controlBackgroundColor))
                                    )
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(
                                        isSelected ? mode.accentColor : Color.primary.opacity(0.08),
                                        lineWidth: 1
                                    )
                            )
                        }
                        .buttonStyle(.plain)
                        .disabled(!ble.state.isConnected)
                        .opacity(ble.state.isConnected ? 1.0 : 0.45)
                    }
                }
            }

            // RGB LED Controls
            HStack(spacing: 10) {
                Image(systemName: "lightbulb.led.fill")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(
                        LinearGradient(
                            colors: [.pink, .purple, .cyan],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                Text("RGB 灯效")
                    .font(.system(size: 13, weight: .medium))

                Spacer()

                Button {
                    ble.sendLED(enabled: true)
                } label: {
                    Text("开启")
                        .font(.system(size: 12, weight: .semibold))
                        .frame(width: 52, height: 26)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(ble.ledEnabled == true ? Color.accentColor : Color.primary.opacity(0.08))
                        )
                        .foregroundStyle(ble.ledEnabled == true ? .white : .primary)
                }
                .buttonStyle(.plain)
                .disabled(!ble.state.isConnected)

                Button {
                    ble.sendLED(enabled: false)
                } label: {
                    Text("关闭")
                        .font(.system(size: 12, weight: .semibold))
                        .frame(width: 52, height: 26)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(ble.ledEnabled == false ? Color.secondary.opacity(0.35) : Color.primary.opacity(0.08))
                        )
                        .foregroundStyle(.primary)
                }
                .buttonStyle(.plain)
                .disabled(!ble.state.isConnected)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.07), lineWidth: 1)
            )
            .opacity(ble.state.isConnected ? 1.0 : 0.5)

            // Footer
            HStack {
                if let ts = ble.telemetry?.updatedAt {
                    Text("已同步 · \(ts.formatted(date: .omitted, time: .standard))")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                } else {
                    Text("请确保背夹已通电且未连手机")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if isPopover, let onOpenWindow {
                    Button("独立窗口") {
                        onOpenWindow()
                    }
                    .buttonStyle(.link)
                    .font(.system(size: 11))
                }
                if let onQuit {
                    Button("退出") {
                        onQuit()
                    }
                    .buttonStyle(.link)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                }
            }
        }
        .padding(16)
        .frame(width: 340)
        .fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: - App Icon Generator

@MainActor
func makeAppIcon() -> NSImage {
    let size = NSSize(width: 256, height: 256)
    let img = NSImage(size: size)
    img.lockFocus()
    let rect = NSRect(origin: .zero, size: size).insetBy(dx: 16, dy: 16)
    let path = NSBezierPath(roundedRect: rect, xRadius: 52, yRadius: 52)
    let gradient = NSGradient(
        starting: NSColor(calibratedRed: 0.05, green: 0.72, blue: 0.96, alpha: 1),
        ending: NSColor(calibratedRed: 0.12, green: 0.36, blue: 0.92, alpha: 1)
    )
    gradient?.draw(in: path, angle: -45)

    if let sym = NSImage(systemSymbolName: "snowflake", accessibilityDescription: nil) {
        let cfg = NSImage.SymbolConfiguration(pointSize: 120, weight: .semibold)
        let colored = sym.withSymbolConfiguration(cfg)
        NSColor.white.set()
        let symSize = NSSize(width: 140, height: 140)
        let symRect = NSRect(
            x: (size.width - symSize.width) / 2,
            y: (size.height - symSize.height) / 2,
            width: symSize.width,
            height: symSize.height
        )
        colored?.draw(in: symRect, from: .zero, operation: .sourceOver, fraction: 1.0)
    }
    img.unlockFocus()
    return img
}

// MARK: - App Delegate

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var popover: NSPopover!
    private var mainWindow: NSWindow?
    private var ble: CoolerBLEManager!

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.applicationIconImage = makeAppIcon()

        ble = CoolerBLEManager()
        ble.onStatusBarUpdate = { [weak self] in
            self?.updateStatusButton()
        }

        // Setup Menu Bar Status Item + Popover
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.action = #selector(togglePopover(_:))
            button.target = self
        }
        updateStatusButton()

        let popoverHosting = NSHostingController(
            rootView: CoolerDashboardView(
                ble: ble,
                isPopover: true,
                onOpenWindow: { [weak self] in
                    self?.popover.performClose(nil)
                    self?.showMainWindow()
                },
                onQuit: {
                    NSApp.terminate(nil)
                }
            )
        )
        popoverHosting.sizingOptions = .preferredContentSize

        popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = popoverHosting
        popover.contentSize = popoverHosting.sizeThatFits(in: NSSize(width: 340, height: 1000))

        // Open standalone window on launch so the user sees the full GUI immediately
        showMainWindow()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            showMainWindow()
        }
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // Keep running in menu bar when window is closed
        return false
    }

    private func showMainWindow() {
        if mainWindow == nil {
            let view = CoolerDashboardView(
                ble: ble,
                isPopover: false,
                onOpenWindow: nil,
                onQuit: { NSApp.terminate(nil) }
            )
            let hosting = NSHostingController(rootView: view)
            let win = NSWindow(contentViewController: hosting)
            win.title = "黑鲨冰封 6 Pro"
            win.styleMask = [.titled, .closable, .miniaturizable]
            win.isReleasedWhenClosed = false
            win.titlebarAppearsTransparent = false
            win.center()
            mainWindow = win
        }
        mainWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func togglePopover(_ sender: AnyObject?) {
        guard let button = statusItem.button else { return }
        if popover.isShown {
            popover.performClose(sender)
        } else {
            if let hc = popover.contentViewController as? NSHostingController<CoolerDashboardView> {
                popover.contentSize = hc.sizeThatFits(in: NSSize(width: 340, height: 1000))
            }
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    private func updateStatusButton() {
        guard let button = statusItem.button else { return }
        let isPaused = ble.state.isConnected && ble.isCoolingPaused
        let symbolName = isPaused ? "pause.circle.fill" : "snowflake"
        if let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: "Black Shark Cooler") {
            let cfg = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)
            button.image = img.withSymbolConfiguration(cfg)
            button.imagePosition = .imageLeading
        }

        let text: String
        switch ble.state {
        case .connected:
            if isPaused {
                if let t = ble.telemetry {
                    text = "已暂停 · \(t.coldTempC)°C"
                } else {
                    text = "已暂停"
                }
            } else if let t = ble.telemetry {
                text = "\(t.coldTempC)°C · \(t.powerWatts)W"
            } else {
                text = "已连接"
            }
        case .scanning:
            text = "扫描中"
        case .connecting:
            text = "连接中"
        case .disconnected:
            text = "未连接"
        case .bluetoothUnavailable(let msg):
            text = msg
        }

        let font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        button.attributedTitle = NSAttributedString(string: " \(text)", attributes: [.font: font])
    }
}

// MARK: - Entry Point

MainActor.assumeIsolated {
    let app = NSApplication.shared
    app.setActivationPolicy(.regular)
    let delegate = AppDelegate()
    app.delegate = delegate
    app.run()
}
