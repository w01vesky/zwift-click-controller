import Foundation

// MARK: - Protocol facts (clean-room)
//
// Zwift Click v1 (single +/- pod), facts from public reverse-engineering
// write-ups (see README for sources; no third-party code copied):
//   Service        00000001-19CA-4651-86E5-FA29DCDD09D1
//   Async (notify) 00000002-19CA-4651-86E5-FA29DCDD09D1  button frames
//   SyncRX (write) 00000003-19CA-4651-86E5-FA29DCDD09D1  handshake goes here
//   SyncTX (ind.)  00000004-19CA-4651-86E5-FA29DCDD09D1  responses
//   Handshake: write ASCII "RideOn" to SyncRX.
//   Button frame: 0x37 + protobuf ClickKeyPadStatus
//     field 1 = Button_Plus, field 2 = Button_Minus,
//     enum PlayButtonStatus { ON = 0, OFF = 1 }  (0 means pressed)
//
// FTMS (Bluetooth SIG Fitness Machine Service v1.0.1):
//   Service 0x1826, Indoor Bike Data 0x2AD2 (notify),
//   Fitness Machine Control Point 0x2AD9 (write + indicate).
//   Opcodes: 0x00 Request Control, 0x07 Start/Resume, 0x08 Stop/Pause
//   (param 1 = stop, 2 = pause), 0x05 Set Target Power (sint16 LE watts),
//   0x11 Set Indoor Bike Simulation Parameters:
//     wind sint16 LE @0.001 m/s, grade sint16 LE @0.01 %,
//     Crr uint8 @0.0001, Cw uint8 @0.01 kg/m.
//   Control point response: [0x80, requestOpcode, resultCode],
//   result 0x01 = success, 0x05 = control not permitted.

enum BLEUUIDs {
    static let clickService = "00000001-19CA-4651-86E5-FA29DCDD09D1"
    /// 16-bit UUID some Zwift controllers use in advertisements instead
    /// of the full custom service UUID (unverified for Click v1).
    static let clickAdvertisedService = "FE59"
    static let clickAsync = "00000002-19CA-4651-86E5-FA29DCDD09D1"
    static let clickSyncRX = "00000003-19CA-4651-86E5-FA29DCDD09D1"
    static let clickSyncTX = "00000004-19CA-4651-86E5-FA29DCDD09D1"

    static let ftmsService = "1826"
    static let indoorBikeData = "2AD2"
    static let controlPoint = "2AD9"
}

// MARK: - Zwift Click v1 frame parsing

struct ClickState: Equatable {
    var plusPressed: Bool
    var minusPressed: Bool
}

enum ClickProtocol {
    static let handshake = Data("RideOn".utf8)

    /// Parse a 0x37 ClickKeyPadStatus frame.
    /// Returns nil for other frame types or malformed protobuf.
    /// Unknown protobuf fields are skipped.
    static func parseFrame(_ bytes: [UInt8]) -> ClickState? {
        guard let first = bytes.first, first == 0x37 else { return nil }
        var index = 1
        var plus: Bool?
        var minus: Bool?

        while index < bytes.count {
            guard let tag = readVarint(bytes, &index) else { return nil }
            let field = tag >> 3
            let wireType = tag & 0x07
            switch wireType {
            case 0: // varint
                guard let value = readVarint(bytes, &index) else { return nil }
                // PlayButtonStatus: ON = 0 (pressed), OFF = 1 (released)
                if field == 1 { plus = (value == 0) }
                if field == 2 { minus = (value == 0) }
            case 2: // length-delimited: skip
                guard let length = readVarint(bytes, &index) else { return nil }
                guard length <= UInt64(bytes.count - index) else { return nil }
                index += Int(length)
            case 5: // 32-bit: skip
                index += 4
                guard index <= bytes.count else { return nil }
            case 1: // 64-bit: skip
                index += 8
                guard index <= bytes.count else { return nil }
            default:
                return nil
            }
        }
        // A frame missing a field is treated as "that button released".
        // This is an assumption to verify against real captures (see README).
        return ClickState(plusPressed: plus ?? false, minusPressed: minus ?? false)
    }

    private static func readVarint(_ bytes: [UInt8], _ index: inout Int) -> UInt64? {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        while index < bytes.count {
            let byte = bytes[index]
            index += 1
            guard shift != 63 || byte <= 1 else { return nil }
            result |= UInt64(byte & 0x7F) << shift
            if byte & 0x80 == 0 { return result }
            shift += 7
            if shift >= 64 { return nil }
        }
        return nil
    }
}

// MARK: - FTMS encoding

enum FTMSCommand {
    static func requestControl() -> Data { Data([0x00]) }
    static func startOrResume() -> Data { Data([0x07]) }
    /// parameter 1 = stop, 2 = pause
    static func stopOrPause(pause: Bool) -> Data { Data([0x08, pause ? 2 : 1]) }

    static func setTargetPower(watts: Int) -> Data {
        let clamped = max(0, min(2000, watts))
        return Data([0x05, UInt8(clamped & 0xFF), UInt8((clamped >> 8) & 0xFF)])
    }

    static func setSimulation(gradePercent: Double,
                              windMetersPerSecond: Double = 0,
                              rollingResistance: Double = 0.004,
                              windResistance: Double = 0.51) -> Data {
        let wind = clampInt16(Int((windMetersPerSecond * 1000).rounded()))
        let grade = clampInt16(Int((gradePercent * 100).rounded()))
        let crr = UInt8(max(0, min(255, Int((rollingResistance * 10000).rounded()))))
        let cw = UInt8(max(0, min(255, Int((windResistance * 100).rounded()))))
        return Data([0x11,
                     UInt8(bitPattern: Int8(truncatingIfNeeded: wind)),
                     UInt8(bitPattern: Int8(truncatingIfNeeded: wind >> 8)),
                     UInt8(bitPattern: Int8(truncatingIfNeeded: grade)),
                     UInt8(bitPattern: Int8(truncatingIfNeeded: grade >> 8)),
                     crr, cw])
    }

    private static func clampInt16(_ value: Int) -> Int {
        max(-32768, min(32767, value))
    }
}

struct FTMSControlResponse: Equatable {
    var requestOpcode: UInt8
    var resultCode: UInt8
    var succeeded: Bool { resultCode == 0x01 }

    var resultDescription: String {
        switch resultCode {
        case 0x01: return "success"
        case 0x02: return "op code not supported"
        case 0x03: return "invalid parameter"
        case 0x04: return "operation failed"
        case 0x05: return "control not permitted"
        default: return "unknown result \(resultCode)"
        }
    }
}

func parseFTMSControlResponse(_ bytes: [UInt8]) -> FTMSControlResponse? {
    guard bytes.count >= 3, bytes[0] == 0x80 else { return nil }
    return FTMSControlResponse(requestOpcode: bytes[1], resultCode: bytes[2])
}

// MARK: - FTMS Indoor Bike Data (0x2AD2) parsing
//
// Flags uint16 LE. Bit 0 is inverted: instantaneous speed is present
// when bit 0 is CLEAR. Other bits: 1 average speed, 2 instantaneous
// cadence, 3 average cadence, 4 total distance (uint24), 5 resistance
// level, 6 instantaneous power, 7 average power, 8 expended energy
// (uint16 total + uint16/hour + uint8/minute), 9 heart rate (uint8),
// 10 metabolic equivalent (uint8), 11 elapsed time, 12 remaining time.
// Fields appear in bit order. Speed @0.01 km/h, cadence @0.5 rpm,
// power sint16 watts.

struct IndoorBikeData: Equatable {
    var speedKmh: Double?
    var cadenceRpm: Double?
    var powerWatts: Int?
    var resistanceLevel: Int?
    var heartRateBpm: Int?
}

func parseIndoorBikeData(_ bytes: [UInt8]) -> IndoorBikeData? {
    guard bytes.count >= 2 else { return nil }
    let flags = Int(bytes[0]) | (Int(bytes[1]) << 8)
    var index = 2
    var data = IndoorBikeData()

    func readUInt16() -> Int? {
        guard index + 2 <= bytes.count else { return nil }
        let value = Int(bytes[index]) | (Int(bytes[index + 1]) << 8)
        index += 2
        return value
    }
    func readInt16() -> Int? {
        guard let raw = readUInt16() else { return nil }
        return raw >= 32768 ? raw - 65536 : raw
    }
    func skip(_ count: Int) -> Bool {
        index += count
        return index <= bytes.count
    }

    if flags & (1 << 0) == 0 { // instantaneous speed present
        guard let raw = readUInt16() else { return nil }
        data.speedKmh = Double(raw) * 0.01
    }
    if flags & (1 << 1) != 0 { guard skip(2) else { return nil } } // average speed
    if flags & (1 << 2) != 0 {
        guard let raw = readUInt16() else { return nil }
        data.cadenceRpm = Double(raw) * 0.5
    }
    if flags & (1 << 3) != 0 { guard skip(2) else { return nil } } // average cadence
    if flags & (1 << 4) != 0 { guard skip(3) else { return nil } } // total distance uint24
    if flags & (1 << 5) != 0 {
        guard let raw = readInt16() else { return nil }
        data.resistanceLevel = raw
    }
    if flags & (1 << 6) != 0 {
        guard let raw = readInt16() else { return nil }
        data.powerWatts = raw
    }
    if flags & (1 << 7) != 0 { guard skip(2) else { return nil } } // average power
    if flags & (1 << 8) != 0 { guard skip(5) else { return nil } } // expended energy
    if flags & (1 << 9) != 0 {
        guard index < bytes.count else { return nil }
        data.heartRateBpm = Int(bytes[index])
        index += 1
    }
    if flags & (1 << 10) != 0 { guard skip(1) else { return nil } } // metabolic equivalent
    if flags & (1 << 11) != 0 { guard skip(2) else { return nil } } // elapsed time
    if flags & (1 << 12) != 0 { guard skip(2) else { return nil } } // remaining time

    return data
}

// MARK: - Virtual gears
//
// 24 virtual gears, geometric progression of gear ratios from
// minRatio to maxRatio (defaults 0.75 ... 5.49, ~9.4% per step,
// similar in spirit to commercial virtual shifting; tune freely).
//
// Grade conversion (physics assumption):
//   The trainer in simulation mode applies resistance for a road grade
//   at the flywheel speed v. In virtual gear with ratio r, while the
//   physical drivetrain ratio is r0, define k = r / r0. Riding at
//   flywheel speed v in this gear should feel like riding at k*v on a
//   road of grade g (fraction). Equating power gives the grade to send:
//     gradeToSend = k*g + (k-1)*Crr + CdA * v^2 * (k^3 - 1) / (m * 9.81)
//   where m = rider + bike mass (kg), Crr rolling resistance coeff.,
//   CdA drag area (m^2). At k = 1 this reduces to the road grade.
//   v is taken from the trainer-reported speed, floored at minSpeed
//   so resistance does not vanish at very low speed.
// This is a model, not a measurement; expect to tune mass/CdA/Crr and
// the ratio range after real rides. Note: at a fixed high speed the top
// gears hit the maxGradePercent clamp and plateau; in real riding the
// speed falls as grade rises, which feeds back into a lower sent grade.

struct VirtualGearSettings {
    var gearCount: Int = 24
    var minRatio: Double = 0.75
    var maxRatio: Double = 5.49
    /// Physical chainring/cog, e.g. 34/18 = 1.89 or 50/18 = 2.78
    /// (Elite-version Cog is 18T). Set to whatever you actually ride.
    var physicalRatio: Double = 34.0 / 18.0
    var riderPlusBikeMassKg: Double = 80
    var rollingResistance: Double = 0.004
    var dragAreaCdA: Double = 0.32
    var roadGradePercent: Double = 0
    var minSpeedMetersPerSecond: Double = 4
    var maxGradePercent: Double = 15
    var minGradePercent: Double = -10

    func ratio(forGear gear: Int) -> Double {
        let clamped = max(1, min(gearCount, gear))
        if gearCount <= 1 { return minRatio }
        let step = pow(maxRatio / minRatio, 1.0 / Double(gearCount - 1))
        return minRatio * pow(step, Double(clamped - 1))
    }

    /// Gear whose ratio is closest to the physical drivetrain ratio.
    func neutralGear() -> Int {
        var best = 1
        var bestDiff = Double.greatestFiniteMagnitude
        for gear in 1...gearCount {
            let diff = abs(log(ratio(forGear: gear) / physicalRatio))
            if diff < bestDiff {
                bestDiff = diff
                best = gear
            }
        }
        return best
    }

    func gradePercent(forGear gear: Int, speedKmh: Double?) -> Double {
        let k = ratio(forGear: gear) / physicalRatio
        let roadGrade = roadGradePercent / 100.0
        let speed = max(minSpeedMetersPerSecond, (speedKmh ?? 0) / 3.6)
        let aero = dragAreaCdA * speed * speed * (pow(k, 3) - 1)
            / (riderPlusBikeMassKg * 9.81)
        let grade = k * roadGrade + (k - 1) * rollingResistance + aero
        return max(minGradePercent, min(maxGradePercent, grade * 100))
    }
}

extension Data {
    var hexString: String {
        map { String(format: "%02X", $0) }.joined(separator: " ")
    }
}
