import AppKit
import CoreGraphics
import Darwin
import Foundation
import IOKit
import OSLog
import QuartzCore
import os

// MARK: - 原始触点手势识别（macOS 27.2 误分类问题的根治方案）
//
// 背景：macOS 27.2 会把「三指滑动 + 拇指搭板」的接触场整体分类成捏合族 CGEvent
// （type 30 + f110=23），字段签名与真四指捏合完全一致；滑动噪声流的 f124 累计幅度
// 在 ±0.2~0.7 振荡、水平滑动单调正增长收于深正值，与真捏合在帧级/会话形态级/
// 终态级全部不可区分（三轮带标签追踪实测）。CGEvent 是系统识别器**分类后**的
// 输出，逐触点运动学不经事件流——帧级判别没有出路。
//
// 本模块改走 **MultitouchSupport 私有框架的原始触点流**（LaunchOS 同款路线）：
// - dlopen 从 dyld 共享缓存解析（27.2 起磁盘二进制已删，符号链接悬空，但缓存仍在；
//   框架不可用时优雅降级为无手势，不影响其它唤起入口）；
// - 125Hz 逐触点帧：ID / 归一化坐标 / 相位（3=makeTouch 4=touching 5=breakTouch）；
// - 识别器自己做捏合判定：≥4 触点候选 + **位移否决**（滑动 = 每指大位移、跨度不变；
//   捏合 = 每指小位移、跨度大变。判别式 spreadDelta/maxFingerMove：滑动 0.10~0.21，
//   捏合 0.59~1.52，实测干净分离）+ 张开度驱动跟手进度（跟手完整保留）；
// - 系统侧双开抑制：过滤型 tap 只处理 type 30（捏合族载荷帧），但无法区分设备
//   和手势子类型。未否决的四指候选持续保持临时保护，确认后以 confirmTail 覆盖
//   逐指抬起尾帧；否决保留短窗，同批触点不续期；tap 层追踪已放行的在途手势，
//   绝不吞掉已向系统放行 Began 的手势终帧（改为 Cancelled 放行，避免系统启动台
//   卡在半透明态挡住窗口拖拽）。三指滑动和双指缩放自身不会建立抑制。
// - 效率：单指空闲帧（光标移动/单指滚动）不跑识别器，125Hz 只在多触活动或
//   触点数变化时识别；识别器同步跑在 MT 回调线程（主线程拥塞不拖慢否决决策），
//   事件经邮箱合并后投递主线程；抑制 tap 跑在专用线程，吞帧决策不被主线程
//   UI 阻塞。
// - 多设备（O10）：MTDeviceCreateList 枚举内建 + 外接触控板（Magic Mouse 按
//   族 ID / 表面朝向排除），每设备独立识别器，同代共用管线和邮箱；IOKit 热插拔通知 + 睡眠
//   唤醒自愈触发设备重启，设备引用每次停止时配平释放。
// - 辅助功能权限仅抑制 tap 需要：无权限时手势照常可用，只是真捏合期间系统侧
//   启动台手势可能同时响应（UI 文案按「可选」表述）。

public enum PinchGestureEventPhase: Sendable {
    case began
    case changed
    case ended
    case cancelled
}

/// 进度范围 −1...1：收拢为正（展开面板），张开为负（收起面板）。
public struct PinchGestureEvent: Sendable {
    public let phase: PinchGestureEventPhase
    public let signedProgress: CGFloat
    /// 有符号进度的变化速度（进度/秒），只在 ended 上有意义（截止到终值所取
    /// 样本、PinchTouchThresholds.velocityWindow 窗口内的最小二乘斜率）；其余为 0。
    public let velocity: CGFloat
    /// 仅用于实验动画；去尾前后估速不可信时为零，不参与提交判定。
    var settleVelocity: CGFloat = 0

    public init(phase: PinchGestureEventPhase, signedProgress: CGFloat, velocity: CGFloat = 0) {
        self.phase = phase
        self.signedProgress = signedProgress
        self.velocity = velocity
    }
}

/// 单帧单触点的解读结果（在 MT 回调同步解析和识别）。
struct TouchSample: Sendable {
    let id: Int32
    let state: Int32
    let x: Float
    let y: Float
}

/// 一次 ingest 的产出：手势事件 + 系统侧抑制决策所需的会话状态。
struct IngestOutcome {
    var events: [PinchGestureEvent] = []
    /// 识别器会话在本帧存活（含本帧新开），本身不触发抑制续期。
    var sessionActive = false
    /// 本帧发生位移否决（判定为滑动）——同批触点首次否决可开启短抑制窗，并非立即放行。
    var vetoed = false
    var pinchConfirmed = false
    var sessionClosed = false
}

// MARK: - 识别阈值（2026-11-21 真机原始触点实测标定）

enum PinchTouchThresholds {
    /// 候选会话的最少同时接触数（四指捏合；五指同样接受）。
    static let minContacts = 4
    /// 位移否决起步值：每指位移低于此值不参与否决（落指抖动噪声）。
    static let movementFloor: Float = 0.06
    /// 张开度变化 / 每指最大位移 低于此比值判定为平移（滑动），否决会话。
    /// 实测（2026-11-21 真机带标签数据）：滑动 0.10~0.21，捏合 0.59~1.52。
    /// 2026-11-24 由 0.40 下调：那批捏合样本是「四指对称收拢」，漏掉了系统
    /// 推荐的「拇指 + 三指」手法里最常见的**拇指主导**捏合（三指基本不动、
    /// 拇指向上收）——平均两两间距里三条指-指间距不变，把拇指的位移稀释一半：
    /// 几何推算 ratio 仅 0.43~0.49，且在过识别门前（拇指要走约 0.10 才攒够
    /// emitFloor）全程暴露在否决下，拇指走弧线 / 手腕轻转的一点横向分量就跌破
    /// 0.40 → 会话被静默否决，用户感知为「偶尔捏了没反应」。取滑动上沿 0.21
    /// 与拇指主导捏合下沿 0.43 的中点。
    static let vetoRatio: Float = 0.32
    /// 张开度累计达到才开始投递进度（识别点，跟手从这里起步）。
    static let emitFloor: Float = 0.05
    /// 完整捏合行程对应的张开度变化（实测真捏合 0.22~0.38，取保守档）。
    static let fullTrip: Float = 0.30
    /// 会话结束后允许新候选的冷却期（防止同批触点立刻重开会话）。
    static let sessionCooldown: TimeInterval = 0.25
    /// 松手终值去尾窗口（≈3 帧，从最后一个进度样本倒推）：只用来**剔除回落**——
    /// 末样本比窗口前的锚点更小（逐指抬起的张开度回落）就取锚点；仍在增长就取
    /// 末样本（窗口中间的冲高不参与，不做峰值保持）。
    /// 2026-11-25 真机 trace：快速捏合整段只有 40~70ms、5~9 帧，松手前进度
    /// 单调上升、没有一例回落；旧实现无条件扔掉最后 24ms，等于砍掉一半行程，
    /// 34 次里有 7 次峰值已过 0.5 却被判成未过半弹回。
    static let releaseTrim: TimeInterval = 0.024
    /// 松手速度估计窗口（≈6 帧最小二乘斜率，截止到终值所取样本，不含去尾剔除的回落帧）。
    static let velocityWindow: TimeInterval = 0.048
    /// 多指位移否决后暂保留旧版的短抑制窗，直到真机对照双开与切空间成功率。
    /// 同批触点只开启一次，不随帧续期（因此也不会超过原 900ms 上限）。
    static let swipeLatchWindow: TimeInterval = 0.60
    /// 快甩提交：松手速度 ≥ 此值（进度/秒）、方向背离零点、进度 ≥ flingMinProgress
    /// 即按速度方向提交。真机 trace：慢速跟手松手时 0~2.5/s，快速捏合 4.5~9.4/s；
    /// 未过半的快捏（0.35~0.47）全部 ≥ 5.3/s。取 3.0 留出余量。
    static let flingVelocity: CGFloat = 3.0
    static let flingMinProgress: CGFloat = 0.25
    /// 进度历史保留窗口（松手去尾取值用；后续速度估计共用同一缓冲）。
    static let historyWindow: TimeInterval = 0.15
    /// 失触宽限：会话成员短暂失触（帧内消失且无 breakTouch）严格短于此值
    /// 不结束会话（单指状态抖动一两帧不应让手势「断掉」）。
    static let dropoutGrace: TimeInterval = 0.024
    /// 未确认四指候选的临时保护步长：四指在板且未否决期间逐帧续期，松手即清零。
    static let suppressTail: TimeInterval = 0.10
    /// 捏合确认后的压制尾窗：覆盖「首指抬起触发 ended 到其余手指完全离板」之间
    /// 系统侧仍会发送的 type 30 尾帧，避免慢速逐指抬起时系统启动台跟随弹出。
    static let confirmTail: TimeInterval = 0.60
}

// MARK: - 单调时钟

/// 会话时序与默认估速使用单调时钟（O8）：mach 绝对时间（开机起算），不受 NTP 校时或
/// 手动改时间的跳变影响（系统时钟跳变会让吞帧窗口卡住或冷却期失效）。
/// 识别器冷却、抑制器吞帧窗口、MT 回调时序共用；trace 日志仍用系统时钟
/// （方便与系统日志对照）。
enum GestureClock {
    @inline(__always) static func now() -> TimeInterval { CACurrentMediaTime() }
}

// MARK: - MTTouch 结构（MultitouchSupport 96 字节布局，社区公认逆向结果，
// 2026-11-21 本机探针按偏移验证：state@20、normalizedPosition@32/36）

struct MTTouch {
    let frame: Int32            // 0
    private let reserved0: Int32 // 4（对齐填充）
    let timestamp: Double       // 8
    let identifier: Int32       // 16
    let state: Int32            // 20
    let fingerId: Int32         // 24
    let handId: Int32           // 28
    let normalizedPositionX: Float // 32
    let normalizedPositionY: Float // 36
    let normalizedVelocityX: Float // 40
    let normalizedVelocityY: Float // 44
    let total: Float            // 48
    let pressure: Float         // 52
    let angle: Float            // 56
    let majorAxis: Float        // 60
    let minorAxis: Float        // 64
    let absolutePositionX: Float // 68
    let absolutePositionY: Float // 72
    let absoluteVelocityX: Float // 76
    let absoluteVelocityY: Float // 80
    private let reserved1: Int32 // 84
    private let reserved2: Int32 // 88
    let density: Float          // 92
}

// MARK: - 原始触点捏合识别器（纯状态机，可注入时间做确定性测试）

/// 识别器无 UI 依赖，也不访问全局抑制器。生产中由 TouchFramePipeline 串行驱动；
/// 单元测试可独立注入时钟。
final class PinchTouchRecognizer {

    private struct TrackedContact {
        var id: Int32
        var x: Float
        var y: Float
        var originX: Float
        var originY: Float
        var state: Int32
    }

    struct ProgressSample {
        let t: TimeInterval  // 本地时间，始终用于去尾
        let p: CGFloat
        var fitTime: TimeInterval?  // MT 异常后，旧样本仅保留去尾资格，不再参与拟合

        init(t: TimeInterval, p: CGFloat, fitTime: TimeInterval? = nil) {
            self.t = t
            self.p = p
            self.fitTime = fitTime ?? t
        }
    }

    private var contacts: [Int32: TrackedContact] = [:]
    private(set) var sessionActive = false
    private var sessionEmitting = false
    private var baselineSpread: Float = 0
    private var lastProgress: CGFloat = 0
    private var cooldownUntil: TimeInterval = 0
    // O1：会话内峰值 |spreadDelta|——过识别门后位移否决的判据分子
    private var peakAbsDelta: Float = 0
    // O2：会话成员固定；成员子集变化时把基线平移到 delta 连续的位置
    private var members: Set<Int32> = []
    private var activeKey: [Int32] = []       // 上一帧参与计算的成员 id（升序）
    private var lastSpreadDelta: Float = 0
    // O3：进度历史（松手终值去尾）与失触宽限起点
    private var history: [ProgressSample] = []
    private(set) var dropoutDeadline: TimeInterval?
    private(set) var sessionNumber: UInt64 = 0
    private(set) var dropoutNumber: UInt64 = 0
    private let traceSource: String

    static let mtVelocityExperiment = ProcessInfo.processInfo.environment["LAUNCHX_PINCH_MT_VELOCITY"] == "1"
    private let useMTVelocity: Bool
    private var previousMT: TimeInterval?
    private let verticalScale: Float
    private let usesRelativeProgress: Bool
    private var relativeProgress: RelativePinchProgress?

    init(traceSource: String = "dev=test", calibration: PinchCalibration = .baseline,
         surface: (width: Int32, height: Int32)? = nil, useMTVelocity: Bool = false) {
        self.useMTVelocity = useMTVelocity
        self.traceSource = traceSource
        verticalScale = calibration.verticalScale(surface: surface)
        usesRelativeProgress = calibration.usesRelativeProgress
    }

    /// 在处理新帧之前检查宽限。冷却从逻辑截止开始，而不是迟到的执行时刻。
    func expireDropout(now: TimeInterval) -> IngestOutcome? {
        guard let deadline = dropoutDeadline, now >= deadline else { return nil }
        var outcome = IngestOutcome()
        endSession(now: deadline, reason: "dropout", into: &outcome)
        return outcome
    }

    /// 处理一帧触点采样。MT 帧只包含当前仍在传感器上的触点；消失的触点视为已离开。
    func ingest(_ samples: [TouchSample], now: TimeInterval, timestamp: TimeInterval = 0) -> IngestOutcome {
        var outcome = expireDropout(now: now) ?? IngestOutcome()

        // 1. 重建触点表：已有 id 保留落点原点，新 id 以首次接触点为原点
        var updated: [Int32: TrackedContact] = [:]
        for s in samples {
            let y = s.y * verticalScale
            if var existing = contacts[s.id] {
                existing.x = s.x
                existing.y = y
                existing.state = s.state
                updated[s.id] = existing
            } else {
                updated[s.id] = TrackedContact(
                    id: s.id, x: s.x, y: y, originX: s.x, originY: y, state: s.state
                )
            }
        }
        // A member that briefly disappears keeps its original displacement reference.
        for id in members where updated[id] == nil {
            if var missing = contacts[id] {
                missing.state = 0
                updated[id] = missing
            }
        }
        contacts = updated
        let touching = contacts.values.filter { $0.state == 3 || $0.state == 4 }

        // 2. 会话进行中：更新位移与张开度，执行否决/投递（否决会就地关闭会话）
        if sessionActive {
            if let previousMT {
                // O8 / ASVS 2.2.1, 2.2.3：异常间隔不参与拟合，本会话不再切回 MT。
                let gap = timestamp - previousMT
                if timestamp.isFinite, gap >= 0.001, gap <= PinchTouchThresholds.historyWindow {
                    self.previousMT = timestamp
                } else {
                    self.previousMT = nil
                    for i in history.indices { history[i].fitTime = nil }
                    TrackpadTouchMonitor.trace("MT-FALLBACK \(traceSource) session=\(sessionNumber) mono=\(now) gap=\(gap)")
                }
            }
            advanceSession(touching: touching, now: now, into: &outcome)
        }

        // 3. 无会话且不在冷却期：≥minContacts 触点即开候选
        if !sessionActive, touching.count >= PinchTouchThresholds.minContacts, now >= cooldownUntil {
            sessionActive = true
            sessionEmitting = false
            // 落点原点重置为会话开启位：位移否决语义 = 本会话内的位移。
            // 触点 id 复用/上一批手势的残留原点会污染本批判定（把「落板位
            // 跳变」累计成每指位移 → 误否决），会话开启即归零。
            for var c in touching {
                c.originX = c.x
                c.originY = c.y
                contacts[c.id] = c
            }
            // 成员固定为开启时刻的全部触点（O2）：会话中新落下的手指（第 5 指
            // 落板）不参与张开度/位移计算，其起落不影响会话生死。activeKey 同步
            // 初始化，否则首帧 advanceSession 会误触发一次基线平移吞掉首帧位移。
            members = Set(touching.map(\.id))
            activeKey = touching.sorted { $0.id < $1.id }.map(\.id)
            lastSpreadDelta = 0
            peakAbsDelta = 0
            history = []
            dropoutDeadline = nil
            sessionNumber &+= 1
            previousMT = useMTVelocity && timestamp.isFinite && timestamp > 0 ? timestamp : nil
            baselineSpread = Self.spread(of: touching) ?? 0
            relativeProgress = usesRelativeProgress ? RelativePinchProgress(spread: baselineSpread) : nil
            lastProgress = 0
            if TrackpadTouchMonitor.traceEnabled {
                TrackpadTouchMonitor.trace(
                    "SESSION-OPEN \(traceSource) session=\(sessionNumber) mono=\(now) members=\(activeKey.map(String.init).joined(separator: ",")) baseline=\(baselineSpread) velocityClock=\(previousMT == nil ? "local" : "mt")"
                )
            }
        }

        // 4. 会话收尾：按成员口径判定——成员中仍在触的数跌破候选下限才是松手
        // 意图，四指会话里第 5 指的起落不改变会话生死（O2）。
        if sessionActive {
            let memberTouching = touching.filter { members.contains($0.id) }.count
            if memberTouching < PinchTouchThresholds.minContacts {
                // 明确抬指（breakTouch 及之后）立即结束；否则先给失触宽限（O3-B）：
                // 单指状态抖动一两帧不应让手势「断掉」。宽限期内不投递、不否决
                // （advanceSession 的成员守卫已保证），也不续期确认尾窗。
                let explicitLift = samples.contains { members.contains($0.id) && $0.state >= 5 }
                if explicitLift {
                    endSession(now: now, reason: "lift", into: &outcome)
                } else if dropoutDeadline == nil {
                    dropoutNumber &+= 1
                    dropoutDeadline = now + PinchTouchThresholds.dropoutGrace
                }
            } else {
                dropoutDeadline = nil
            }
        }

        outcome.sessionActive = sessionActive
        return outcome
    }

    /// 会话进行中的一帧。产生的手势事件与否决/确认标记写入 outcome。
    private func advanceSession(touching: [TrackedContact], now: TimeInterval, into outcome: inout IngestOutcome) {
        // 只用「仍在触的会话成员」参与计算：会话中新落下的非成员触点不污染
        // 张开度与位移口径（O2）。成员跌破候选下限：交给收尾逻辑按「松手/失触」
        // 落位，不走否决（此时 spread 不可靠，且抬手滑移是正常现象）。
        let active = touching.filter { members.contains($0.id) }.sorted { $0.id < $1.id }
        guard active.count >= PinchTouchThresholds.minContacts else { return }

        // 每指位移：当前接触成员相对各自落点的最大位移
        var maxFingerMove: Float = 0
        for c in active {
            let dx = c.x - c.originX
            let dy = c.y - c.originY
            maxFingerMove = max(maxFingerMove, (dx * dx + dy * dy).squareRoot())
        }

        // 张开度变化：当前成员平均两两间距 - 会话起点间距
        guard let raw = Self.spread(of: active) else { return }
        let key = active.map(\.id)
        relativeProgress?.update(spread: raw, membersChanged: key != activeKey)
        if key != activeKey {
            // 成员子集变化（会话成员抬起，新落指不是成员不会走到这里）：把基线
            // 平移到能让本帧 delta 与上一帧连续的位置，进度不跳变（O2）。
            baselineSpread = raw - lastSpreadDelta
            activeKey = key
        }
        let spreadDelta = raw - baselineSpread
        lastSpreadDelta = spreadDelta

        // 位移否决：手指大幅平移而跨度几乎不变 = 滑动（LaunchOS movementThreshold 同款）。
        // 过识别门前用当帧 |delta|——阈值按该口径实测标定（滑动 0.10~0.21），不动；
        // 过门后改用会话内峰值 |delta|（O1）：不抬手反向过零、捏合后整手漂移时
        // 当帧 delta 趋近 0，按当帧判定会把进行中的手势误判成滑动取消。
        peakAbsDelta = max(peakAbsDelta, spreadDelta.magnitude)
        let evidence = sessionEmitting ? peakAbsDelta : spreadDelta.magnitude
        let ratio = evidence / max(maxFingerMove, 0.0001)
        TrackpadTouchMonitor.trace("GEOMETRY \(traceSource) session=\(sessionNumber) mono=\(now) members=\(key.map(String.init).joined(separator: ",")) spread=\(raw) delta=\(spreadDelta) move=\(maxFingerMove) ratio=\(ratio)")
        if maxFingerMove > PinchTouchThresholds.movementFloor, ratio < PinchTouchThresholds.vetoRatio {
            outcome.vetoed = true
            outcome.sessionClosed = true
            // 诊断「捏了没反应」的首要线索：否决当帧的位移 / 张开度 / 比值。
            if TrackpadTouchMonitor.traceEnabled {
                TrackpadTouchMonitor.trace("SESSION-VETO \(traceSource) session=\(sessionNumber) mono=\(now) emitting=\(sessionEmitting) peak=\(peakAbsDelta)")
            }
            if sessionEmitting {
                outcome.events.append(PinchGestureEvent(phase: .cancelled, signedProgress: lastProgress))
            }
            closeSession(cooldownFrom: now)
            return
        }

        // 识别门：张开度累计过识别点才开始投递（此前滑动噪声已被否决拦下）
        if !sessionEmitting, spreadDelta.magnitude >= PinchTouchThresholds.emitFloor {
            sessionEmitting = true
            outcome.pinchConfirmed = true
            outcome.events.append(PinchGestureEvent(phase: .began, signedProgress: 0))
        }

        if sessionEmitting {
            let progress = min(max(spreadDelta.magnitude / PinchTouchThresholds.fullTrip, 0), 1)
            // 方向映射与系统启动台手势同向：捏合收拢（跨度收窄）= 展开面板（正进度），
            // 张开 = 收起面板（负进度）。用户实测反馈「手势反了」即指此向。
            lastProgress = relativeProgress?.progress ?? (spreadDelta > 0 ? -CGFloat(progress) : CGFloat(progress))
            outcome.events.append(PinchGestureEvent(phase: .changed, signedProgress: lastProgress))
            // 进度历史：松手终值去尾（O3-A）与后续速度估计共用，只保留最近窗口。
            history.append(ProgressSample(t: now, p: lastProgress, fitTime: previousMT))
            let cutoff = now - PinchTouchThresholds.historyWindow
            while let first = history.first, first.t < cutoff {
                history.removeFirst()
            }
        }
    }

    private func closeSession(cooldownFrom now: TimeInterval? = nil) {
        sessionActive = false
        sessionEmitting = false
        lastProgress = 0
        if let now { cooldownUntil = now + PinchTouchThresholds.sessionCooldown }
        peakAbsDelta = 0
        members = []
        activeKey = []
        lastSpreadDelta = 0
        history = []
        dropoutDeadline = nil
    }

    /// 会话正常收尾（松手 / 失触超宽限）：投递中则补 ended，终值按松手去尾。
    private func endSession(now: TimeInterval, reason: String, into outcome: inout IngestOutcome) {
        outcome.sessionClosed = true
        if sessionEmitting {
            let (final, velocity, settleVelocity) = Self.releaseEstimate(
                history: history, fallback: lastProgress, evaluateSettle: Self.settleExperiment
            )
            var event = PinchGestureEvent(phase: .ended, signedProgress: final, velocity: velocity)
            event.settleVelocity = settleVelocity
            outcome.events.append(event)
            if TrackpadTouchMonitor.traceEnabled {
                TrackpadTouchMonitor.trace("SESSION-END \(traceSource) session=\(sessionNumber) mono=\(now) reason=\(reason) final=\(final) v=\(velocity) peak=\(peakAbsDelta)")
            }
        } else if TrackpadTouchMonitor.traceEnabled {
            // 未过识别门就松手：张开度没攒够 emitFloor（捏得太轻 / 起步太慢）。
            TrackpadTouchMonitor.trace("SESSION-END \(traceSource) session=\(sessionNumber) mono=\(now) reason=\(reason) silent peak=\(peakAbsDelta)")
        }
        closeSession(cooldownFrom: now)
    }

    private static let settleExperiment = ProcessInfo.processInfo.environment["LAUNCHX_PINCH_SETTLE"] == "1"

    /// ended 终值与松手速度（O3-A 去尾，只剔回落）。
    ///
    /// 时间基准取**最后一个进度样本**而非会话结束时刻：失触路径要等
    /// dropoutGrace 才收尾，零触点帧还可能停发直到下次落指，按结束时刻倒推
    /// 会让窗口落空、速度归零。
    ///
    /// 终值：锚点 = 末样本前 releaseTrim 之外最近的样本；取「锚点 / 末样本」中
    /// 沿末样本方向幅度更大的一个——
    /// - 逐指抬起造成回落：末样本更小 → 取锚点，过半的捏合不被拖到线下；
    /// - 快速捏合松手前仍在增长：末样本更大 → 取末样本，不砍掉真实行程；
    /// - 窗口内先冲高再回收：中间的冲高不参与（不做峰值保持），取锚点；
    /// - 窗口内过零反向：方向以末样本为准，锚点反号时直接取末样本。
    /// 用户在松手前超过 releaseTrim 主动往回收时，锚点已落在回收段上，
    /// 取消不会被峰值误判成提交。
    ///
    /// 速度：截止到终值所取样本、向前 velocityWindow 内的最小二乘斜率——
    /// 被去尾剔除的回落帧不参与拟合，抬手滑移不会把快甩速度拉低或翻号。
    ///
    /// 历史不足（无样本）时退回 fallback（lastProgress）、速度 0。
    static func releaseEstimate(
        history: [ProgressSample], fallback: CGFloat, evaluateSettle: Bool
    ) -> (progress: CGFloat, velocity: CGFloat, settleVelocity: CGFloat) {
        guard let lastIndex = history.indices.last else { return (fallback, 0, 0) }
        let end = history[lastIndex]
        let cut = end.t - PinchTouchThresholds.releaseTrim
        var pick = lastIndex
        if let anchor = history.lastIndex(where: { $0.t < cut }) {
            let sign: CGFloat = end.p >= 0 ? 1 : -1
            if history[anchor].p * sign > end.p * sign {
                pick = anchor
            }
        }
        let selected = history[pick]
        let velocity = slope(of: history[...pick])
        guard evaluateSettle, velocity.isFinite, velocity != 0, selected.p.isFinite,
              hasFitSpan(history[...pick]), hasFitSpan(history[...lastIndex]) else {
            return (selected.p, velocity, 0)
        }
        let raw = pick == lastIndex ? velocity : slope(of: history[...lastIndex])
        let agrees = raw.isFinite && raw != 0 && raw.sign == velocity.sign
        return (selected.p, velocity, agrees ? velocity : 0)
    }

    /// 回调积压时，避免仅靠不足 1 ms 的样本间隔给弹簧注入高速。
    private static func hasFitSpan(_ samples: ArraySlice<ProgressSample>) -> Bool {
        guard let end = samples.last?.fitTime else { return false }
        return samples.contains { sample in
            guard let t = sample.fitTime else { return false }
            return (0.001...PinchTouchThresholds.velocityWindow).contains(end - t)
        }
    }

    /// 截止末样本、向前 velocityWindow 内样本的最小二乘斜率（进度/秒），
    /// 比首尾差分抗单帧抖动。样本不足 2 个返回 0。
    private static func slope(of samples: ArraySlice<ProgressSample>) -> CGFloat {
        guard let until = samples.last?.fitTime else { return 0 }
        let window = samples.compactMap { sample -> (t: Double, p: CGFloat)? in
            guard let t = sample.fitTime, t >= until - PinchTouchThresholds.velocityWindow else { return nil }
            return (t, sample.p)
        }
        guard window.count >= 2 else { return 0 }
        let n = Double(window.count)
        let meanT = window.reduce(0) { $0 + $1.t } / n
        let meanP = window.reduce(0) { $0 + Double($1.p) } / n
        var num = 0.0
        var den = 0.0
        for sample in window {
            let dt = sample.t - meanT
            num += dt * (Double(sample.p) - meanP)
            den += dt * dt
        }
        return den > 0 ? CGFloat(num / den) : 0
    }

    /// Another device confirmed first. Losing a silent candidate is not a user
    /// gesture end; after that board lifts it can start fresh without a cooldown.
    func discardUnconfirmedCandidate() {
        guard sessionActive, !sessionEmitting else { return }
        closeSession()
    }

    /// 外部中止（设备停止 / 重置）：投递中的会话补发 cancelled，供窗口层回退
    /// 半途的跟手状态；无会话或未投递时返回空。
    /// 时钟与 ingest 一致（GestureClock 单调时钟，O8）——否则冷却期按纪元秒
    /// 写入、按开机秒比较，会话在设备重启后被永久卡死。
    func abort(now: TimeInterval = GestureClock.now()) -> [PinchGestureEvent] {
        guard sessionActive else { return [] }
        let events: [PinchGestureEvent] = sessionEmitting
            ? [PinchGestureEvent(phase: .cancelled, signedProgress: lastProgress)]
            : []
        closeSession(cooldownFrom: now)
        return events
    }

    /// 接触点的平均两两间距（≥3 点才有意义）。
    private static func spread(of touching: [TrackedContact]) -> Float? {
        guard touching.count >= 3 else { return nil }
        var sum: Float = 0
        var pairs = 0
        for i in 0..<touching.count {
            for j in (i + 1)..<touching.count {
                let dx = touching[i].x - touching[j].x
                let dy = touching[i].y - touching[j].y
                sum += (dx * dx + dy * dy).squareRoot()
                pairs += 1
            }
        }
        return pairs > 0 ? sum / Float(pairs) : nil
    }
}

// MARK: - 识别 pipeline 与事件邮箱（识别器下沉 MT 线程，O7）

/// MT 线程投递、主线程取走的事件邮箱。主线程积压时连续的 changed 合并为
/// 最新一条——进度是绝对量（非增量），合并不损失信息；主线程不再对积压帧
/// 逐帧重复写 pinchTransitionProgress 产生无效渲染。
final class PinchEventMailbox: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: [PinchGestureEvent] = []
    private var drainScheduled = false
    /// 设备停止后关闭：此后 post 一律丢弃（在途回调的晚到投递不再进入主线程）。
    private var closed = false

    /// 返回 true 表示调用方需要调度一次主线程 drain。
    func post(_ events: [PinchGestureEvent]) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return false }
        for event in events {
            if event.phase == .changed, let last = pending.last, last.phase == .changed {
                pending[pending.count - 1] = event
            } else {
                pending.append(event)
            }
        }
        guard !pending.isEmpty, !drainScheduled else { return false }
        drainScheduled = true
        return true
    }

    func drain() -> [PinchGestureEvent] {
        lock.lock()
        defer { lock.unlock() }
        drainScheduled = false
        defer { pending.removeAll(keepingCapacity: true) }
        return pending
    }

    /// 停止的设备代不再投递积压事件。
    func close() {
        lock.lock()
        defer { lock.unlock() }
        closed = true
        drainScheduled = false
        pending.removeAll()
    }
}

// MARK: - MultitouchSupport 私有框架桥接

/// dlopen 加载 MultitouchSupport（磁盘二进制在 macOS 27.2 被删，dyld 共享缓存仍在）；
/// 加载失败返回 nil，调用方优雅降级为无手势。
@MainActor
final class MultitouchBridge {
    let handle: UnsafeMutableRawPointer
    let isAvailable: @convention(c) () -> Bool
    let createDefault: @convention(c) () -> UnsafeMutableRawPointer?
    /// 返回 CFArrayRef（本机全部 MT 设备）。社区逆向的可选符号：缺失时
    /// 退化为仅默认设备（O10），不影响主流程。
    let createList: (@convention(c) () -> UnsafeMutableRawPointer?)?
    let registerContactFrame: @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?) -> Void
    let start: @convention(c) (UnsafeMutableRawPointer?, Int32) -> Int32
    let stop: @convention(c) (UnsafeMutableRawPointer?) -> Int32
    let isRunning: @convention(c) (UnsafeMutableRawPointer?) -> Bool
    // 以下为可选符号（缺失时相应能力退化，不影响启用）：
    /// 停止设备时注销回调，释放设备前保证不再回调到已释放对象。
    let unregisterContactFrame: (@convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?) -> Void)?
    /// 设备族 ID（内建板 109、Magic Mouse 112 等，本机探针 2026-11-23 确认）。
    let getFamilyID: (@convention(c) (UnsafeMutableRawPointer?, UnsafeMutablePointer<Int32>) -> Int32)?
    /// 传感器表面尺寸（宽、高；单位为 0.01mm 量级，只用于判断横竖比）。
    let getSensorSurfaceDimensions: (@convention(c) (UnsafeMutableRawPointer?, UnsafeMutablePointer<Int32>, UnsafeMutablePointer<Int32>) -> Int32)?

    static let frameworkPath = "/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport"
    private static var cached: MultitouchBridge?

    static func load(logger: Logger) -> MultitouchBridge? {
        if let cached { return cached }
        guard let handle = dlopen(frameworkPath, RTLD_LAZY) else {
            let reason = dlerror().map { String(cString: $0) } ?? "unknown"
            logger.warning("MultitouchSupport 加载失败（\(reason, privacy: .public)），手势入口停用")
            return nil
        }
        func sym(_ name: String) -> UnsafeMutableRawPointer? { dlsym(handle, name) }
        guard
            let isAvailable = sym("MTDeviceIsAvailable"),
            let createDefault = sym("MTDeviceCreateDefault"),
            let registerContactFrame = sym("MTRegisterContactFrameCallback"),
            let start = sym("MTDeviceStart"),
            let stop = sym("MTDeviceStop"),
            let isRunning = sym("MTDeviceIsRunning")
        else {
            logger.warning("MultitouchSupport 符号缺失，手势入口停用")
            return nil
        }
        if MemoryLayout<MTTouch>.stride != 96 {
            logger.error("MTTouch 布局异常 stride=\(MemoryLayout<MTTouch>.stride)，手势入口停用")
            return nil
        }
        let bridge = MultitouchBridge(
            handle: handle,
            isAvailable: unsafeBitCast(isAvailable, to: (@convention(c) () -> Bool).self),
            createDefault: unsafeBitCast(createDefault, to: (@convention(c) () -> UnsafeMutableRawPointer?).self),
            createList: sym("MTDeviceCreateList").map {
                unsafeBitCast($0, to: (@convention(c) () -> UnsafeMutableRawPointer?).self)
            },
            registerContactFrame: unsafeBitCast(registerContactFrame, to: (@convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?) -> Void).self),
            start: unsafeBitCast(start, to: (@convention(c) (UnsafeMutableRawPointer?, Int32) -> Int32).self),
            stop: unsafeBitCast(stop, to: (@convention(c) (UnsafeMutableRawPointer?) -> Int32).self),
            isRunning: unsafeBitCast(isRunning, to: (@convention(c) (UnsafeMutableRawPointer?) -> Bool).self),
            unregisterContactFrame: sym("MTUnregisterContactFrameCallback").map {
                unsafeBitCast($0, to: (@convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?) -> Void).self)
            },
            getFamilyID: sym("MTDeviceGetFamilyID").map {
                unsafeBitCast($0, to: (@convention(c) (UnsafeMutableRawPointer?, UnsafeMutablePointer<Int32>) -> Int32).self)
            },
            getSensorSurfaceDimensions: sym("MTDeviceGetSensorSurfaceDimensions").map {
                unsafeBitCast($0, to: (@convention(c) (UnsafeMutableRawPointer?, UnsafeMutablePointer<Int32>, UnsafeMutablePointer<Int32>) -> Int32).self)
            }
        )
        cached = bridge
        return bridge
    }

    private init(
        handle: UnsafeMutableRawPointer,
        isAvailable: @convention(c) () -> Bool,
        createDefault: @convention(c) () -> UnsafeMutableRawPointer?,
        createList: (@convention(c) () -> UnsafeMutableRawPointer?)?,
        registerContactFrame: @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?) -> Void,
        start: @convention(c) (UnsafeMutableRawPointer?, Int32) -> Int32,
        stop: @convention(c) (UnsafeMutableRawPointer?) -> Int32,
        isRunning: @convention(c) (UnsafeMutableRawPointer?) -> Bool,
        unregisterContactFrame: (@convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?) -> Void)?,
        getFamilyID: (@convention(c) (UnsafeMutableRawPointer?, UnsafeMutablePointer<Int32>) -> Int32)?,
        getSensorSurfaceDimensions: (@convention(c) (UnsafeMutableRawPointer?, UnsafeMutablePointer<Int32>, UnsafeMutablePointer<Int32>) -> Int32)?
    ) {
        self.handle = handle
        self.isAvailable = isAvailable
        self.createDefault = createDefault
        self.createList = createList
        self.registerContactFrame = registerContactFrame
        self.start = start
        self.stop = stop
        self.isRunning = isRunning
        self.unregisterContactFrame = unregisterContactFrame
        self.getFamilyID = getFamilyID
        self.getSensorSurfaceDimensions = getSensorSurfaceDimensions
    }

    /// 设备族 ID；符号缺失或调用失败返回 nil。
    func familyID(of device: UnsafeMutableRawPointer) -> Int32? {
        guard let getFamilyID else { return nil }
        var family: Int32 = 0
        return getFamilyID(device, &family) == 0 ? family : nil
    }

    /// 传感器表面（宽, 高）；符号缺失、调用失败或尺寸无效返回 nil。
    func surfaceDimensions(of device: UnsafeMutableRawPointer) -> (width: Int32, height: Int32)? {
        guard let getSensorSurfaceDimensions else { return nil }
        var width: Int32 = 0
        var height: Int32 = 0
        guard getSensorSurfaceDimensions(device, &width, &height) == 0, width > 0, height > 0 else { return nil }
        return (width, height)
    }
}

// MARK: - 触控板手势监视器（公开入口，替代原 CGEventTap 方案）

@MainActor
public final class TrackpadTouchMonitor {

    public var onEvent: ((PinchGestureEvent) -> Void)?

    /// 触控板在位状态变化（启动失败 / 热插拔 / 睡眠唤醒后重启）时回调。
    /// AppDelegate 据此重跑入口保底：外接板被拔掉后手势入口可能消失，若此时没有别的
    /// 入口，必须立刻把菜单栏图标补回来，否则用户当场就失去所有唤醒方式（评审 S2）。
    public var onTrackpadPresenceChanged: (() -> Void)?

    nonisolated private static let logger = Logger(subsystem: "dev.yunliang.launchx", category: "TouchMonitor")

    /// 最近一次设备枚举是否找到并成功启动了可用触控板（主线程写、nonisolated 读）。
    nonisolated private static let connectedTrackpadRef = OSAllocatedUnfairLock<Bool>(initialState: false)

    /// 手势通道是否具备硬件条件：`pinchGestureEnabled == true` 只说明用户打开了开关，
    /// 不代表这台机器有触控板（桌面 Mac 外接板未连接时同样不可用）。
    ///
    /// 口径是「设备已枚举且 MTDeviceStart 成功」，不是「此刻手指落在板上」：
    /// 合盖接外屏这类场景仍可能被算作入口。作为入口保底它已经足够保守——
    /// 真正的风险（完全没有触控板）不会漏判；这里宁可少拦一次，也不要在正常笔记本上误拦。
    nonisolated public static var hasConnectedTrackpad: Bool {
        connectedTrackpadRef.withLock { $0 }
    }

    nonisolated private static func setConnectedTrackpad(_ present: Bool) {
        connectedTrackpadRef.withLock { $0 = present }
    }

    // Main-actor observer routing; MT callbacks only use the synchronized generation reference.
    private static weak var activeMonitor: TrackpadTouchMonitor?
    nonisolated private static let pipelineRef = OSAllocatedUnfairLock<TouchFramePipeline?>(initialState: nil)
    private var pipeline: TouchFramePipeline?
    private var generation: UInt64 = 0
    private var deliveredPinch = false
    private var suppressorTap: GestureSuppressionTap?
    private var pendingRestart: DispatchWorkItem?

    /// 空闲帧过滤决策（纯函数，供测试）：仅活跃会话、达到四指阈值或刚从四指离板时
    /// 转发到识别器；无会话时的 0～3 指帧（光标移动、双指滚动/缩放、三指切桌面）
    /// 直接跳过，省去 125Hz 的样本构造与识别开销。
    nonisolated static func shouldForwardMTFrame(
        touching: Int, lastTouching: Int, sessionActive: Bool = false
    ) -> Bool {
        sessionActive
            || touching >= PinchTouchThresholds.minContacts
            || lastTouching >= PinchTouchThresholds.minContacts
    }

    /// 当前已启动的设备引用（startDevice 填充、stopDevice 清空）。每个元素都
    /// 持有本对象自己的 +1 引用，stopDevice 注销回调、停止后释放。
    private var devices: [UnsafeMutableRawPointer] = []
    private var axChangeObserver: (any NSObjectProtocol)?
    /// 睡眠唤醒 / 会话切换观察者（O4）：MT 设备在系统睡眠、唤醒或切换用户后
    /// 经常不再回调，手势入口静默失灵只能重启 App 恢复；唤醒后延迟重启设备。
    private var wakeObservers: [any NSObjectProtocol] = []

    public private(set) var isEnabled: Bool = false
    /// 上一次对外发布的触控板在位状态（用于只在变化时回调）。
    private var observedTrackpadPresence = false

    // MARK: 实况追踪（LAUNCHX_TOUCH_TRACE=1 启用）

    nonisolated static let traceEnabled = ProcessInfo.processInfo.environment["LAUNCHX_TOUCH_TRACE"] == "1"
    // ASVS 14.2.4 / 16.4.2: opt-in, local-only trace; create a unique 0600 file atomically.
    nonisolated private static let traceFileHandle: FileHandle? = {
        var template = Array("/tmp/launchx-touch-trace.XXXXXX".utf8CString)
        let fd = mkstemp(&template)
        guard fd >= 0 else { return nil }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        let path = String(decoding: template.dropLast().map(UInt8.init(bitPattern:)), as: UTF8.self)
        try? FileHandle.standardError.write(contentsOf: Data("LaunchX touch trace: \(path)\n".utf8))
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }()
    nonisolated private static let traceLock = NSLock()

    nonisolated static func trace(_ line: @autoclosure () -> String) {
        guard traceEnabled else { return }
        let ts = String(format: "%.3f", Date().timeIntervalSince1970)
        let data = Data("ts=\(ts) \(line())\n".utf8)
        traceLock.withLock {
            guard let handle = traceFileHandle, let offset = try? handle.offset(), offset < 64 * 1024 * 1024 else { return }
            try? handle.write(contentsOf: data)
        }
    }

    public init() {}

    /// 更新开关并重启监听。
    public func setEnabled(_ enabled: Bool) {
        guard enabled != isEnabled else { return }
        isEnabled = enabled
        if enabled { restart() } else { stop() }
    }

    public func restart() {
        pendingRestart?.cancel()
        pendingRestart = nil
        // The native callback only carries an address. Keep old device objects
        // alive through enumeration so the allocator can't recycle them into this generation.
        let retiring = devices
        for device in retiring { _ = Unmanaged<AnyObject>.fromOpaque(device).retain() }
        defer { for device in retiring { Self.releaseDevice(device) } }
        stopListening()
        if isEnabled {
            Self.activeMonitor = self // 保留热插拔通知路由，即使当前没有设备启动成功。
            startDevice()
            startSuppressorTap()
            observePermissionChange()
            observeSystemWake()
            observeDeviceHotPlug()
        }
        // 设备集变化（热插拔 / 唤醒 / 启动失败）统一在这里对外发布一次；
        // startDevice/stopDevice 内部的中间态不触发回调，避免重启途中出现
        // 「入口瞬间消失又回来」的假告警。
        publishTrackpadPresenceIfChanged()
    }

    /// 对外发布触控板在位状态（只在变化时回调一次）。
    private func publishTrackpadPresenceIfChanged() {
        let present = Self.hasConnectedTrackpad
        guard present != observedTrackpadPresence else { return }
        observedTrackpadPresence = present
        onTrackpadPresenceChanged?()
    }

    public func stop() {
        isEnabled = false
        pendingRestart?.cancel()
        pendingRestart = nil
        removeWakeObservers()
        removeHotPlugWatch()
        stopListening()
        Self.activeMonitor = nil
        publishTrackpadPresenceIfChanged()
    }

    private func stopListening() {
        stopDevice()
        stopSuppressorTap()
        if let observer = axChangeObserver {
            DistributedNotificationCenter.default().removeObserver(observer)
            axChangeObserver = nil
        }
    }

    // MARK: 睡眠唤醒自愈（O4）

    /// 唤醒后设备未必立即就绪：延迟 1s 再重启。观察者常驻（restart 幂等注册），
    /// 仅 setEnabled(false) 时移除。
    private func observeSystemWake() {
        guard wakeObservers.isEmpty else { return }
        let nc = NSWorkspace.shared.notificationCenter  // 必须用 NSWorkspace 的通知中心
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
            wakeObservers.append(nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.scheduleRestart()
                }
            })
        }
    }

    private func removeWakeObservers() {
        let nc = NSWorkspace.shared.notificationCenter
        for observer in wakeObservers {
            nc.removeObserver(observer)
        }
        wakeObservers = []
    }

    // MARK: 设备热插拔（O10）

    /// 热插拔通知（IOKit 首配 / 终止）：外接 Magic Trackpad 插入、拔出（或系统
    /// 重新枚举设备）后防抖 1s 重启，重新走 MTDeviceCreateList 拿最新设备集。
    /// 服务类名 AppleMultitouchDevice 经本机 ioreg 确认（2026-11-22）。
    private var hotPlugWatch: (port: IONotificationPortRef, iterators: [io_iterator_t])?

    private func observeDeviceHotPlug() {
        guard hotPlugWatch == nil else { return }
        // 通知端口挂主 runloop：回调即主线程，可直接做防抖重启。
        guard let port = IONotificationPortCreate(kIOMainPortDefault) else {
            Self.logger.warning("IONotificationPortCreate 失败，热插拔监听不可用")
            return
        }
        if let source = IONotificationPortGetRunLoopSource(port)?.takeUnretainedValue() {
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .defaultMode)
        }
        var iterators: [io_iterator_t] = []
        for interest in [kIOFirstMatchNotification, kIOTerminatedNotification] {
            guard let matching = IOServiceMatching("AppleMultitouchDevice") else { continue }
            var iterator: io_iterator_t = 0
            let result = IOServiceAddMatchingNotification(
                port, interest, matching, Self.deviceSetChangedCallback, nil, &iterator
            )
            guard result == KERN_SUCCESS else {
                Self.logger.error("IOServiceAddMatchingNotification 失败 kr=\(result)")
                continue
            }
            // 初始 drain 才会武装通知：现存设备（内建板）在此次 drain 中静默跳过，
            // 之后插拔才触发回调。
            Self.drainDeviceIterator(iterator)
            iterators.append(iterator)
        }
        guard !iterators.isEmpty else {
            IONotificationPortDestroy(port)
            return
        }
        hotPlugWatch = (port, iterators)
    }

    private func removeHotPlugWatch() {
        guard let watch = hotPlugWatch else { return }
        for iterator in watch.iterators {
            IOObjectRelease(iterator)
        }
        if let source = IONotificationPortGetRunLoopSource(watch.port)?.takeUnretainedValue() {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .defaultMode)
        }
        IONotificationPortDestroy(watch.port)
        hotPlugWatch = nil
    }

    /// IOKit 通知回调类型（SDK 未导出 IOServiceNotificationCallback 别名，内联声明）。
    private typealias DeviceSetChangedCallbackC = @convention(c) (UnsafeMutableRawPointer?, io_iterator_t) -> Void

    /// IOKit 通知回调（主 runloop）：drain 本次通知的 service 引用（保持通知
    /// 武装）并防抖 1s 重启设备。
    nonisolated private static let deviceSetChangedCallback: DeviceSetChangedCallbackC = { _, iterator in
        MainActor.assumeIsolated {
            drainDeviceIterator(iterator)
            guard let monitor = TrackpadTouchMonitor.activeMonitor else { return }
            monitor.scheduleRestart()
        }
    }

    /// 取走并释放迭代器里的 service 引用（IOServiceAddMatchingNotification 的
    /// 武装要求；引用不释放会漏拿后续通知）。
    nonisolated private static func drainDeviceIterator(_ iterator: io_iterator_t) {
        while true {
            let service = IOIteratorNext(iterator)
            if service == 0 { break }
            IOObjectRelease(service)
        }
    }

    private func scheduleRestart() {
        guard isEnabled else { return }
        pendingRestart?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.isEnabled else { return }
            self.restart()
        }
        pendingRestart = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: work)
    }

    /// 是否已具备「辅助功能」权限（仅抑制系统双开需要，手势本体不需要）。
    nonisolated public static var hasPermission: Bool {
        AXIsProcessTrusted()
    }

    /// 手势开关打开时是否为有效唤起入口：原始触点通道无需任何权限，但需要**硬件在位**。
    /// 无触控板的机器（桌面 Mac / 外接板未连接）即使开关打开也不构成入口，
    /// 否则入口保底会误判，用户关掉菜单栏图标后就再也打不开面板（评审 S2）。
    nonisolated public static func isEntryAvailable(enabled: Bool) -> Bool {
        enabled && hasConnectedTrackpad
    }

    /// Magic Mouse 的设备族 ID（本机探针 2026-11-23：Magic Mouse 2 = 112；
    /// 113 为同族备用 ID）。鼠标表面同样是 MT 设备、会出现在 MTDeviceCreateList
    /// 里，握鼠标时手掌 + 手指很容易形成 ≥4 触点。
    nonisolated static let mouseFamilyIDs: Set<Int32> = [112, 113]

    /// 设备是否按触控板处理（纯函数，供测试）。排除两类信号任一命中的设备：
    /// - 族 ID 属于 Magic Mouse；
    /// - 传感器表面竖长（高 > 宽）：所有触控板都是横向表面（本机内建板
    ///   12480×7680），Magic Mouse 是竖向（5152×9056）——族 ID 表覆盖不到的
    ///   新款鼠标靠这一条兜底。
    /// 两项信息都拿不到时按触控板处理（宁可多收一台设备，也不误删触控板）。
    nonisolated static func isTrackpad(familyID: Int32?, surface: (width: Int32, height: Int32)?) -> Bool {
        if let familyID, mouseFamilyIDs.contains(familyID) { return false }
        if let surface, surface.height > surface.width { return false }
        return true
    }

    /// 释放本对象持有的设备 +1 引用（MTDevice 是 CF 类型）。
    private static func releaseDevice(_ device: UnsafeMutableRawPointer) {
        Unmanaged<AnyObject>.fromOpaque(device).release()
    }

    private func startDevice() {
        guard let bridge = MultitouchBridge.load(logger: Self.logger) else {
            Self.setConnectedTrackpad(false)
            return
        }
        // 多设备（O10）：MTDeviceCreateList 枚举全部 MT 设备（内建板 + 外接 Magic
        // Trackpad，也包括 Magic Mouse——按 isTrackpad 过滤掉），每设备独立
        // pipeline；符号缺失时退化为仅默认设备。
        // 所有权（本机探针 2026-11-23 实测）：CreateList / CreateDefault 每次调用
        // 都返回**新的**设备对象，遵循 CF Create 规则（数组与默认设备均为调用方
        // +1）。这里对保留下来的每台设备自己 retain 一次，数组随即释放；
        // stopDevice 注销回调、停止后 release，引用计数严格配平——重启（唤醒、
        // 热插拔）不再逐次累积设备对象。
        var candidates: [UnsafeMutableRawPointer] = []
        if let createList = bridge.createList {
            if let array = createList() {
                let cfArray = Unmanaged<CFArray>.fromOpaque(array).takeRetainedValue()
                for i in 0..<CFArrayGetCount(cfArray) {
                    guard let raw = CFArrayGetValueAtIndex(cfArray, i) else { continue }
                    let device = UnsafeMutableRawPointer(mutating: raw)
                    let family = bridge.familyID(of: device)
                    guard Self.isTrackpad(familyID: family, surface: bridge.surfaceDimensions(of: device)) else {
                        Self.logger.info("跳过非触控板 MT 设备（family=\(family ?? -1)）")
                        continue
                    }
                    _ = Unmanaged<AnyObject>.fromOpaque(raw).retain()
                    candidates.append(device)
                }
            }
            if candidates.isEmpty {
                Self.logger.info("未发现触控板（MTDeviceCreateList 过滤后为空），手势入口不可用")
                Self.setConnectedTrackpad(false)
                return
            }
        } else {
            guard bridge.isAvailable() else {
                Self.logger.warning("本机无内置触控板（MTDeviceIsAvailable=false），手势入口不可用")
                Self.setConnectedTrackpad(false)
                return
            }
            guard let device = bridge.createDefault() else {
                Self.logger.warning("MTDeviceCreateDefault 失败，手势入口不可用")
                Self.setConnectedTrackpad(false)
                return
            }
            guard Self.isTrackpad(familyID: bridge.familyID(of: device), surface: bridge.surfaceDimensions(of: device)) else {
                Self.releaseDevice(device)
                Self.setConnectedTrackpad(false)
                return
            }
            candidates = [device]  // Create 规则：已是本对象的 +1
        }

        generation &+= 1
        let newPipeline = TouchFramePipeline(generation: generation, onReady: { [weak self] pipeline in
            DispatchQueue.main.async { self?.deliver(from: pipeline) }
        })
        let callback = unsafeBitCast(Self.contactFrameCallback, to: UnsafeMutableRawPointer.self)
        let calibration = PinchCalibration(rawValue: ProcessInfo.processInfo.environment["LAUNCHX_PINCH_CALIBRATION"] ?? "") ?? .baseline
        var started: [UnsafeMutableRawPointer] = []
        for (index, device) in candidates.enumerated() {
            // 设备对象每次都是新建的，无需去重：每次注册一次、停止时注销一次。
            bridge.registerContactFrame(device, callback)
            let status = bridge.start(device, 0)
            if status == 0 {
                started.append(device)
                newPipeline.register(Int(bitPattern: device), number: index + 1,
                                     surface: bridge.surfaceDimensions(of: device), calibration: calibration,
                                     useMTVelocity: PinchTouchRecognizer.mtVelocityExperiment)
            } else {
                Self.logger.error("MTDeviceStart 失败 status=\(status)")
                bridge.unregisterContactFrame?(device, callback)
                if bridge.isRunning(device) { _ = bridge.stop(device) }
                Self.releaseDevice(device)
            }
        }
        guard !started.isEmpty else {
            newPipeline.shutdown()
            stopDevice()
            return
        }
        self.devices = started
        // 所有已启动设备注册完成后再对外发布 pipelineRef，避免首帧回调早于 register 被丢弃。
        pipeline = newPipeline
        Self.pipelineRef.withLock { $0 = newPipeline }
        // 至少一台触控板真的跑起来了，手势才具备成为入口的硬件条件。
        Self.setConnectedTrackpad(true)
        Self.logger.info("原始触点识别器已启动（\(started.count) 台触控板，CreateList/CreateDefault）")
        Self.trace("DEVICE-STARTED n=\(started.count)")
    }

    private func stopDevice() {
        // Detach before native stop. Any callback already holding this generation
        // either finishes under its lock or sees it closed, before touching suppression.
        Self.pipelineRef.withLock { $0 = nil }
        pipeline?.shutdown()
        pipeline = nil
        if !devices.isEmpty, let bridge = MultitouchBridge.load(logger: Self.logger) {
            let callback = unsafeBitCast(Self.contactFrameCallback, to: UnsafeMutableRawPointer.self)
            for device in devices {
                bridge.unregisterContactFrame?(device, callback)
                if bridge.isRunning(device) { _ = bridge.stop(device) }
                Self.releaseDevice(device)
            }
        }
        devices = []
        Self.setConnectedTrackpad(false)
        if deliveredPinch {
            deliveredPinch = false
            onEvent?(PinchGestureEvent(phase: .cancelled, signedProgress: 0))
        }
    }

    private func deliver(from source: TouchFramePipeline) {
        guard pipeline === source else { return }
        for event in source.drain() {
            guard pipeline === source else { return }
            switch event.phase {
            case .began: deliveredPinch = true
            case .ended, .cancelled: deliveredPinch = false
            case .changed: break
            }
            onEvent?(event)
        }
    }

    nonisolated private static let contactFrameCallback: @convention(c) (UnsafeMutableRawPointer?, UnsafeRawPointer?, Int32, Double, Int32) -> Void = { device, touches, count, timestamp, frame in
        guard let device, let pipeline = pipelineRef.withLock({ $0 }) else { return }
        pipeline.receive(Int(bitPattern: device), touches: touches, count: count, timestamp: timestamp, frame: frame)
    }

    // MARK: 系统侧双开抑制 tap（可选：需辅助功能权限）

    private func startSuppressorTap() {
        guard Self.hasPermission, let pipeline, suppressorTap == nil else { return }
        let worker = GestureSuppressionTap { pipeline.suppressor.isActive() }
        suppressorTap = worker
        worker.start()
    }

    private func stopSuppressorTap() {
        suppressorTap?.stop()
        suppressorTap = nil
    }

    // MARK: 辅助功能授权变化（授权后重建抑制 tap）

    private func observePermissionChange() {
        guard axChangeObserver == nil else { return }
        axChangeObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.accessibility.api"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isEnabled else { return }
                self.stopSuppressorTap()
                self.startSuppressorTap()
            }
        }
    }
}
