# Click Trainer — Zwift Click v1 + FTMS 骑行台自研控制器（MVP）

自研 iPhone App：用 Zwift Click v1（单个 +/- 按钮）的按键控制 Elite Direto X
等 FTMS 智能骑行台，不订阅 Zwift、不买 BikeControl。SideStore 自行签名安装。

- 自由骑模式：24 个虚拟档，Click +/- 变速，App 换算成 FTMS simulation
  坡度指令发给台子
- ERG 模式：设定目标瓦数，Click +/- 每次调 5 W
- 显示功率 / 踏频 / 速度 / 档位 / 连接状态，原始 BLE 帧日志可复制/导出
- 断线自动挂起重连，骑行时屏幕常亮，后台蓝牙模式已声明

> 状态：MVP 脚手架。协议逻辑有 Python 等价测试（见下），但 Swift 代码
> **尚未在 Xcode 编译验证**（开发机是 Linux），硬件也未实测（台子在墨尔本）。
> 第一次 GitHub Actions 编译和第一次连真机都可能要修小问题，日志就是为此准备的。

## 架构

```
Zwift Click v1 ──BLE 私有协议──▶ iPhone App ──BLE FTMS──▶ Direto X
                 (0x37 按键帧)     算档位/坡度      (0x11 坡度 / 0x05 ERG)
Garmin 970 / BSC300：只能当记录仪读功率，不能同时控台（会打架）
```

文件：

| 文件 | 作用 |
|---|---|
| `App/Protocol.swift` | 纯协议逻辑：Click 帧解析、FTMS 编码/解析、虚拟档位与坡度换算。无 UI/BLE 依赖 |
| `App/BLEManager.swift` | CoreBluetooth 双设备连接、握手、FTMS 指令队列（串行等 indication）、重连、日志 |
| `App/ContentView.swift` | SwiftUI 界面：状态、指标、档位/ERG、参数、日志导出 |
| `App/ClickTrainerApp.swift` | App 入口 |
| `App/Info.plist` | 蓝牙权限说明、后台蓝牙模式（与 project.yml 同步维护） |
| `project.yml` | XcodeGen 工程定义（不要手写 .xcodeproj） |
| `.github/workflows/build-unsigned-ipa.yml` | macOS runner 编译未签名 IPA 并上传 artifact |
| `Tests/protocol_test.py` | Linux 可跑的协议等价测试 |

## 协议事实与来源（clean-room）

只用了公开的协议事实，自己实现，**没有复制 BikeControl / QZ 等 GPL 项目的代码**。

Zwift Click v1：

- GATT service `00000001-19CA-4651-86E5-FA29DCDD09D1`；Async（notify，
  按键帧）`…0002…`、SyncRX（write，握手）`…0003…`、SyncTX（indicate）`…0004…`
- 握手：向 SyncRX 写 ASCII `RideOn`
- 按键帧：`0x37` + protobuf `ClickKeyPadStatus`，field 1 = Plus、
  field 2 = Minus，枚举 `ON = 0`（按下）/ `OFF = 1`（松开）。
  例：Plus 按下 ≈ `37 08 00 10 01`，Minus 按下 ≈ `37 08 01 10 00`
- 来源：公开逆向整理，如 zwiftplay 项目 issue 中的 .proto 定义
  （https://github.com/ajchellew/zwiftplay/issues/5）、
  SB20-power-proxy 的 clean-room 研究笔记
  （https://github.com/cauldnz/SB20-power-proxy/blob/main/code/findings/zwift-controls-research.md）、
  Makinolo 的 Zwift 控制器协议博客。Click v1 无加密、无服务器解锁，
  这点多个第三方实现一致。

FTMS（Bluetooth SIG Fitness Machine Service v1.0.1，官方规范）：
https://www.bluetooth.com/wp-content/uploads/Files/Specification/HTML/ftms-v1-0-1_1756429637/FTMS_v1.0.1/out/en/index-en.html

- Service `0x1826`；Indoor Bike Data `0x2AD2`（notify）；
  Control Point `0x2AD9`（write + indicate）
- Opcode：`0x00` Request Control、`0x07` Start/Resume、
  `0x08` Stop/Pause（参数 1=stop，2=pause）、
  `0x05` Set Target Power（sint16 LE，瓦）、
  `0x11` Set Indoor Bike Simulation Parameters
  （wind sint16 LE @0.001 m/s、grade sint16 LE @0.01 %、
  Crr uint8 @0.0001、Cw uint8 @0.01 kg/m）
- Control Point 回复 `[0x80, 请求 opcode, 结果]`，`0x01` 成功、
  `0x05` control not permitted。指令必须串行：等上一条 indication 再发下一条
- Indoor Bike Data：flags uint16 LE，**bit 0 反转**（bit0=0 才有瞬时速度）；
  其后按 bit 顺序：平均速度、瞬时踏频（@0.5 rpm）、平均踏频、总距离
  （uint24）、阻力等级、瞬时功率（sint16 W）、平均功率、消耗能量
  （5 字节）、心率、MET、已用时间、剩余时间。速度 @0.01 km/h

虚拟档位换算（本 App 的模型假设，不是实测结论）：

- 24 档齿比等比数列 0.75 → 5.49（每档约 +9.0%）
- 设虚拟齿比 r、物理齿比 r0（前盘/Cog，参数可调）、k = r/r0，
  飞轮速度 v（台子报的速度，下限 4 m/s），路面坡度 g（小数）：
  发送坡度 = k·g + (k−1)·Crr + CdA·v²·(k³−1)/(m·9.81)
  即「在虚拟档以飞轮速度 v 骑 ≈ 在真实路面以 k·v 骑」的功率等价。
  k=1 时退化为路面坡度。质量 m、CdA、Crr、路面坡度都在 App 参数里可调
- 已知模型特性：固定高速时最高几档会触到坡度上限（默认 15%）平台化；
  真实骑行中坡度变大速度会降，发送坡度随之回落（每 2 秒按新速度刷新，
  变化 <0.2% 不发）。手感不对就调质量/CdA/齿比范围，或改模型

## LiveContainer 直装与 AltSource 更新

首次成功发布后，在 LiveContainer 选择从 URL 安装，粘贴以下 IPA 直链，无需解压 Actions artifact。

https://github.com/w01vesky/zwift-click-controller/releases/download/latest/ZwiftClickController-unsigned.ipa

也可在 LiveContainer 或 SideStore 中添加以下 AltSource 源。

https://raw.githubusercontent.com/w01vesky/zwift-click-controller/main/apps.json

每次成功发布都会替换 `latest` 的 IPA。源里的 108490 字节是估算值，实际大小会随构建变化。发布新版时需同步更新 `apps.json` 中的版本、日期和大小。同版本重新构建可能不会触发自动更新，可用直链重新安装。

LiveContainer 内的蓝牙后台能力可能受限，锁屏或切换应用后连接可能中断。正式骑行建议通过 SideStore 独立安装。

## 编译与安装（GitHub Actions → SideStore）

前提：一个 GitHub 账号（公开仓库 macOS runner 免费；私有仓库消耗
Actions 额度，macOS 分钟数有倍率）。

1. 在 GitHub 新建仓库，把本目录全部文件推上去（分支 `main`）。
   `.xcodeproj` 不用推，CI 里由 XcodeGen 生成
2. 打开仓库 Actions 页，`Build unsigned IPA` 会自动跑（也可手动
   Run workflow）。流程：跑 Python 协议测试 → 装 XcodeGen 生成工程 →
   `xcodebuild` 无签名编译（iphoneos / Release）→ 打包
   `ZwiftClickController-unsigned.ipa` → 上传 artifact
3. 编译成功后在该次运行页面下载 artifact，解压得到 `.ipa`
4. 把 `.ipa` 传到 iPhone（文件 App / AirDrop 均可），用 SideStore
   打开签名安装（需要 LocalDevVPN/StosVPN 回环开着）
5. 免费 Apple ID 签名 7 天过期，记得在 SideStore 里 Refresh；
   侧载 App 上限 3 个（SideStore 本身占 1 个）

编译失败时把 Actions 日志发回来修；最常见的是 Swift 小语法问题，
因为这份代码没在本地 Xcode 编过。

## 首次实测清单（回墨尔本后，按顺序来）

准备：台子通电、Click 装新电池、手机蓝牙开。先关掉其他可能控台的
App/码表（Garmin 970、BSC300 不要连台子控功率；Zwift/MyWhoosh 不开）。

1. **只连 Click 看日志**：台子先断电。打开 App → 扫描并连接 →
   展开调试日志。预期：发现 Zwift 设备 → 连接 → 订阅 `…0002…` →
   发 `RideOn` 握手。按 +/-，日志应出现 `Click ← [37 08 …]` 帧，
   且界面档位随之增减。把这段日志复制保存——这是验证协议假设的
   第一手数据
2. **连台子看数据**：台子通电，重新扫描。预期：发现 FTMS 设备 →
   订阅 `2AD2`/`2AD9` → `Request Control` 回复 `80 00 01` →
   `Start/Resume`。踩几脚，功率/踏频/速度应有数值
3. **ERG 小功率试**：切 ERG，目标先设 100 W，踩到稳定踏频，
   感受阻力是否锁功率；按 Click + 两次到 110 W，看阻力是否跟上。
   Direto X 的 ERG 本身有振荡，别用它判断对错，看平均功率
4. **自由骑变速**：切自由骑，中等踏频稳定踩，逐档 + 到高档、
   再逐档 − 回低档，感受阻力阶梯是否单调、幅度是否合理。
   记录「几档开始太重/太轻」，回来调参数（先调物理齿比和质量）
5. **断线重连**：骑行中把 Click 拿远/关蓝牙再开，看是否自动重连、
   档位是否保持
6. 全程日志导出保存，任何一步不对先看日志再改代码

安全：首次试 ERG/高档位时手扶稳、功率从低开始；App 里有「停止台子」
按钮（发 FTMS Stop）。台子阻力异常时直接停踩、断电。

## 已知风险与未核实项

- **Swift 未编译验证**：开发环境无 Xcode。已按 iOS 16 API 自查，
  但第一次 CI 编译可能报小错
- **Click v1 握手细节未实测**：只写 `RideOn` 是否足够、是否需要
  额外激活字节（如 v2 的 `FF 04 00`）、是否需要保活，待真机日志确认。
  若连上但按 +/- 无帧，先看日志里 SyncTX 有无回复，再考虑补激活字节
- **Click 广播 UUID 未实测**：可能广播 16 位 `FE59` 而非完整自定义
  UUID，代码两个都扫、都认；台子也可能广播 Zwift service，
  代码以 FTMS 优先识别台子，避免误认
- **按键帧字段缺失语义是假设**：帧里没出现的按钮按「已松开」处理；
  若实测帧格式不同（如只发变化的字段），按日志修正解析
- **Direto X 的 FTMS 行为未实测**：是否要求先 Start 才接受
  simulation、坡度上限、指令回复时序、速度字段是否齐全，
  都待真机确认。代码已做指令串行 + 3 秒超时兜底
- **坡度换算模型未经骑行验证**：手感大概率要调参，甚至换模型
  （如固定每档坡度增量）。参数都暴露在界面里
- 免费签名 7 天刷新、3 个侧载上限，是 SideStore 路线的固有成本
- 本 App 是个人自用工具，未做上架合规处理；Zwift 协议为逆向事实，
  固件更新可能使其失效

## 测试

```bash
python3 Tests/protocol_test.py
```

24 项检查：Click 帧解析（含未知字段跳过、截断拒绝、长按边沿触发）、
FTMS 指令编码字节样例、Indoor Bike Data 解析（含 bit0 反转、全字段、
负功率）、虚拟齿比单调性、坡度换算单调性与钳位。CI 里也会先跑它。
它验证的是协议逻辑的等价实现，不替代 Swift 编译和真机测试。

## 给 Codex 的交叉审查提示词

把整个仓库给 Codex，用这段：

```
请审查这个 iOS App 仓库（Zwift Click v1 + FTMS 骑行台控制器，SwiftUI +
CoreBluetooth，iOS 16，XcodeGen 生成工程，GitHub Actions 无签名编译）。
重点查：
1. Swift 编译错误：API 用法、类型推断、@Published/Binding 嵌套结构体
   （$ble.settings.xxx 绑 Slider）、ShareLink/NavigationStack 的 iOS 16 可用性；
2. CoreBluetooth 时序：订阅生效前发握手/Request Control、双设备
   discover 顺序、断线重连后 characteristic 引用失效、指令队列在
   indication 丢失/超时/断线时是否会卡死；
3. 协议解析边界：0x37 protobuf 解析、FTMS Indoor Bike Data flags
   字段顺序与长度、0x11 simulation 编码的定点缩放与钳位；
4. project.yml（XcodeGen）与 workflow 是否能在 macos-latest 上
   一次编出未签名 IPA，Info.plist 键是否齐全；
5. 虚拟档位坡度换算公式的量纲与边界（速度为 0、高档钳位平台期）。
只报问题和修改建议，按严重程度排序，不要重写整个文件；
不要参考或复制 BikeControl/QZ 等 GPL 项目的代码。
```
