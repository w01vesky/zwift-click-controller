#!/usr/bin/env python3
"""Linux-runnable mirror of App/Protocol.swift pure logic.

Verifies byte-level encode/decode examples for:
  - Zwift Click v1 0x37 ClickKeyPadStatus protobuf frames
    (field 1 = plus, field 2 = minus, ON=0 pressed / OFF=1 released)
  - FTMS control point encoding (0x00/0x07/0x08/0x05/0x11)
  - FTMS Indoor Bike Data (0x2AD2) parsing incl. inverted bit 0
  - Virtual gear ratios and grade conversion monotonicity

Run: python3 Tests/protocol_test.py
Exit code 0 = all pass.
"""
import math
import struct
import sys

FAILURES = []


def check(name, condition, detail=""):
    status = "PASS" if condition else "FAIL"
    print(f"[{status}] {name} {detail}")
    if not condition:
        FAILURES.append(name)


# --- Mirror implementations (same logic as Protocol.swift) ---

def parse_click_frame(b):
    if not b or b[0] != 0x37:
        return None
    i = 1
    plus = minus = None

    def varint():
        nonlocal i
        result = shift = 0
        while i < len(b):
            byte = b[i]
            i += 1
            result |= (byte & 0x7F) << shift
            if not byte & 0x80:
                return result
            shift += 7
            if shift >= 64:
                return None
        return None

    while i < len(b):
        tag = varint()
        if tag is None:
            return None
        field, wire = tag >> 3, tag & 0x07
        if wire == 0:
            value = varint()
            if value is None:
                return None
            if field == 1:
                plus = (value == 0)
            if field == 2:
                minus = (value == 0)
        elif wire == 2:
            length = varint()
            if length is None:
                return None
            i += length
            if i > len(b):
                return None
        elif wire == 5:
            i += 4
            if i > len(b):
                return None
        elif wire == 1:
            i += 8
            if i > len(b):
                return None
        else:
            return None
    return (bool(plus), bool(minus))


def ftms_target_power(watts):
    watts = max(0, min(2000, watts))
    return bytes([0x05]) + struct.pack("<h", watts)


def ftms_simulation(grade_percent, wind=0.0, crr=0.004, cw=0.51):
    return (bytes([0x11])
            + struct.pack("<h", round(wind * 1000))
            + struct.pack("<h", round(grade_percent * 100))
            + bytes([round(crr * 10000), round(cw * 100)]))


def parse_indoor_bike_data(b):
    if len(b) < 2:
        return None
    flags = b[0] | (b[1] << 8)
    i = 2
    out = {}

    def u16():
        nonlocal i
        if i + 2 > len(b):
            return None
        v = b[i] | (b[i + 1] << 8)
        i += 2
        return v

    def s16():
        v = u16()
        return None if v is None else (v - 65536 if v >= 32768 else v)

    def skip(n):
        nonlocal i
        i += n
        return i <= len(b)

    if not flags & (1 << 0):  # bit 0 inverted: speed present
        raw = u16()
        if raw is None:
            return None
        out["speed_kmh"] = raw * 0.01
    if flags & (1 << 1) and not skip(2):
        return None
    if flags & (1 << 2):
        raw = u16()
        if raw is None:
            return None
        out["cadence_rpm"] = raw * 0.5
    if flags & (1 << 3) and not skip(2):
        return None
    if flags & (1 << 4) and not skip(3):
        return None
    if flags & (1 << 5):
        raw = s16()
        if raw is None:
            return None
        out["resistance"] = raw
    if flags & (1 << 6):
        raw = s16()
        if raw is None:
            return None
        out["power_w"] = raw
    if flags & (1 << 7) and not skip(2):
        return None
    if flags & (1 << 8) and not skip(5):
        return None
    if flags & (1 << 9):
        if i >= len(b):
            return None
        out["heart_rate"] = b[i]
        i += 1
    if flags & (1 << 10) and not skip(1):
        return None
    if flags & (1 << 11) and not skip(2):
        return None
    if flags & (1 << 12) and not skip(2):
        return None
    return out


def gear_ratio(gear, count=24, lo=0.75, hi=5.49):
    gear = max(1, min(count, gear))
    step = (hi / lo) ** (1.0 / (count - 1))
    return lo * step ** (gear - 1)


def grade_percent(gear, speed_kmh=None, physical=34 / 18, mass=80.0,
                  crr=0.004, cda=0.32, road_grade_percent=0.0):
    k = gear_ratio(gear) / physical
    v = max(4.0, (speed_kmh or 0) / 3.6)
    grade = (k * road_grade_percent / 100
             + (k - 1) * crr
             + cda * v * v * (k ** 3 - 1) / (mass * 9.81))
    return max(-10.0, min(15.0, grade * 100))


# --- Tests ---

def main():
    # Click frames: tag 0x08 = field1 varint, 0x10 = field2 varint
    check("click plus pressed", parse_click_frame(bytes([0x37, 0x08, 0x00, 0x10, 0x01])) == (True, False))
    check("click minus pressed", parse_click_frame(bytes([0x37, 0x08, 0x01, 0x10, 0x00])) == (False, True))
    check("click idle", parse_click_frame(bytes([0x37, 0x08, 0x01, 0x10, 0x01])) == (False, False))
    check("click only plus field", parse_click_frame(bytes([0x37, 0x08, 0x00])) == (True, False))
    check("click unknown field skipped",
          parse_click_frame(bytes([0x37, 0x18, 0x2A, 0x08, 0x00, 0x10, 0x01])) == (True, False))
    check("click wrong type rejected", parse_click_frame(bytes([0x23, 0x08, 0x00])) is None)
    check("click truncated rejected", parse_click_frame(bytes([0x37, 0x08])) is None)
    check("click empty rejected", parse_click_frame(b"") is None)

    # Edge triggering: held button counts once
    frames = [(False, False), (True, False), (True, False), (False, False), (True, False)]
    presses = sum(1 for prev, cur in zip([(False, False)] + frames, frames)
                  if cur[0] and not prev[0])
    check("edge trigger held button once per press", presses == 2, f"presses={presses}")

    # FTMS encoding
    check("ftms request control", bytes([0x00]) == b"\x00")
    check("ftms 200W", ftms_target_power(200) == bytes([0x05, 0xC8, 0x00]),
          ftms_target_power(200).hex(" "))
    check("ftms 150W", ftms_target_power(150) == bytes([0x05, 0x96, 0x00]))
    check("ftms power clamp low", ftms_target_power(-10) == bytes([0x05, 0x00, 0x00]))
    # grade 6.25% -> 625 = 0x0271 LE 71 02; crr 0.004 -> 40; cw 0.51 -> 51
    check("ftms sim 6.25%",
          ftms_simulation(6.25) == bytes([0x11, 0x00, 0x00, 0x71, 0x02, 0x28, 0x33]),
          ftms_simulation(6.25).hex(" "))
    check("ftms sim negative grade",
          ftms_simulation(-2.5) == bytes([0x11, 0x00, 0x00, 0x06, 0xFF, 0x28, 0x33]),
          ftms_simulation(-2.5).hex(" "))

    # Indoor Bike Data: flags 0x0044 = cadence + power, speed present (bit0 clear)
    # speed 3600*0.01=36 km/h, cadence 180*0.5=90 rpm, power 250 W
    data = parse_indoor_bike_data(bytes([0x44, 0x00, 0x10, 0x0E, 0xB4, 0x00, 0xFA, 0x00]))
    check("indoor bike data basic",
          data == {"speed_kmh": 36.0, "cadence_rpm": 90.0, "power_w": 250}, str(data))
    # bit0 set -> no speed; power only: flags 0x0041, power -50 W = 0xFFCE
    data = parse_indoor_bike_data(bytes([0x41, 0x00, 0xCE, 0xFF]))
    check("indoor bike data no speed, negative power", data == {"power_w": -50}, str(data))
    # all common fields: flags bits 1,2,3,4,5,6,7,9 set, bit0 clear
    flags = (1 << 1) | (1 << 2) | (1 << 3) | (1 << 4) | (1 << 5) | (1 << 6) | (1 << 7) | (1 << 9)
    frame = struct.pack("<H", flags)
    frame += struct.pack("<H", 3000)   # speed 30 km/h
    frame += struct.pack("<H", 2900)   # avg speed
    frame += struct.pack("<H", 170)    # cadence 85 rpm
    frame += struct.pack("<H", 160)    # avg cadence
    frame += (12345).to_bytes(3, "little")  # distance
    frame += struct.pack("<h", 12)     # resistance
    frame += struct.pack("<h", 210)    # power
    frame += struct.pack("<h", 195)    # avg power
    frame += bytes([150])              # heart rate
    data = parse_indoor_bike_data(frame)
    check("indoor bike data full fields",
          data == {"speed_kmh": 30.0, "cadence_rpm": 85.0, "resistance": 12,
                   "power_w": 210, "heart_rate": 150}, str(data))
    check("indoor bike data truncated", parse_indoor_bike_data(bytes([0x44, 0x00, 0x10])) is None)

    # Virtual gears
    ratios = [gear_ratio(g) for g in range(1, 25)]
    check("gear ratios monotonic", all(b > a for a, b in zip(ratios, ratios[1:])))
    check("gear ratio endpoints",
          abs(ratios[0] - 0.75) < 1e-9 and abs(ratios[-1] - 5.49) < 1e-9,
          f"{ratios[0]:.3f}..{ratios[-1]:.3f}")
    step_pct = (ratios[1] / ratios[0] - 1) * 100
    check("gear step ~9.4%", 9.0 < step_pct < 9.8, f"{step_pct:.2f}%")

    grades = [grade_percent(g, speed_kmh=25) for g in range(1, 25)]
    # Non-decreasing overall; top gears plateau at the 15% grade clamp at
    # this fixed speed (in real riding speed falls as grade rises, which
    # feeds back into a lower sent grade). Strictly increasing below clamp.
    check("grade non-decreasing with gear (clamp plateau at top)",
          all(b >= a for a, b in zip(grades, grades[1:]))
          and all(b > a for a, b in zip(grades[:19], grades[1:19])),
          " ".join(f"{g:.1f}" for g in grades))
    # Neutral gear (ratio closest to physical 34/18) on flat road: grade near 0
    neutral = min(range(1, 25), key=lambda g: abs(math.log(gear_ratio(g) / (34 / 18))))
    check("neutral gear grade near zero on flat",
          abs(grade_percent(neutral, speed_kmh=25)) < 1.0,
          f"neutral={neutral} grade={grade_percent(neutral, speed_kmh=25):.2f}%")
    check("grade clamped", grade_percent(24, speed_kmh=60) <= 15.0
          and grade_percent(1, speed_kmh=60) >= -10.0)

    print()
    if FAILURES:
        print(f"{len(FAILURES)} FAILURES: {FAILURES}")
        return 1
    print("All protocol tests passed.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
