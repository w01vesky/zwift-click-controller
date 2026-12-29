import Foundation
import Combine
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
/// is only sent after a matching indication for the previous one,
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
    private var pendingOpcode: UInt8?
    private var responseTimeout: DispatchWorkItem?
    private enum Phase { case idle, requesting, starting, running, stopping, stopped, failed, resetting }
    private var phase: Phase = .idle
    private var stopRequested = false
    private var lastSentGrade: Double?
    private var gradeTimer: Timer?

    private let clickServiceUUID = CBUUID(string: BLEUUIDs.clickService)
    private let clickAdvertisedUUID = CBUUID(string: BLEUUIDs.clickAdvertisedService)
    private let ftmsServiceUUID = CBUUID(string: BLEUUIDs.ftmsService)
    private var clickHandshakeSent = false
    private var asyncReady = false
    private var syncTXReady = false

    override init() {
        super.init()
        gear = settings.neutralGear()
        central = CBCentralManager(delegate: self, queue: .main)
    }

    // MARK: - Public actions

    func startScanning() {
        guard phase != .stopping, phase != .resetting else { log("正在停止或断开，请稍后重试"); return }
        stopRequested = false
        scanAndConnect()
        requestTrainerControlIfReady()
    }

    private func scanAndConnect() {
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
        let devices = [clickPeripheral, trainerPeripheral].compactMap { $0 }
        resetDevices()
        for device in devices { central.cancelPeripheralConnection(device) }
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
        guard phase != .stopping else { return }
        stopRequested = true
        stopRefresh()
        commandQueue.removeAll()
        switch phase {
        case .running, .starting, .failed:
            phase = .stopping
        case .requesting:
            log("等待控制权后停止")
            return
        default:
            log("停止请求已记录，当前无法或无需重复发送")
            return
        }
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
        guard phase == .running, !stopRequested else { log("台子未就绪，跳过模式或坡度指令"); return }
        switch mode {
        case .freeRide: sendGrade(force: true)
        case .erg:
            enqueueFTMS(FTMSCommand.setTargetPower(watts: targetWatts), label: "SetTargetPower \(targetWatts)W")
        }
    }

    private func sendGrade(force: Bool) {
        guard phase == .running, !stopRequested else { log("台子未就绪，跳过模式或坡度指令"); return }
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
        if data.first == 0x05 || data.first == 0x11 {
            guard phase == .running, !stopRequested else {
                log("尚未取得控制权并启动，跳过 " + label)
                return
            }
        }
        log("FTMS → \(label) [\(data.hexString)]")
        commandQueue.append(data)
        pumpQueue()
    }

    private func pumpQueue() {
        guard pendingOpcode == nil,
              let peripheral = trainerPeripheral,
              let characteristic = controlPoint,
              !commandQueue.isEmpty else { return }
        let data = commandQueue.removeFirst()
        pendingOpcode = data.first
        let type: CBCharacteristicWriteType =
            characteristic.properties.contains(.write) ? .withResponse : .withoutResponse
        peripheral.writeValue(data, for: characteristic, type: type)
        responseTimeout?.cancel()
        let timeout = DispatchWorkItem { [weak self] in
            guard let self, self.pendingOpcode == data.first else { return }
            self.abortProcedure("FTMS 超时 " + data.hexString)
        }
        responseTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0, execute: timeout)
    }

    private func stopRefresh() {
        gradeTimer?.invalidate()
        gradeTimer = nil
        lastSentGrade = nil
    }

    private func resetTrainer() {
        stopRefresh()
        responseTimeout?.cancel()
        responseTimeout = nil
        pendingOpcode = nil
        commandQueue.removeAll()
        controlPoint = nil
        phase = .idle
        powerWatts = nil
        cadenceRpm = nil
        speedKmh = nil
        lastGradePercent = nil
    }

    private func resetClick() {
        clickSyncRX = nil
        asyncReady = false
        syncTXReady = false
        clickHandshakeSent = false
        previousClick = ClickState(plusPressed: false, minusPressed: false)
    }

    private func resetDevices() {
        resetTrainer()
        resetClick()
        trainerPeripheral?.delegate = nil
        clickPeripheral?.delegate = nil
        trainerPeripheral = nil
        clickPeripheral = nil
        trainerName = ""
        clickName = ""
        trainerState = .disconnected
        clickState = .disconnected
    }

    // FTMS has no transaction ID. Never reuse the link after an ambiguous write.
    private func abortProcedure(_ reason: String) {
        log(reason + "，中止队列并断开，点击扫描并连接重试")
        resetTrainer()
        phase = .resetting
        if let device = trainerPeripheral { central.cancelPeripheralConnection(device) }
    }

    private func controlPointResponded(_ response: FTMSControlResponse) {
        guard pendingOpcode == response.requestOpcode else {
            log("忽略未匹配的 FTMS 响应 " + String(response.requestOpcode))
            return
        }
        responseTimeout?.cancel()
        pendingOpcode = nil
        log(String(format: "FTMS ← opcode 0x%02X %@", response.requestOpcode, response.resultDescription))
        if phase == .stopping && response.requestOpcode != 0x08 {
            pumpQueue() // Stop follows the outstanding procedure, even if it failed.
            return
        }
        guard response.succeeded else {
            stopRefresh()
            commandQueue.removeAll()
            phase = .failed
            log("控制流程失败，点击扫描并连接重试")
            return
        }
        switch response.requestOpcode {
        case 0x00:
            phase = .starting
            if stopRequested { stopTrainer() }
            else { enqueueFTMS(FTMSCommand.startOrResume(), label: "Start/Resume") }
        case 0x07:
            phase = .running
            applyCurrentModeCommand()
            startGradeTimer()
        case 0x08:
            phase = .stopped
            log("已停止，点击扫描并连接重新启动")
        default:
            pumpQueue()
        }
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
        if !bluetoothReady {
            resetDevices()
        } else if wantConnection {
            scanAndConnect()
        }
    }

    func centralManager(_ central: CBCentralManager,
                        didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any],
                        rssi RSSI: NSNumber) {
        guard wantConnection, bluetoothReady else { return }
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
        guard wantConnection, bluetoothReady else { return }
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
            resetClick()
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
            let reconnect = wantConnection && bluetoothReady && phase != .resetting
            resetTrainer()
            if reconnect {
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
                sendClickHandshakeIfReady()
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
        guard asyncReady, syncTXReady, !clickHandshakeSent,
              let peripheral = clickPeripheral,
              let syncRX = clickSyncRX else { return }
        clickHandshakeSent = true
        let type: CBCharacteristicWriteType =
            syncRX.properties.contains(.write) ? .withResponse : .withoutResponse
        peripheral.writeValue(ClickProtocol.handshake, for: syncRX, type: type)
        log("Click → RideOn 握手 [\(ClickProtocol.handshake.hexString)]")
    }

    private func requestTrainerControlIfReady() {
        guard !stopRequested, controlPoint?.isNotifying == true,
              phase == .idle || phase == .failed || phase == .stopped else { return }
        phase = .requesting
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
            guard characteristic === controlPoint else { return }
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
            if characteristic === controlPoint, pendingOpcode != nil {
                abortProcedure(error.localizedDescription)
                return
            }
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

        switch characteristic.uuid.uuidString.uppercased() {
        case BLEUUIDs.clickAsync:
            asyncReady = characteristic.isNotifying
            sendClickHandshakeIfReady()
        case BLEUUIDs.clickSyncTX:
            syncTXReady = characteristic.isNotifying
            sendClickHandshakeIfReady()
        case BLEUUIDs.controlPoint:
            requestTrainerControlIfReady()
        default:
            break
        }
    }
}
