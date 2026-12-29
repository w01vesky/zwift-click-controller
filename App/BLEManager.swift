import Foundation
import CoreBluetooth

enum RideMode: String, CaseIterable, Identifiable {
    case freeRide = "自由骑"
    case erg = "ERG"
    var id: String { rawValue }
}

enum DeviceState: String {
    case disconnected = "未连接"
    case scanning = "扫描中"
    case connecting = "连接中"
    case connected = "已连接"
}

/// Connects to a Zwift Click v1 and an FTMS trainer at the same time.
/// Click +/- shifts virtual gears (free ride) or adjusts target watts
/// (ERG). All FTMS control-point writes are serialized: the next command
/// is only sent after the indication for the previous one (or a timeout),
/// because FTMS procedures must not overlap.
final class BLEManager: NSObject, ObservableObject {
    // MARK: Published UI state
    @Published var bluetoothReady = false
    @Published var clickState: DeviceState = .disconnected
    @Published var trainerState: DeviceState = .disconnected
    @Published var clickName = ""
    @Published var trainerName = ""
    @Published var mode: RideMode = .freeRide
    @Published var gear: Int = 12
    @Published var targetWatts: Int = 150
    @Published var powerWatts: Int?
    @Published var cadenceRpm: Double?
    @Published var speedKmh: Double?
    @Published var lastGradePercent: Double?
    @Published var settings = VirtualGearSettings()
    @Published private(set) var logLines: [String] = []

    var logText: String { logLines.joined(separator: "\n") }

    // MARK: BLE internals
    private var central: CBCentralManager!
    private var clickPeripheral: CBPeripheral?
    private var trainerPeripheral: CBPeripheral?
    private var clickSyncRX: CBCharacteristic?
    private var controlPoint: CBCharacteristic?
    private var wantConnection = false
    private var previousClick = ClickState(plusPressed: false, minusPressed: false)

    // FTMS command queue
    private var commandQueue: [Data] = []
    private var awaitingResponse = false
    private var responseTimeout: DispatchWorkItem?
    private var trainerControlled = false
    private var lastSentGrade: Double?
    private var gradeTimer: Timer?

    private let clickServiceUUID = CBUUID(string: BLEUUIDs.clickService)
    private let clickAdvertisedUUID = CBUUID(string: BLEUUIDs.clickAdvertisedService)
    private let ftmsServiceUUID = CBUUID(string: BLEUUIDs.ftmsService)
    private var clickHandshakeSent = false
    private var controlRequested = false

    override init() {
        super.init()
        gear = settings.neutralGear()
        central = CBCentralManager(delegate: self, queue: .main)
    }

    // MARK: - Public actions

    func startScanning() {
        wantConnection = true
        guard central.state == .poweredOn else {
            log("蓝牙未就绪（state=\(central.state.rawValue)），等 poweredOn 后自动扫描")
            return
        }
        if clickState == .disconnected { clickState = .scanning }
        if trainerState == .disconnected { trainerState = .scanning }
        central.scanForPeripherals(withServices: [clickServiceUUID, clickAdvertisedUUID, ftmsServiceUUID],
                                   options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
        log("开始扫描 Click (\(BLEUUIDs.clickService)) 与 FTMS 台子 (0x1826)")
    }

    func disconnectAll() {
        wantConnection = false
        central.stopScan()
        gradeTimer?.invalidate()
        gradeTimer = nil
        if let p = clickPeripheral { central.cancelPeripheralConnection(p) }
        if let p = trainerPeripheral { central.cancelPeripheralConnection(p) }
        clickState = .disconnected
        trainerState = .disconnected
        trainerControlled = false
        log("已断开全部连接")
    }

    func setMode(_ newMode: RideMode) {
        mode = newMode
        log("切换模式：\(newMode.rawValue)")
        applyCurrentModeCommand()
    }

    func shiftUp() { handlePlus() }
    func shiftDown() { handleMinus() }

    func stopTrainer() {
        enqueueFTMS(FTMSCommand.stopOrPause(pause: false), label: "Stop")
    }

    func clearLog() { logLines.removeAll() }

    // MARK: - Button handling

    private func handlePlus() {
        switch mode {
        case .freeRide:
            gear = min(settings.gearCount, gear + 1)
            log("变速 ↑ 档位 \(gear)/\(settings.gearCount) 齿比 \(String(format: "%.2f", settings.ratio(forGear: gear)))")
            sendGrade(force: true)
        case .erg:
            targetWatts = min(400, targetWatts + 5)
            log("ERG 目标 ↑ \(targetWatts) W")
            enqueueFTMS(FTMSCommand.setTargetPower(watts: targetWatts), label: "SetTargetPower \(targetWatts)W")
        }
    }

    private func handleMinus() {
        switch mode {
        case .freeRide:
            gear = max(1, gear - 1)
            log("变速 ↓ 档位 \(gear)/\(settings.gearCount) 齿比 \(String(format: "%.2f", settings.ratio(forGear: gear)))")
            sendGrade(force: true)
        case .erg:
            targetWatts = max(50, targetWatts - 5)
            log("ERG 目标 ↓ \(targetWatts) W")
            enqueueFTMS(FTMSCommand.setTargetPower(watts: targetWatts), label: "SetTargetPower \(targetWatts)W")
        }
    }

    private func applyCurrentModeCommand() {
        guard trainerControlled else { return }
        switch mode {
        case .freeRide: sendGrade(force: true)
        case .erg:
            enqueueFTMS(FTMSCommand.setTargetPower(watts: targetWatts), label: "SetTargetPower \(targetWatts)W")
        }
    }

    private func sendGrade(force: Bool) {
        guard trainerControlled else { return }
        let grade = settings.gradePercent(forGear: gear, speedKmh: speedKmh)
        if !force, let last = lastSentGrade, abs(grade - last) < 0.2 { return }
        lastSentGrade = grade
        lastGradePercent = grade
        enqueueFTMS(FTMSCommand.setSimulation(gradePercent: grade,
                                              rollingResistance: settings.rollingResistance),
                    label: String(format: "SetSimulation grade %.2f%%", grade))
    }

    private func startGradeTimer() {
        gradeTimer?.invalidate()
        // Grade depends on speed; refresh periodically while free-riding.
        gradeTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            guard let self, self.mode == .freeRide else { return }
            self.sendGrade(force: false)
        }
    }

    // MARK: - FTMS command queue

    private func enqueueFTMS(_ data: Data, label: String) {
        log("FTMS → \(label) [\(data.hexString)]")
        commandQueue.append(data)
        pumpQueue()
    }

    private func pumpQueue() {
        guard !awaitingResponse,
              let peripheral = trainerPeripheral,
              let characteristic = controlPoint,
              !commandQueue.isEmpty else { return }
        let data = commandQueue.removeFirst()
        awaitingResponse = true
        let type: CBCharacteristicWriteType =
            characteristic.properties.contains(.write) ? .withResponse : .withoutResponse
        peripheral.writeValue(data, for: characteristic, type: type)
        responseTimeout?.cancel()
        let timeout = DispatchWorkItem { [weak self] in
            guard let self, self.awaitingResponse else { return }
            self.log("FTMS 指令超时未收到 indication，继续下一条")
            self.awaitingResponse = false
            self.pumpQueue()
        }
        responseTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0, execute: timeout)
    }

    private func controlPointResponded(_ response: FTMSControlResponse) {
        responseTimeout?.cancel()
        awaitingResponse = false
        log(String(format: "FTMS ← opcode 0x%02X %@", response.requestOpcode, response.resultDescription))
        if response.requestOpcode == 0x00 {
            if response.succeeded {
                trainerControlled = true
                enqueueFTMS(FTMSCommand.startOrResume(), label: "Start/Resume")
                applyCurrentModeCommand()
                startGradeTimer()
            } else {
                log("Request Control 被拒绝：可能有其他 App/码表正在控台，先断开它们")
            }
        }
        pumpQueue()
    }

    // MARK: - Logging

    func log(_ message: String) {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        logLines.append("[\(formatter.string(from: Date()))] \(message)")
        if logLines.count > 500 {
            logLines.removeFirst(logLines.count - 500)
        }
    }
}

// MARK: - CBCentralManagerDelegate

extension BLEManager: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        bluetoothReady = central.state == .poweredOn
        log("蓝牙状态：\(central.state.rawValue)\(bluetoothReady ? " (poweredOn)" : "")")
        if bluetoothReady && wantConnection {
            startScanning()
        }
    }

    func centralManager(_ central: CBCentralManager,
                        didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any],
                        rssi RSSI: NSNumber) {
        let advertised = advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? []
        let name = peripheral.name ?? (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? ""
        log("发现设备：\(name.isEmpty ? "(无名)" : name) RSSI \(RSSI) services \(advertised.map { $0.uuidString })")

        // Trainer first: a virtual-shifting trainer may also advertise a
        // Zwift service, so FTMS presence wins over Zwift-service presence.
        if advertised.contains(ftmsServiceUUID) {
            if trainerPeripheral == nil {
                trainerPeripheral = peripheral
                trainerName = name
                trainerState = .connecting
                peripheral.delegate = self
                central.connect(peripheral, options: nil)
                log("连接台子：\(name)")
            }
        } else if advertised.contains(clickServiceUUID)
                    || advertised.contains(clickAdvertisedUUID)
                    || name.lowercased().contains("zwift") {
            if clickPeripheral == nil {
                clickPeripheral = peripheral
                clickName = name
                clickState = .connecting
                peripheral.delegate = self
                central.connect(peripheral, options: nil)
                log("连接 Click：\(name)")
            }
        }
        if clickPeripheral != nil && trainerPeripheral != nil {
            central.stopScan()
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        if peripheral === clickPeripheral {
            clickState = .connected
            log("Click 已连接，discover service")
            peripheral.discoverServices([clickServiceUUID, clickAdvertisedUUID])
        } else if peripheral === trainerPeripheral {
            trainerState = .connected
            log("台子已连接，discover FTMS service")
            peripheral.discoverServices([ftmsServiceUUID])
        }
    }

    func centralManager(_ central: CBCentralManager,
                        didFailToConnect peripheral: CBPeripheral, error: Error?) {
        log("连接失败 \(peripheral.name ?? "")：\(error?.localizedDescription ?? "unknown")")
        handleDisconnect(peripheral)
    }

    func centralManager(_ central: CBCentralManager,
                        didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        log("断开 \(peripheral.name ?? "")：\(error?.localizedDescription ?? "正常断开")")
        handleDisconnect(peripheral)
    }

    private func handleDisconnect(_ peripheral: CBPeripheral) {
        if peripheral === clickPeripheral {
            clickState = .disconnected
            clickSyncRX = nil
            clickHandshakeSent = false
            previousClick = ClickState(plusPressed: false, minusPressed: false)
            if wantConnection {
                clickState = .connecting
                central.connect(peripheral, options: nil) // pending reconnect
                log("Click 已挂起重连（设备出现即自动连）")
            } else {
                clickPeripheral = nil
            }
        }
        if peripheral === trainerPeripheral {
            trainerState = .disconnected
            controlPoint = nil
            trainerControlled = false
            controlRequested = false
            commandQueue.removeAll()
            awaitingResponse = false
            lastSentGrade = nil
            if wantConnection {
                trainerState = .connecting
                central.connect(peripheral, options: nil)
                log("台子已挂起重连")
            } else {
                trainerPeripheral = nil
            }
        }
    }
}

// MARK: - CBPeripheralDelegate

extension BLEManager: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        if let error {
            log("discoverServices 失败：\(error.localizedDescription)")
            return
        }
        for service in peripheral.services ?? [] {
            log("service \(service.uuid.uuidString)")
            peripheral.discoverCharacteristics(nil, for: service)
        }
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        if let error {
            log("discoverCharacteristics 失败：\(error.localizedDescription)")
            return
        }
        for characteristic in service.characteristics ?? [] {
            log("  characteristic \(characteristic.uuid.uuidString) props \(characteristic.properties.rawValue)")
            switch characteristic.uuid.uuidString.uppercased() {
            case BLEUUIDs.clickAsync, BLEUUIDs.clickSyncTX:
                peripheral.setNotifyValue(true, for: characteristic)
            case BLEUUIDs.clickSyncRX:
                clickSyncRX = characteristic
            case BLEUUIDs.indoorBikeData, BLEUUIDs.controlPoint:
                peripheral.setNotifyValue(true, for: characteristic)
                if characteristic.uuid.uuidString.uppercased() == BLEUUIDs.controlPoint {
                    controlPoint = characteristic
                }
            default:
                break
            }
        }
        // Handshake / Request Control happen in
        // didUpdateNotificationStateFor, after subscriptions are active.
    }

    private func sendClickHandshakeIfReady() {
        guard !clickHandshakeSent,
              let peripheral = clickPeripheral,
              let syncRX = clickSyncRX else { return }
        clickHandshakeSent = true
        let type: CBCharacteristicWriteType =
            syncRX.properties.contains(.write) ? .withResponse : .withoutResponse
        peripheral.writeValue(ClickProtocol.handshake, for: syncRX, type: type)
        log("Click → RideOn 握手 [\(ClickProtocol.handshake.hexString)]")
    }

    private func requestTrainerControlIfReady() {
        guard !controlRequested, controlPoint != nil else { return }
        controlRequested = true
        enqueueFTMS(FTMSCommand.requestControl(), label: "Request Control")
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        if let error {
            log("读值失败 \(characteristic.uuid.uuidString)：\(error.localizedDescription)")
            return
        }
        guard let value = characteristic.value else { return }
        let bytes = [UInt8](value)
        let uuid = characteristic.uuid.uuidString.uppercased()

        switch uuid {
        case BLEUUIDs.clickAsync, BLEUUIDs.clickSyncTX:
            log("Click ← [\(value.hexString)]")
            if let state = ClickProtocol.parseFrame(bytes) {
                if state.plusPressed && !previousClick.plusPressed { handlePlus() }
                if state.minusPressed && !previousClick.minusPressed { handleMinus() }
                previousClick = state
            }
        case BLEUUIDs.indoorBikeData:
            if let data = parseIndoorBikeData(bytes) {
                if let power = data.powerWatts { powerWatts = power }
                if let cadence = data.cadenceRpm { cadenceRpm = cadence }
                if let speed = data.speedKmh { speedKmh = speed }
            } else {
                log("Indoor Bike Data 解析失败 [\(value.hexString)]")
            }
        case BLEUUIDs.controlPoint:
            log("FTMS indication ← [\(value.hexString)]")
            if let response = parseFTMSControlResponse(bytes) {
                controlPointResponded(response)
            }
        default:
            log("\(uuid) ← [\(value.hexString)]")
        }
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        if let error {
            log("写入失败 \(characteristic.uuid.uuidString)：\(error.localizedDescription)")
        }
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        if let error {
            log("订阅失败 \(characteristic.uuid.uuidString)：\(error.localizedDescription)")
            return
        }
        log("订阅 \(characteristic.uuid.uuidString) notify=\(characteristic.isNotifying)")
        guard characteristic.isNotifying else { return }
        switch characteristic.uuid.uuidString.uppercased() {
        case BLEUUIDs.clickAsync:
            sendClickHandshakeIfReady()
        case BLEUUIDs.controlPoint:
            requestTrainerControlIfReady()
        default:
            break
        }
    }
}
