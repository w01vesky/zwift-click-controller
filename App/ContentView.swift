import SwiftUI
import UIKit

struct ContentView: View {
    @EnvironmentObject var ble: BLEManager
    @State private var showLog = false
    @State private var showSettings = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    connectionSection
                    modePicker
                    metricsSection
                    controlSection
                    settingsSection
                    logSection
                }
                .padding()
            }
            .navigationTitle("Click Trainer")
            .onAppear { UIApplication.shared.isIdleTimerDisabled = true }
            .onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
        }
    }

    // MARK: Sections

    private var connectionSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            statusRow(title: "Zwift Click", state: ble.clickState, name: ble.clickName)
            statusRow(title: "骑行台 FTMS", state: ble.trainerState, name: ble.trainerName)
            HStack {
                Button("扫描并连接") { ble.startScanning() }
                    .buttonStyle(.borderedProminent)
                Button("断开") { ble.disconnectAll() }
                    .buttonStyle(.bordered)
                Spacer()
                Button("停止台子") { ble.stopTrainer() }
                    .buttonStyle(.bordered)
                    .foregroundColor(.red)
            }
        }
    }

    private func statusRow(title: String, state: DeviceState, name: String) -> some View {
        HStack {
            Circle()
                .fill(state == .connected ? Color.green : (state == .disconnected ? Color.gray : Color.orange))
                .frame(width: 10, height: 10)
            Text(title).font(.headline)
            Text(name.isEmpty ? "" : name).foregroundColor(.secondary)
            Spacer()
            Text(state.rawValue).foregroundColor(.secondary)
        }
    }

    private var modePicker: some View {
        Picker("模式", selection: Binding(
            get: { ble.mode },
            set: { ble.setMode($0) }
        )) {
            ForEach(RideMode.allCases) { mode in
                Text(mode.rawValue).tag(mode)
            }
        }
        .pickerStyle(.segmented)
    }

    private var metricsSection: some View {
        HStack(spacing: 12) {
            metric(title: "功率", value: ble.powerWatts.map { "\($0)" } ?? "--", unit: "W")
            metric(title: "踏频", value: ble.cadenceRpm.map { String(format: "%.0f", $0) } ?? "--", unit: "rpm")
            metric(title: "速度", value: ble.speedKmh.map { String(format: "%.1f", $0) } ?? "--", unit: "km/h")
        }
    }

    private func metric(title: String, value: String, unit: String) -> some View {
        VStack {
            Text(title).font(.caption).foregroundColor(.secondary)
            HStack(alignment: .lastTextBaseline, spacing: 2) {
                Text(value).font(.system(size: 32, weight: .bold, design: .rounded))
                Text(unit).font(.caption).foregroundColor(.secondary)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
        .background(Color.secondary.opacity(0.12))
        .cornerRadius(12)
    }

    private var controlSection: some View {
        VStack(spacing: 8) {
            if ble.mode == .freeRide {
                Text("虚拟档位").font(.caption).foregroundColor(.secondary)
                Text("\(ble.gear) / \(ble.settings.gearCount)")
                    .font(.system(size: 56, weight: .bold, design: .rounded))
                Text("齿比 \(String(format: "%.2f", ble.settings.ratio(forGear: ble.gear)))"
                     + (ble.lastGradePercent.map { " · 发送坡度 \(String(format: "%.2f", $0))%" } ?? ""))
                    .foregroundColor(.secondary)
            } else {
                Text("ERG 目标功率").font(.caption).foregroundColor(.secondary)
                Text("\(ble.targetWatts) W")
                    .font(.system(size: 56, weight: .bold, design: .rounded))
                Text("Click +/- 每次调 5 W").foregroundColor(.secondary)
            }
            HStack(spacing: 24) {
                Button {
                    ble.shiftDown()
                } label: {
                    Image(systemName: "minus.circle.fill").font(.system(size: 56))
                }
                Button {
                    ble.shiftUp()
                } label: {
                    Image(systemName: "plus.circle.fill").font(.system(size: 56))
                }
            }
        }
    }

    private var settingsSection: some View {
        DisclosureGroup("参数（自由骑换算）", isExpanded: $showSettings) {
            VStack(alignment: .leading, spacing: 12) {
                sliderRow(title: "人+车质量", value: $ble.settings.riderPlusBikeMassKg,
                          range: 50...120, format: "%.0f kg")
                sliderRow(title: "物理齿比 前盘/Cog", value: $ble.settings.physicalRatio,
                          range: 1.0...4.0, format: "%.2f")
                sliderRow(title: "路面坡度", value: $ble.settings.roadGradePercent,
                          range: -5...10, format: "%.1f %%")
                sliderRow(title: "CdA", value: $ble.settings.dragAreaCdA,
                          range: 0.15...0.6, format: "%.2f")
                sliderRow(title: "Crr", value: $ble.settings.rollingResistance,
                          range: 0.001...0.012, format: "%.3f")
                Text("改完参数后按一次 +/- 或切模式即生效。物理齿比按实际前盘除以 Cog 齿数填（Elite 版 Cog 18T：小盘 34/18≈1.89，大盘 50/18≈2.78）。")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            .padding(.top, 8)
        }
    }

    private func sliderRow(title: String, value: Binding<Double>,
                           range: ClosedRange<Double>, format: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title)
                Spacer()
                Text(String(format: format, value.wrappedValue)).foregroundColor(.secondary)
            }
            Slider(value: value, in: range)
        }
    }

    private var logSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("调试日志（原始 BLE 帧）").font(.headline)
                Spacer()
                Button(showLog ? "收起" : "展开") { showLog.toggle() }
            }
            if showLog {
                HStack {
                    Button("复制日志") {
                        UIPasteboard.general.string = ble.logText
                    }
                    .buttonStyle(.bordered)
                    ShareLink(item: ble.logText) {
                        Text("导出/分享")
                    }
                    .buttonStyle(.bordered)
                    Button("清空") { ble.clearLog() }
                        .buttonStyle(.bordered)
                }
                ScrollView {
                    Text(ble.logLines.suffix(200).joined(separator: "\n"))
                        .font(.system(size: 11, design: .monospaced))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }
                .frame(height: 260)
                .background(Color.secondary.opacity(0.08))
                .cornerRadius(8)
            }
        }
    }
}
