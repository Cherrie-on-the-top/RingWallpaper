// VideoWallpaper：把一段灰度循环视频放到桌面图标下方，实时随机上色。
// 编译：见 build.sh。测试模式：VideoWallpaper --fast（几秒换一次配色）。
import AppKit
import AVFoundation
import CoreVideo
import ImageIO
import Metal
import QuartzCore
import simd

// MARK: - 可调参数

let fastMode = CommandLine.arguments.contains("--fast")
/// 每组配色停留多久（秒），在区间内随机。
let holdRange: ClosedRange<Double> = fastMode ? 6...12 : 3 * 60...10 * 60
/// 换色过渡多久（秒），在区间内随机。
let fadeRange: ClosedRange<Double> = fastMode ? 3...5 : 30...90
/// 停留期间色相也在慢慢游走（三色一起偏，最多 ±hueWander 度），画面不会长时间定在一个颜色上。
let hueWander = 15.0

// MARK: - 颜色（OKLCH：感知均匀，便于控制“好看”的范围）

struct LCH { var l: Double; var c: Double; var h: Double }  // h 为角度

/// OKLCH -> 线性 Display P3（不裁剪）。
/// 用 P3 而不是 sRGB：本机屏幕是 P3 广色域，同样明度下能显示的彩度大得多，配色更浓。
@inline(__always) func linearRGB(_ l: Double, _ c: Double, _ h: Double) -> SIMD3<Double> {
    let hr = h * .pi / 180
    let a = c * cos(hr), b = c * sin(hr)
    let l_ = l + 0.3963377774 * a + 0.2158037573 * b
    let m_ = l - 0.1055613458 * a - 0.0638541728 * b
    let s_ = l - 0.0894841775 * a - 1.2914855480 * b
    let L = l_ * l_ * l_, M = m_ * m_ * m_, S = s_ * s_ * s_
    let r = 4.0767416621 * L - 3.3077115913 * M + 0.2309699292 * S   // 线性 sRGB
    let g = -1.2684380046 * L + 2.6097574011 * M - 0.3413193965 * S
    let bl = -0.0041960863 * L - 0.7034186147 * M + 1.7076147010 * S
    return SIMD3(0.8224621 * r + 0.1775380 * g,                     // 线性 sRGB -> 线性 P3
                 0.0331941 * r + 0.9668058 * g,
                 0.0170827 * r + 0.0723974 * g + 0.9105199 * bl)
}

/// 这个明度和色相下，P3 能显示的最大彩度（二分）。
func maxChroma(_ l: Double, _ h: Double) -> Double {
    var lo = 0.0, hi = 0.4
    for _ in 0..<14 {
        let mid = (lo + hi) / 2, v = linearRGB(l, mid, h)
        if v.min() < -0.0005 || v.max() > 1.0005 { hi = mid } else { lo = mid }
    }
    return lo
}

/// 明度下限：彩度放不下时，最多把明度降到这里来换彩度。设成 0.86 就退回“只降彩度”的旧做法。
let minTintL = 0.64

/// 把想要的颜色变成屏幕（P3）显示得出的颜色。
/// 旧做法只降彩度：红、蓝、紫在高明度下只剩很淡的粉彩，乘上暗部亮度后发灰发棕。
/// 现在先降明度（朝色域最鲜艳处走，不低于 minTintL）保住彩度，还放不下才降彩度。结果对输入连续。
func displayable(_ p: LCH) -> LCH {
    if maxChroma(p.l, p.h) >= p.c { return p }
    var q = p
    // 在 [下限, 原明度] 里找彩度上限最大的明度（上限随明度先升后降，三分搜索）
    var lo = min(minTintL, p.l), hi = p.l
    for _ in 0..<12 {
        let m1 = lo + (hi - lo) / 3, m2 = hi - (hi - lo) / 3
        if maxChroma(m1, p.h) < maxChroma(m2, p.h) { lo = m1 } else { hi = m2 }
    }
    let best = (lo + hi) / 2
    if maxChroma(best, p.h) < p.c { q.l = best; q.c = maxChroma(best, p.h); return q }
    // 放得下：取放得下的最高明度
    lo = best; hi = p.l
    for _ in 0..<12 {
        let mid = (lo + hi) / 2
        if maxChroma(mid, p.h) >= p.c { lo = mid } else { hi = mid }
    }
    q.l = lo
    return q
}

/// 返回 P3 编码值（0..1，传递曲线和 sRGB 相同）。
func rgb(_ p: LCH) -> SIMD4<Float> {
    let q = displayable(p)
    let v = simd_clamp(linearRGB(q.l, q.c, q.h), SIMD3(repeating: 0), SIMD3(repeating: 1))
    func enc(_ x: Double) -> Float { Float(x <= 0.0031308 ? 12.92 * x : 1.055 * pow(x, 1 / 2.4) - 0.055) }
    return SIMD4(enc(v.x), enc(v.y), enc(v.z), 0)
}

func wrap(_ h: Double) -> Double { var x = h.truncatingRemainder(dividingBy: 360); if x < 0 { x += 360 }; return x }
func hueDist(_ a: Double, _ b: Double) -> Double { let d = abs(wrap(a) - wrap(b)); return min(d, 360 - d) }

/// 橙、黄、黄绿一带：乘上暗部亮度后会变成棕色或橄榄色，整段不用。
let muddyHues: ClosedRange<Double> = 55...125

/// 生成一组 3 色配色：[底色A, 底色B, 漂移色块]。
/// 三色都是邻近色（依次相隔 25–50°）：在 RGB 里混合也不会发灰发棕。
/// 色块随机取三色中的任意一个位置，避免总是同一种排布。
/// 同时返回这组配色的中心色相（三色的平均），供下一次“和最近几组拉开距离”用。
/// 拉开距离要比中心，不能比起点：起点相隔 60° 的两组，如果一组顺时针、一组逆时针展开，
/// 三个颜色可以几乎完全重合（实测旧做法每 7 次换色就有 1 次看起来没换）。
func randomPalette(avoiding recent: [Double]) -> (colors: [LCH], centre: Double) {
    for attempt in 0..<500 {
        let base = Double.random(in: 0..<360)
        let sign: Double = Bool.random() ? 1 : -1
        let d1 = Double.random(in: 25...50) * sign, d2 = Double.random(in: 25...50) * sign
        let centre = wrap(base + (2 * d1 + d2) / 3)
        // 和上一组的中心色相至少差 60°，和上上组至少差 30°。
        // 两组都要求 60° 会让色相在可用范围的几个区域间轮流跳，某些颜色（蓝、紫红）几乎不出现，反而有规律。
        if let last = recent.last, hueDist(last, centre) < 60 { continue }
        if attempt < 400, recent.count > 1, hueDist(recent[recent.count - 2], centre) < 30 { continue }
        var hues = [base, base + d1, base + d1 + d2].map(wrap)
        // 离浑浊带至少 hueWander 度：停留期间色相游走也进不了浑浊带。
        if hues.contains(where: { hueDist($0, (muddyHues.lowerBound + muddyHues.upperBound) / 2) < (muddyHues.upperBound - muddyHues.lowerBound) / 2 + hueWander }) { continue }
        hues.swapAt(2, Int.random(in: 0...2))
        return (hues.map { LCH(l: Double.random(in: 0.70...0.84), c: Double.random(in: 0.20...0.28), h: $0) }, centre)
    }
    return ([LCH(l: 0.8, c: 0.15, h: 165), LCH(l: 0.78, c: 0.15, h: 200), LCH(l: 0.75, c: 0.16, h: 280)], 215)
}

/// 配色之间的过渡。色相不走最短弧，而是走“不经过浑浊带”的那一侧：
/// 把色相环在浑浊带处剪开、拉直成一条线段，在线段上线性插值。
/// 这样过渡途中不会出现棕色、橄榄色，三个颜色之间的色相差也不会超过起止两组里较大的那个（始终是邻近色）。
func lerpLCH(_ a: LCH, _ b: LCH, _ t: Double) -> LCH {
    let cut = muddyHues.upperBound
    let ua = wrap(a.h - cut), ub = wrap(b.h - cut)
    return LCH(l: a.l + (b.l - a.l) * t, c: a.c + (b.c - a.c) * t, h: wrap(cut + ua + (ub - ua) * t))
}

// MARK: - 配色状态（主线程推进，渲染线程读取）

final class ColorState {
    private let lock = NSLock()
    private var from: [LCH]
    private var to: [LCH]
    private var fadeStart = Date.distantPast
    private var fadeDuration = 1.0
    private var holdUntil = Date()
    private var recentHues: [Double] = []
    // 色块位置的漂移：互不成比例的随机周期，看不出重复。
    let periods = (0..<5).map { _ in Double.random(in: fastMode ? 20...60 : 240...1100) }
    let phases = (0..<5).map { _ in Double.random(in: 0..<(2 * .pi)) }
    let baseAngle = Double.random(in: 0..<(2 * .pi))
    // 色相游走：两个互不成比例的慢周期叠加，三色一起偏。
    let wanderPeriods = (0..<2).map { _ in Double.random(in: fastMode ? 15...40 : 70...200) }
    let wanderPhases = (0..<2).map { _ in Double.random(in: 0..<(2 * .pi)) }

    init() {
        let (p, centre) = randomPalette(avoiding: [])
        from = p; to = p
        recentHues = [centre]
        holdUntil = Date().addingTimeInterval(Double.random(in: holdRange))
        log("初始配色", p)
    }

    func tick(force: Bool = false) {
        lock.lock(); defer { lock.unlock() }
        let now = Date()
        guard force || now >= holdUntil else { return }
        from = current(at: now)
        let next = randomPalette(avoiding: recentHues)
        to = next.colors
        recentHues = Array((recentHues + [next.centre]).suffix(2))
        fadeStart = now
        fadeDuration = Double.random(in: fadeRange)
        holdUntil = now.addingTimeInterval(fadeDuration + Double.random(in: holdRange))
        log(String(format: "换色（过渡 %.0f 秒，下次约 %.0f 分钟后）", fadeDuration, holdUntil.timeIntervalSince(now) / 60), to)
    }

    private func current(at now: Date) -> [LCH] {
        let x = min(max(now.timeIntervalSince(fadeStart) / fadeDuration, 0), 1)
        let t = x * x * (3 - 2 * x)  // smoothstep
        return zip(from, to).map { lerpLCH($0, $1, t) }
    }

    func snapshot() -> [LCH] { lock.lock(); defer { lock.unlock() }; return current(at: Date()) }

    /// 色相游走量（度）。
    private func wander(_ now: Date) -> Double {
        let t = now.timeIntervalSince1970
        return hueWander * (0.6 * sin(2 * .pi * t / wanderPeriods[0] + wanderPhases[0])
                            + 0.4 * sin(2 * .pi * t / wanderPeriods[1] + wanderPhases[1]))
    }

    /// 当前三色的屏幕颜色值。颜色一直在缓慢游走，但 1/20 秒内的变化远小于 1 级色阶，
    /// 所以最多每 50 毫秒重算一次（每次算要做几百次色域判断）。
    func rgbNow() -> (SIMD4<Float>, SIMD4<Float>, SIMD4<Float>) {
        lock.lock(); defer { lock.unlock() }
        let now = Date()
        if let c = cached, now.timeIntervalSince(cachedAt) < 0.05 { return c }
        let w = wander(now)
        let p = current(at: now).map { LCH(l: $0.l, c: $0.c, h: wrap($0.h + w)) }
        let c = (rgb(p[0]), rgb(p[1]), rgb(p[2]))
        cached = c; cachedAt = now
        return c
    }
    private var cached: (SIMD4<Float>, SIMD4<Float>, SIMD4<Float>)?
    private var cachedAt = Date.distantPast

    private func log(_ msg: String, _ p: [LCH]) {
        let desc = p.map(displayable).map { String(format: "L%.2f C%.2f H%.0f", $0.l, $0.c, $0.h) }.joined(separator: " | ")
        print("[\(Date())] \(msg)：\(desc)"); fflush(stdout)
    }
}

let colors = ColorState()

/// 色场参数（视频像素坐标，原点在左下）：底层双色线性渐变 + 一个漂移的径向色块。
struct Field { var p0, p1, blob: SIMD2<Float>; var radius: Float; var c0, c1, c2: SIMD4<Float> }

func colorField(width w: Double, height h: Double) -> Field {
    let (c0, c1, c2) = colors.rgbNow()
    let t = Date().timeIntervalSince1970
    func wave(_ i: Int) -> Double { sin(2 * .pi * t / colors.periods[i] + colors.phases[i]) }
    let cx = w / 2, cy = h / 2
    let angle = colors.baseAngle + 0.9 * wave(0)
    let r = 0.6 * w
    return Field(
        p0: SIMD2(Float(cx - cos(angle) * r), Float(cy - sin(angle) * r)),
        p1: SIMD2(Float(cx + cos(angle) * r), Float(cy + sin(angle) * r)),
        blob: SIMD2(Float(cx + 0.32 * w * wave(1)), Float(cy + 0.32 * h * wave(2))),
        radius: Float(w * (0.55 + 0.15 * wave(3))),
        c0: c0, c1: c1, c2: c2)
}

// MARK: - 镜头（固定 / 呼吸 / 漂移）

/// 视频比屏幕画面多留了一圈余量（tools/render.sh 渲染成 3264x1920，屏幕显示中间 2880x1864 的“主画面”）。
/// 固定和呼吸只看主画面；漂移在余量里横移和微转。旧的 2880x1864 视频没有余量，漂移时会自动多放大一些来补。
let videoCore = CGSize(width: 2880, height: 1864)

/// 三种镜头，效果刻意拉开，一眼能分清。切换时各模式的权重用 2 秒平滑过渡，画面不会跳。
/// - 固定：完全不动。视频 1:1 像素显示，亮度恒定，最清晰。
/// - 呼吸：原地一吸一呼。画面放大约 3% 再缩回，同时整体变亮约 12% 再回落。
///   每口气 10–14 秒随机（低于 0.1 Hz），吸短呼长，深浅随机。没有任何平移，避免晕动。
/// - 漂移：镜头像在缓缓平移扫过画面。左右横移约 ±180 像素，同时微转约 ±1.5°，
///   两个横移周期和一个旋转周期都在 40–80 秒间随机、互不成比例。不缩放、不变亮。
enum CameraMode: String, CaseIterable { case fixed, breath, drift }

/// 一帧的镜头状态：视频坐标（y 向上）里，画面中心对着哪一点、放大多少、转多少，以及亮度增益。
struct CameraPose { var centre: CGPoint; var zoom: Double; var angle: Double; var gain: Double; var still: Bool }

final class Camera {
    private let lock = NSLock()
    private(set) var mode: CameraMode
    private var from: [CameraMode: Double] = [:], target: [CameraMode: Double] = [:]
    private var switchStart = Date.distantPast, switchSeconds = 2.0
    /// 镜头自己的时钟（秒）：只在画面走动时前进。暂停、低电量、屏幕睡眠之后恢复，呼吸和漂移从停下的地方接着走，不会跳。
    private var clock = Double.random(in: 0..<1000), lastNow: Date?
    // 呼吸：当前这一口气（按镜头时钟）
    private var breathStart = 0.0, breathLen = 12.0, inhaleFrac = 0.4, depth = 1.0
    // 漂移：两个横移周期 + 一个旋转周期，互不成比例
    let periods = (0..<3).map { _ in Double.random(in: 40...80) }
    let phases = (0..<3).map { _ in Double.random(in: 0..<(2 * .pi)) }
    static let breathZoom = 0.03, breathGain = 0.12
    static let driftPan = 180.0, driftAngle = 1.5 * .pi / 180

    init() {
        mode = CameraMode(rawValue: UserDefaults.standard.string(forKey: "cameraMode") ?? "") ?? .breath
        for m in CameraMode.allCases { target[m] = m == mode ? 1 : 0 }
        from = target
    }

    func set(_ m: CameraMode) {
        lock.lock(); defer { lock.unlock() }
        let now = Date()
        for k in CameraMode.allCases { from[k] = weight(k, now) }
        for k in CameraMode.allCases { target[k] = k == m ? 1 : 0 }
        switchStart = now
        // 进出漂移时画面可能要横移近 180 像素，给 5 秒；其余切换 2 秒。
        switchSeconds = (m == .drift || mode == .drift) ? 5 : 2
        mode = m
        UserDefaults.standard.set(m.rawValue, forKey: "cameraMode")
    }

    private func weight(_ m: CameraMode, _ now: Date) -> Double {
        let x = min(max(now.timeIntervalSince(switchStart) / switchSeconds, 0), 1)
        let t = x * x * (3 - 2 * x)
        return from[m]! + (target[m]! - from[m]!) * t
    }

    /// 呼吸曲线 0..1：吸气段用余弦上升，呼气段用余弦回落，两端导数为 0，衔接平滑。
    private func breath() -> Double {
        if let pinBreath { return pinBreath }  // 调试用
        var x = (clock - breathStart) / breathLen
        if x >= 1 {
            breathStart = clock
            breathLen = Double.random(in: 10...14)
            inhaleFrac = Double.random(in: 0.36...0.45)
            depth = Double.random(in: 0.7...1.15)
            x = 0
        }
        let b = x < inhaleFrac
            ? 0.5 - 0.5 * cos(.pi * x / inhaleFrac)
            : 0.5 + 0.5 * cos(.pi * (x - inhaleFrac) / (1 - inhaleFrac))
        return b * depth
    }

    /// video：视频尺寸；view：屏幕画面在视频像素里的大小（不缩放时）。
    func pose(video: CGSize, view: CGSize) -> CameraPose {
        lock.lock(); defer { lock.unlock() }
        let now = Date()
        // 两次调用间隔超过 0.1 秒（停过）就只算 0.1 秒；多块屏幕同一帧各调一次，间隔约为 0，不会多走。
        if let last = lastNow { clock += min(max(now.timeIntervalSince(last), 0), 0.1) }
        lastNow = now
        let wB = weight(.breath, now), wD = weight(.drift, now)
        let b = breath()
        let gain = 1 + wB * Camera.breathGain * b
        let mid = CGPoint(x: video.width / 2, y: video.height / 2)
        if wB < 0.0005 && wD < 0.0005 { return CameraPose(centre: mid, zoom: 1, angle: 0, gain: 1, still: true) }

        func wave(_ i: Int) -> Double { sin(2 * .pi * clock / periods[i] + phases[i]) }
        // 呼吸绕光环附近缩放：缩放中心偏右上（光环在画面右上部），放大时光环基本不挪位置。
        // 换算成“画面中心对着哪一点”：以 a 为中心放大 z 倍，画面中心对着 a + (mid - a) / z。
        var zoom = 1 + wB * Camera.breathZoom * b
        let a = CGPoint(x: mid.x + view.width * 0.12, y: mid.y + view.height * 0.10)
        var c = CGPoint(x: a.x + (mid.x - a.x) / zoom, y: a.y + (mid.y - a.y) / zoom)
        // 漂移：横移 + 微转
        let pan = wD * Camera.driftPan * (0.65 * wave(0) + 0.35 * wave(1))
        let angle = wD * Camera.driftAngle * wave(2)
        c.x += pan
        // 漂到最远、转到最大时四角也要落在视频里。余量不够（转动时四角向外扫；旧视频没有余量）就整体放大一点。
        // 倍数按“最远、最斜”的位置算，漂移途中固定不变；按当前位置算的话，画面会跟着横移一胀一缩。
        let cm = cos(wD * Camera.driftAngle), sm = sin(wD * Camera.driftAngle)
        zoom *= max(1, (view.width / 2 * cm + view.height / 2 * sm) / max(mid.x - wD * Camera.driftPan, 1),
                    (view.width / 2 * sm + view.height / 2 * cm) / mid.y)
        // 兜底：先把中心限制在视频内，再按当前位置核对一遍（正常情况下 need 不会超过上面的倍数）。
        c.x = min(max(c.x, 1), video.width - 1); c.y = min(max(c.y, 1), video.height - 1)
        let cs = abs(cos(angle)), sn = abs(sin(angle))
        let hw = (view.width / 2 * cs + view.height / 2 * sn), hh = (view.width / 2 * sn + view.height / 2 * cs)
        let need = max(hw / min(c.x, video.width - c.x), hh / min(c.y, video.height - c.y))
        zoom = max(zoom, need)
        return CameraPose(centre: c, zoom: zoom, angle: angle, gain: gain, still: false)
    }
}

let camera = Camera()

// MARK: - 解码：自己按顺序解码并循环，每次屏幕刷新正好推进一帧

/// 调试用环境变量（平时都不设）：
///   VW_STATS=1          每 4 秒打印一行帧节拍统计
///   VW_PIN_BREATH=0..1  把呼吸曲线钉在某个值（截图比较清晰度）
///   VW_FPS=30           强制渲染帧率（测试用）
///   VW_LOWPOWER=1       当作低电量模式（测试“停在静态帧”）
///   VW_RECORD=out.mp4   录演示：把壁纸逐帧输出（和屏幕上同一份 shader 结果）写成视频，录完退出。
///   VW_RECORD_SECONDS=15  录多久（默认 15 秒；先空跑 2 秒再开始录）
let env = ProcessInfo.processInfo.environment
let pinBreath = env["VW_PIN_BREATH"].flatMap(Double.init)

/// 共享的帧源：所有屏幕用同一份解码结果。只要 10-bit 亮度平面，零拷贝映射成 Metal 纹理。
///
/// 不用 AVPlayer：AVPlayer 按自己的时钟走，和屏幕刷新之间会有相位滑动（偶尔丢帧或重复帧），
/// AVPlayerLooper 换圈时还会丢掉第 0 帧。这里用 AVAssetReader 在后台线程顺序解码到一个小队列，
/// 读到结尾就原地倒回开头；显示端每次刷新取下一帧。帧与刷新一一对应，循环处不丢不重。
/// 队列满了解码线程就睡着，所以壁纸不可见（不再取帧）时解码自动停下。
final class FrameSource {
    private let asset: AVURLAsset
    private let cond = NSCondition()
    private var ring: [(pb: CVPixelBuffer, index: Int)] = []
    private let capacity = 4
    private var fps = 60.0
    /// 当前显示的帧，和它的序号（每换一帧加一）。只在主线程读写。
    private(set) var latest: CVPixelBuffer?
    private(set) var serial = 0
    private var latestIndex = 0
    private var lastTarget: CFTimeInterval = 0
    private var acc = 0.5
    // 统计（VW_STATS）
    private let statsOn = env["VW_STATS"] != nil
    private var stTicks = 0, stNew = 0, stStarved = 0, stSkipped = 0, stT0 = CACurrentMediaTime()
    private var stLoops = 0, stMaxDecodeMs = 0.0, stOutOfOrder = 0  // 解码线程写，cond 保护

    init(url: URL) {
        asset = AVURLAsset(url: url)
        let t = Thread { [unowned self] in self.decodeLoop() }
        t.name = "decode"
        t.qualityOfService = .userInteractive
        t.start()
    }

    private func makeReader() -> (AVAssetReader, AVAssetReaderTrackOutput, CMTimeRange)? {
        // 轨道信息只有异步接口；这里在解码线程上，等它一下即可。
        final class Box: @unchecked Sendable { var v: (AVAssetTrack, Float, CMTimeRange)? }
        let box = Box(), sem = DispatchSemaphore(value: 0), asset = self.asset
        Task.detached {
            if let t = try? await asset.loadTracks(withMediaType: .video).first,
               let (rate, range) = try? await t.load(.nominalFrameRate, .timeRange) { box.v = (t, rate, range) }
            sem.signal()
        }
        sem.wait()
        guard let (track, rate, range) = box.v, let reader = try? AVAssetReader(asset: asset) else { return nil }
        let out = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ])
        out.alwaysCopiesSampleData = false
        out.supportsRandomAccess = true  // 允许读完后倒回开头重读，不必重建解码器
        guard reader.canAdd(out) else { return nil }
        reader.add(out)
        guard reader.startReading() else { return nil }
        if rate > 1 { cond.lock(); fps = Double(rate); cond.unlock() }
        return (reader, out, range)
    }

    private func decodeLoop() {
        var reader: AVAssetReader?, output: AVAssetReaderTrackOutput?, range = CMTimeRange.zero
        var index = 0, complained = false
        while true {
            autoreleasepool {
                if reader == nil {
                    guard let r = makeReader() else {
                        if !complained { print("无法解码视频，稍后重试"); fflush(stdout); complained = true }
                        Thread.sleep(forTimeInterval: 2)
                        return
                    }
                    (reader, output, range) = r
                    index = 0
                }
                let t0 = CACurrentMediaTime()
                guard let sb = output!.copyNextSampleBuffer() else {
                    if reader!.status == .reading, index > 0 {  // 正常读完：倒回开头
                        output!.reset(forReadingTimeRanges: [NSValue(timeRange: range)])
                        index = 0
                        cond.lock(); stLoops += 1; cond.unlock()
                    } else {  // 出错（例如睡眠唤醒后解码会话失效），或文件里一帧都读不出：隔一会儿重建
                        if !complained { print("解码中断，重建：\(String(describing: reader!.error))"); fflush(stdout); complained = true }
                        reader!.cancelReading()
                        reader = nil
                        Thread.sleep(forTimeInterval: 2)
                    }
                    return
                }
                guard let pb = CMSampleBufferGetImageBuffer(sb) else { return }
                let ms = (CACurrentMediaTime() - t0) * 1000
                complained = false
                cond.lock()
                if ms > stMaxDecodeMs { stMaxDecodeMs = ms }
                // 核对解码器交出的帧是按显示顺序来的：第 index 帧的时间戳应当正好是 index / fps。
                if statsOn, Int((CMSampleBufferGetPresentationTimeStamp(sb).seconds * fps).rounded()) != index { stOutOfOrder += 1 }
                while ring.count >= capacity { cond.wait() }
                ring.append((pb, index))
                cond.unlock()
                index += 1
            }
        }
    }

    /// 显示端每次刷新调用一次（多块屏幕时每块屏幕各调一次）。按目标显示时刻决定推进几帧。
    func tick(target: CFTimeInterval) {
        cond.lock()
        let dt = target - lastTarget
        lastTarget = target
        var n: Int
        if dt < -0.001 || dt > 0.25 {  // 刚开始或暂停之后
            n = 1; acc = 0.5
        } else {
            let f = max(dt, 0) * fps
            if f >= 0.9, abs(f - f.rounded()) < 0.1 {
                n = Int(f.rounded())  // 刷新间隔是帧间隔的整数倍（60Hz 屏：正好 1）：锁定，不累计误差
            } else {
                acc += f; n = Int(acc); acc -= Double(n)  // 其他刷新率（如 120Hz、两块屏幕交错）：相位累加
            }
        }
        // 隔帧显示（30fps）时落在偶数帧上：偶数帧是原片真实帧，奇数帧是插值帧。
        if n > 0, n % 2 == 0, (latestIndex + n) % 2 == 1 { n -= 1 }
        n = min(n, capacity)
        var got = 0
        while got < n, !ring.isEmpty {
            let e = ring.removeFirst()
            latest = e.pb; latestIndex = e.index; got += 1
        }
        if got > 0 { cond.signal() }
        let loops = stLoops, maxMs = stMaxDecodeMs, outOfOrder = stOutOfOrder
        cond.unlock()
        if got > 0 { serial += 1 }
        guard statsOn else { return }
        stTicks += 1; stNew += got > 0 ? 1 : 0; stSkipped += max(got - 1, 0); stStarved += (n > 0 && got == 0) ? 1 : 0
        let now = CACurrentMediaTime()
        if now - stT0 >= 4 {
            print(String(format: "STATS %.1fs：刷新 %d 新帧 %d 跳过 %d 队列空 %d 乱序 %d｜累计循环 %d 最慢解码 %.1fms",
                         now - stT0, stTicks, stNew, stSkipped, stStarved, outOfOrder, loops, maxMs))
            fflush(stdout)
            stTicks = 0; stNew = 0; stSkipped = 0; stStarved = 0; stT0 = now
            cond.lock(); stMaxDecodeMs = 0; stOutOfOrder = 0; cond.unlock()
        }
    }
}

// MARK: - 渲染：一个全屏 shader 完成上色、镜头变换和亮度增益

let shaderSource = """
#include <metal_stdlib>
using namespace metal;
struct U {
    float4 uvToOut;  // 输出 uv(0..1, y 向上) -> 视频像素：xy 缩放，zw 偏移
    float4 camA;     // 镜头逆变换 a b c d：视频输出坐标 -> 源视频坐标
    float4 camT;     // tx ty 视频宽 视频高
    float4 grad;     // 线性渐变 p0.xy p1.xy
    float4 blob;     // 色块中心 xy，半径，亮度增益
    float4 c0, c1, c2;
    float4 flags;    // x>0.5：重采样（画面不是 1:1 像素时用双三次，保住清晰度）
};
struct V { float4 pos [[position]]; float2 uv; };
vertex V vmain(uint vid [[vertex_id]]) {
    float2 p = float2((vid << 1) & 2, vid & 2) * 2.0 - 1.0;  // 覆盖全屏的大三角形
    V o; o.pos = float4(p, 0, 1); o.uv = p * 0.5 + 0.5; return o;
}
// Catmull-Rom 双三次，借助双线性采样把 16 次取样并成 9 次。p 是纹理像素坐标。
// 采样都写明 level(0)：否则编译器为了算 mip 层级会把分支摊平，黑像素也照样采 9 次。
static float cubic(texture2d<float> t, sampler s, float2 p, float2 size) {
    float2 p1 = floor(p - 0.5) + 0.5;
    float2 f = p - p1;
    float2 w0 = f * (-0.5 + f * (1.0 - 0.5 * f));
    float2 w1 = 1.0 + f * f * (-2.5 + 1.5 * f);
    float2 w2 = f * (0.5 + f * (2.0 - 1.5 * f));
    float2 w3 = f * f * (-0.5 + 0.5 * f);
    float2 w12 = w1 + w2;
    float2 a = (p1 - 1.0) / size, b = (p1 + w2 / w12) / size, c = (p1 + 2.0) / size;
    return t.sample(s, float2(a.x, a.y), level(0)).r * w0.x * w0.y + t.sample(s, float2(b.x, a.y), level(0)).r * w12.x * w0.y + t.sample(s, float2(c.x, a.y), level(0)).r * w3.x * w0.y
         + t.sample(s, float2(a.x, b.y), level(0)).r * w0.x * w12.y + t.sample(s, float2(b.x, b.y), level(0)).r * w12.x * w12.y + t.sample(s, float2(c.x, b.y), level(0)).r * w3.x * w12.y
         + t.sample(s, float2(a.x, c.y), level(0)).r * w0.x * w3.y + t.sample(s, float2(b.x, c.y), level(0)).r * w12.x * w3.y + t.sample(s, float2(c.x, c.y), level(0)).r * w3.x * w3.y;
}
fragment float4 fmain(V in [[stage_in]], texture2d<float> luma [[texture(0)]], constant U& u [[buffer(0)]]) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    float2 pout = in.uv * u.uvToOut.xy + u.uvToOut.zw;
    float2 psrc = float2(u.camA.x * pout.x + u.camA.z * pout.y + u.camT.x,
                         u.camA.y * pout.x + u.camA.w * pout.y + u.camT.y);
    float2 ptex = float2(psrc.x, u.camT.w - psrc.y);                    // 纹理坐标 y 向下
    float y = luma.sample(s, ptex / u.camT.zw).r;
    // 画面约六成是纯黑，那里双三次和双线性的结果差不到 1/255，只在有内容的像素上多采 9 次（省 GPU）。
    if (u.flags.x > 0.5 && y > 66.0 * 64.0 / 65535.0) y = cubic(luma, s, ptex, u.camT.zw);
    float L = saturate((y * 65535.0 / 64.0 - 64.0) / 876.0);            // 10-bit 视频范围
    float2 d = u.grad.zw - u.grad.xy;
    float t = saturate(dot(pout - u.grad.xy, d) / dot(d, d));
    float3 base = mix(u.c0.rgb, u.c1.rgb, t);
    float a = saturate(1.0 - length(pout - u.blob.xy) / u.blob.z);
    float3 col = L * mix(base, u.c2.rgb, a) * u.blob.w;
    float n = fract(sin(dot(in.pos.xy, float2(12.9898, 78.233))) * 43758.5453);  // 抖动，防暗部色带
    return float4(col + (n - 0.5) / 255.0, 1.0);
}
"""

struct Uniforms { var uvToOut, camA, camT, grad, blob, c0, c1, c2, flags: SIMD4<Float> }

/// 录演示用：不经过屏幕录制，直接把每一帧再画一份到离屏画布，按 60fps 写进视频。
/// 系统录屏在壁纸被挡住（比如锁屏）时只给约 10fps，这样录出来的才是真正的逐帧画面。
final class FrameRecorder {
    let writer: AVAssetWriter, input: AVAssetWriterInput, adaptor: AVAssetWriterInputPixelBufferAdaptor
    let width: Int, height: Int
    private var index = 0, warmup = 120
    private let total: Int
    private var finishing = false

    init?(path: String, seconds: Double, width: Int, height: Int) {
        self.width = width; self.height = height; total = Int(seconds * 60)
        let url = URL(fileURLWithPath: path)
        try? FileManager.default.removeItem(at: url)
        guard let w = try? AVAssetWriter(outputURL: url, fileType: .mp4) else { return nil }
        writer = w
        input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoColorPropertiesKey: [AVVideoColorPrimariesKey: AVVideoColorPrimaries_P3_D65,
                                        AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                                        AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2],
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 80_000_000, AVVideoExpectedSourceFrameRateKey: 60],
        ])
        input.expectsMediaDataInRealTime = true
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferMetalCompatibilityKey as String: true, kCVPixelBufferIOSurfacePropertiesKey as String: [:],
        ])
        writer.add(input)
        guard writer.startWriting() else { return nil }
        writer.startSession(atSourceTime: .zero)
    }

    /// 要不要录这一帧；要的话给出目标像素缓冲。
    func nextBuffer() -> CVPixelBuffer? {
        if finishing { return nil }
        if warmup > 0 { warmup -= 1; return nil }
        guard let pool = adaptor.pixelBufferPool else { return nil }
        var pb: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb)
        return pb
    }

    /// GPU 画完后调用（命令缓冲按提交顺序完成，所以帧序不会乱）。
    func append(_ pb: CVPixelBuffer) {
        guard !finishing else { return }
        while !input.isReadyForMoreMediaData { usleep(1000) }
        adaptor.append(pb, withPresentationTime: CMTime(value: CMTimeValue(index), timescale: 60))
        index += 1
        if index >= total {
            finishing = true
            input.markAsFinished()
            writer.finishWriting { [writer] in
                print("录制完成：\(self.index) 帧 -> \(writer.outputURL.path)（\(writer.status == .completed ? "成功" : "失败 \(String(describing: writer.error))")）")
                fflush(stdout); exit(0)
            }
        }
    }
}

final class Renderer {
    let device: MTLDevice
    let queue: MTLCommandQueue
    let pipeline: MTLRenderPipelineState
    var cache: CVMetalTextureCache!
    private let pass = MTLRenderPassDescriptor()
    // 当前帧的纹理：同一帧在多块屏幕（或高刷新率屏幕的多次刷新）上复用。
    private var texFrame: CVPixelBuffer?, cvTex: CVMetalTexture?
    private let statsOn = env["VW_STATS"] != nil
    private var lastPoseLog = 0.0
    /// 录演示时只录这一块屏幕（第一块）。
    var recorder: FrameRecorder?
    weak var recordLayer: CAMetalLayer?
    /// 下一次画这块屏幕时顺带离屏画一份，GPU 画完后把像素交给回调（在 Metal 的完成线程上调用）。
    var snapshotRequests: [ObjectIdentifier: (CVPixelBuffer) -> Void] = [:]

    private func makeBGRA(_ w: Int, _ h: Int) -> CVPixelBuffer? {
        var pb: CVPixelBuffer?
        CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_32BGRA, [
            kCVPixelBufferMetalCompatibilityKey as String: true, kCVPixelBufferIOSurfacePropertiesKey as String: [:],
        ] as CFDictionary, &pb)
        return pb
    }

    init() {
        device = MTLCreateSystemDefaultDevice()!
        queue = device.makeCommandQueue()!
        let lib = try! device.makeLibrary(source: shaderSource, options: nil)
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = lib.makeFunction(name: "vmain")
        d.fragmentFunction = lib.makeFunction(name: "fmain")
        d.colorAttachments[0].pixelFormat = .bgra8Unorm
        pipeline = try! device.makeRenderPipelineState(descriptor: d)
        CVMetalTextureCacheCreate(nil, nil, device, nil, &cache)
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
    }

    /// 画一帧。画不了（拿不到纹理或 drawable）返回 false。
    @discardableResult
    func draw(layer: CAMetalLayer, frame pb: CVPixelBuffer) -> Bool {
        if texFrame !== pb {
            let w = CVPixelBufferGetWidthOfPlane(pb, 0), h = CVPixelBufferGetHeightOfPlane(pb, 0)
            var t: CVMetalTexture?
            guard CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, nil, .r16Unorm, w, h, 0, &t) == kCVReturnSuccess, let t else { return false }
            cvTex = t; texFrame = pb
        }
        let ds = layer.drawableSize
        guard ds.width >= 1, ds.height >= 1, let held = cvTex, let tex = CVMetalTextureGetTexture(held),
              let drawable = layer.nextDrawable(), let cmd = queue.makeCommandBuffer() else { return false }
        let vs = CGSize(width: CVPixelBufferGetWidth(pb), height: CVPixelBufferGetHeight(pb))

        // 视频中间去掉余量的那块（“主画面”）铺满屏幕（aspect fill）。本机屏幕正好 1:1。
        let core = CGSize(width: min(vs.width, videoCore.width), height: min(vs.height, videoCore.height))
        let scale = max(ds.width / core.width, ds.height / core.height)
        let visW = ds.width / scale, visH = ds.height / scale
        let uvToOut = SIMD4<Float>(Float(visW), Float(visH), Float((vs.width - visW) / 2), Float((vs.height - visH) / 2))

        // 输出坐标 p -> 源视频坐标：centre + R(angle) * (p - 视频中心) / zoom
        let cam = camera.pose(video: vs, view: CGSize(width: visW, height: visH))
        let k = 1 / cam.zoom, cs = cos(cam.angle) * k, sn = sin(cam.angle) * k
        let midX = vs.width / 2, midY = vs.height / 2
        let tx = cam.centre.x - (cs * midX - sn * midY), ty = cam.centre.y - (sn * midX + cs * midY)
        if statsOn, CACurrentMediaTime() - lastPoseLog >= 1 {
            lastPoseLog = CACurrentMediaTime()
            print(String(format: "POSE 中心 %.1f,%.1f 放大 %.4f 旋转 %.3f° 亮度 %.3f｜铺屏缩放 %.4f", cam.centre.x, cam.centre.y, cam.zoom, cam.angle * 180 / .pi, cam.gain, scale))
            fflush(stdout)
        }
        let f = colorField(width: vs.width, height: vs.height)
        // 只有“镜头固定且主画面和屏幕 1:1”时直接取样；其余情况用双三次重采样。
        let resample = !cam.still || abs(scale - 1) > 1e-6
        var u = Uniforms(
            uvToOut: uvToOut,
            camA: SIMD4(Float(cs), Float(sn), Float(-sn), Float(cs)),
            camT: SIMD4(Float(tx), Float(ty), Float(vs.width), Float(vs.height)),
            grad: SIMD4(f.p0.x, f.p0.y, f.p1.x, f.p1.y),
            blob: SIMD4(f.blob.x, f.blob.y, f.radius, Float(cam.gain)),
            c0: f.c0, c1: f.c1, c2: f.c2,
            flags: SIMD4(resample ? 1 : 0, 0, 0, 0))

        pass.colorAttachments[0].texture = drawable.texture
        guard let enc = cmd.makeRenderCommandEncoder(descriptor: pass) else { return false }
        enc.setRenderPipelineState(pipeline)
        enc.setFragmentTexture(tex, index: 0)
        enc.setFragmentBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
        pass.colorAttachments[0].texture = nil
        // 离屏再画一份（大小和屏幕画布相同，同一组参数，所以画面逐像素一致）：录演示、系统壁纸截图。
        let w = Int(ds.width), h = Int(ds.height)
        var extras: [(CVPixelBuffer, (CVPixelBuffer) -> Void)] = []
        if let rec = recorder, layer === recordLayer, w == rec.width, h == rec.height, let out = rec.nextBuffer() {
            extras.append((out, { rec.append($0) }))
        }
        if let done = snapshotRequests.removeValue(forKey: ObjectIdentifier(layer)), let out = makeBGRA(w, h) {
            extras.append((out, done))
        }
        for (out, done) in extras {
            var t: CVMetalTexture?
            guard CVMetalTextureCacheCreateTextureFromImage(nil, cache, out, nil, .bgra8Unorm, w, h, 0, &t) == kCVReturnSuccess,
                  let t, let rt = CVMetalTextureGetTexture(t) else { continue }
            pass.colorAttachments[0].texture = rt
            if let e2 = cmd.makeRenderCommandEncoder(descriptor: pass) {
                e2.setRenderPipelineState(pipeline)
                e2.setFragmentTexture(tex, index: 0)
                e2.setFragmentBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 0)
                e2.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
                e2.endEncoding()
                cmd.addCompletedHandler { _ in _ = t; done(out) }
            }
            pass.colorAttachments[0].texture = nil
        }
        cmd.present(drawable)
        cmd.addCompletedHandler { _ in _ = held }  // GPU 用完纹理前保持引用
        cmd.commit()
        return true
    }
}

/// 每块屏幕一个视图，背后是 CAMetalLayer，跟随该屏幕的刷新节拍绘制。
final class WallpaperView: NSView {
    let metalLayer = CAMetalLayer()
    let renderer: Renderer
    let source: FrameSource
    private var link: CADisplayLink?
    private var drawnSerial = -1
    private var wantRunning = false

    init(frame: NSRect, renderer: Renderer, source: FrameSource) {
        self.renderer = renderer; self.source = source
        super.init(frame: frame)
        wantsLayer = true
        autoresizingMask = [.width, .height]
    }
    required init?(coder: NSCoder) { fatalError() }

    override func makeBackingLayer() -> CALayer {
        metalLayer.device = renderer.device
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.colorspace = CGColorSpace(name: CGColorSpace.displayP3)  // 配色按 P3 算
        metalLayer.framebufferOnly = true
        metalLayer.isOpaque = true
        metalLayer.maximumDrawableCount = 3
        return metalLayer
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        link?.invalidate(); link = nil
        guard window != nil else { return }
        updateDrawableSize()
        link = displayLink(target: self, selector: #selector(tick(_:)))
        running = wantRunning
        applyFrameRate()
        link?.add(to: .main, forMode: .common)
    }

    // 屏幕分辨率、缩放比例变了（换显示模式、窗口挪到另一块屏幕）时跟着改画布大小。
    override func viewDidChangeBackingProperties() { super.viewDidChangeBackingProperties(); updateDrawableSize() }
    override func setFrameSize(_ newSize: NSSize) { super.setFrameSize(newSize); updateDrawableSize() }

    private func updateDrawableSize() {
        guard let window else { return }
        let s = window.backingScaleFactor
        let size = CGSize(width: (bounds.width * s).rounded(), height: (bounds.height * s).rounded())
        metalLayer.contentsScale = s
        if metalLayer.drawableSize != size { metalLayer.drawableSize = size; drawnSerial = -1; link?.isPaused = false }
    }

    /// 视频是 60fps，刷新率更高的屏幕也只需要 60 次回调。插电、电池都是 60（低电量模式整体停在静态帧）。
    func applyFrameRate() {
        var fps: Float = 60
        if let v = env["VW_FPS"], let x = Float(v), x >= 1 { fps = x }
        link?.preferredFrameRateRange = CAFrameRateRange(minimum: fps, maximum: fps, preferred: fps)
    }

    @objc private func tick(_ l: CADisplayLink) {
        // 停住时（低电量、手动暂停）不推进视频。但这块屏幕还没画过当前帧（刚启动、新接的屏幕、换了分辨率）时
        // 要先补画一次再停，否则窗口一直是黑的。
        if wantRunning || source.latest == nil { source.tick(target: l.targetTimestamp) }
        // 没有新帧就不重画：屏幕上保留上一次的画面。
        if let pb = source.latest, source.serial != drawnSerial, renderer.draw(layer: metalLayer, frame: pb) { drawnSerial = source.serial }
        if !wantRunning, drawnSerial == source.serial { l.isPaused = true }
    }

    var running: Bool {
        get { wantRunning }
        set { wantRunning = newValue; link?.isPaused = !newValue && drawnSerial == source.serial }
    }

    /// 停住时也重画一次当前帧（系统壁纸截图要搭这一次绘制）。画完会自己再停。
    func redrawOnce() { drawnSerial = -1; link?.isPaused = false }

    /// 窗口要丢弃时调用：display link 强引用着视图，不停掉就会一直空转。
    func stop() { link?.invalidate(); link = nil }
}

// MARK: - 系统壁纸跟随

/// 切换 Space 的滑动动画由系统合成，只画系统壁纸，不画本程序的窗口，所以从全屏 app 滑回桌面时
/// 会闪出原来的系统壁纸（约 0.3 秒）。办法：定时把当前画面存成图片、设为系统壁纸，动画里露出的
/// 也就是星环。不读取、不记录、不还原用户原来的壁纸：退出后系统壁纸停在最后一张星环截图，
/// 想换回别的壁纸由用户在系统设置里自己选。
final class SystemWallpaperSync {
    static let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("RingWallpaper", isDirectory: true)

    /// 录演示时不额外截图。
    let enabled = env["VW_NO_SYSWALL"] == nil && env["VW_RECORD"] == nil
    private let queue = DispatchQueue(label: "syswall", qos: .utility)
    private var slot: [String: Int] = [:]   // 两个文件轮流写：写的永远不是正在当壁纸的那张
    private var busy: Set<String> = []

    init() { try? FileManager.default.createDirectory(at: Self.dir, withIntermediateDirectories: true) }

    static func uuid(_ screen: NSScreen) -> String? {
        guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID,
              let u = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue() else { return nil }
        return CFUUIDCreateString(nil, u) as String
    }

    /// 请渲染器下次画这块屏幕时离屏画一份，存成 JPEG 后设为系统壁纸。主线程调用。
    func capture(_ screen: NSScreen, layer: CAMetalLayer, renderer: Renderer) {
        guard enabled, let uuid = Self.uuid(screen), !busy.contains(uuid) else { return }
        busy.insert(uuid)
        let k = (slot[uuid] ?? 0) ^ 1
        slot[uuid] = k
        let url = Self.dir.appendingPathComponent("当前画面-\(uuid)-\(k).jpg")
        renderer.snapshotRequests[ObjectIdentifier(layer)] = { [queue] pb in
            queue.async {
                let ok = Self.writeJPEG(pb, to: url)
                DispatchQueue.main.async {
                    self.busy.remove(uuid)
                    guard ok, let s = NSScreen.screens.first(where: { Self.uuid($0) == uuid }) else { return }
                    do {
                        try NSWorkspace.shared.setDesktopImageURL(url, for: s, options: [
                            .imageScaling: NSImageScaling.scaleProportionallyUpOrDown.rawValue, .allowClipping: true])
                    } catch { print("设系统壁纸失败：\(error)"); fflush(stdout) }
                }
            }
        }
    }

    private static func writeJPEG(_ pb: CVPixelBuffer, to url: URL) -> Bool {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pb), let cs = CGColorSpace(name: CGColorSpace.displayP3),
              let ctx = CGContext(data: base, width: CVPixelBufferGetWidth(pb), height: CVPixelBufferGetHeight(pb), bitsPerComponent: 8,
                                  bytesPerRow: CVPixelBufferGetBytesPerRow(pb), space: cs,
                                  bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue),
              let img = ctx.makeImage(),
              let dst = CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil) else { return false }
        CGImageDestinationAddImage(dst, img, [kCGImageDestinationLossyCompressionQuality: 0.92] as CFDictionary)
        return CGImageDestinationFinalize(dst)
    }
}

// MARK: - 应用

final class AppDelegate: NSObject, NSApplicationDelegate {
    var source: FrameSource!
    let renderer = Renderer()
    let wallSync = SystemWallpaperSync()
    /// 每块屏幕一个窗口，按显示器 ID 记。
    var screens: [CGDirectDisplayID: (window: NSWindow, view: WallpaperView)] = [:]
    var statusItem: NSStatusItem!
    var userPaused = false
    var screensAsleep = false, sessionInactive = false  // 分开记：切到别的用户后屏幕睡了又醒，不能因此恢复渲染
    var cameraItems: [CameraMode: NSMenuItem] = [:]
    var pauseItem: NSMenuItem!
    var lastRun: Bool?
    /// 关掉 App Nap：系统会给“看不见”的程序降频、合并定时器。壁纸窗口在其他窗口后面时
    /// 会被判成看不见，降频后切回桌面那一下会先露出旧画面（甚至系统壁纸）。
    var activity: NSObjectProtocol?

    func applicationDidFinishLaunching(_ note: Notification) {
        guard let url = Bundle.main.url(forResource: "luma60", withExtension: "mp4") else {
            print("找不到 luma60.mp4"); fflush(stdout)
            let a = NSAlert()
            a.messageText = "动态壁纸缺少视频文件"
            a.informativeText = "应用包里找不到 luma60.mp4。请重新运行 build.sh。"
            NSApp.activate(ignoringOtherApps: true)
            a.runModal()
            exit(1)
        }
        source = FrameSource(url: url)
        syncWindows()
        if let path = env["VW_RECORD"], let first = NSScreen.screens.first,
           let id = first.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID, let v = screens[id]?.view {
            let size = v.metalLayer.drawableSize
            renderer.recorder = FrameRecorder(path: path, seconds: env["VW_RECORD_SECONDS"].flatMap(Double.init) ?? 15,
                                              width: Int(size.width), height: Int(size.height))
            renderer.recordLayer = v.metalLayer
            print("开始录制 \(Int(size.width))x\(Int(size.height)) -> \(path)"); fflush(stdout)
        }

        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in colors.tick() }.tolerance = 0.5
        // 系统壁纸跟随：启动 2 秒后先设一次，之后每 wallInterval 秒（默认 15）一次；停在静态帧时不截。
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.syncSystemWallpaper() }
        Timer.scheduledTimer(withTimeInterval: wallInterval, repeats: true) { [weak self] _ in self?.syncSystemWallpaper() }.tolerance = 2

        let nc = NotificationCenter.default, wc = NSWorkspace.shared.notificationCenter
        nc.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in self?.syncWindows() }
        // 不再因为“被其他窗口挡住”而暂停：暂停后系统会回收窗口的画面缓存，
        // 切回桌面时会先闪一下旧画面。挡住时照常渲染，代价约是可见时的同样开销。
        nc.addObserver(forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: .main) { [weak self] _ in
            self?.updateRunning()
        }
        activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical], reason: "动态壁纸需要按屏幕刷新渲染")
        for (n, asleep) in [(NSWorkspace.screensDidSleepNotification, true), (NSWorkspace.screensDidWakeNotification, false)] {
            wc.addObserver(forName: n, object: nil, queue: .main) { [weak self] _ in self?.screensAsleep = asleep; self?.updateRunning() }
        }
        for (n, inactive) in [(NSWorkspace.sessionDidResignActiveNotification, true), (NSWorkspace.sessionDidBecomeActiveNotification, false)] {
            wc.addObserver(forName: n, object: nil, queue: .main) { [weak self] _ in self?.sessionInactive = inactive; self?.updateRunning() }
        }
        setupMenu()
        updateRunning()
    }

    let wallInterval: TimeInterval = env["VW_SYSWALL_SECONDS"].flatMap(Double.init) ?? 15

    /// 停在静态帧（低电量、手动暂停）时只截一次，让系统壁纸和停住的画面一致；屏幕睡眠、切走用户时不截。
    var staticCaptured = false

    func syncSystemWallpaper() {
        guard !screensAsleep, !sessionInactive else { return }
        let stopped = lastRun != true
        if stopped { if staticCaptured { return }; staticCaptured = true }
        for screen in NSScreen.screens {
            guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID,
                  let v = screens[id]?.view else { continue }
            wallSync.capture(screen, layer: v.metalLayer, renderer: renderer)
            if stopped { v.redrawOnce() }
        }
    }

    /// 屏幕睡眠、切换用户、手动暂停、低电量模式时停在当前这一帧（静态画面），其余时候一直渲染。
    func updateRunning() {
        let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled || env["VW_LOWPOWER"] != nil
        let run = !userPaused && !screensAsleep && !sessionInactive && !lowPower
        if run != lastRun {
            let why = userPaused ? "手动暂停" : screensAsleep ? "屏幕睡眠" : sessionInactive ? "已切换到其他用户" : "低电量模式"
            print("[\(Date())] \(run ? "开始渲染" : "停在静态帧（\(why)）")"); fflush(stdout); lastRun = run
            staticCaptured = false
            if !run { DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.syncSystemWallpaper() } }
        }
        screens.values.forEach { $0.view.running = run }
    }

    /// 让窗口和当前的屏幕一一对应。屏幕没变的窗口原样保留（只更新位置和大小），
    /// 不整批重建：系统在 Dock、分辨率、外接屏变化时会连发多次通知，重建会闪黑。
    func syncWindows() {
        var keep: [CGDirectDisplayID: (window: NSWindow, view: WallpaperView)] = [:]
        for screen in NSScreen.screens {
            guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID else { continue }
            if let e = screens[id] {
                if e.window.frame != screen.frame { e.window.setFrame(screen.frame, display: true) }
                keep[id] = e
                continue
            }
            let w = NSWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
            w.isReleasedWhenClosed = false
            w.setFrame(screen.frame, display: false)
            // 系统壁纸之上、桌面图标之下。
            w.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopIconWindow)) - 1)
            w.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
            w.ignoresMouseEvents = true
            w.isOpaque = true
            w.hasShadow = false
            w.backgroundColor = .black
            let v = WallpaperView(frame: NSRect(origin: .zero, size: screen.frame.size), renderer: renderer, source: source)
            w.contentView = v
            w.orderFront(nil)
            keep[id] = (w, v)
        }
        for (id, e) in screens where keep[id] == nil {  // 拔掉的屏幕
            e.view.stop()
            e.window.orderOut(nil)
            e.window.close()
        }
        screens = keep
        updateRunning()
    }

    func setupMenu() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "sparkles", accessibilityDescription: "动态壁纸")
        let menu = NSMenu()
        menu.addItem(NSMenuItem(title: "换一组颜色", action: #selector(nextColor), keyEquivalent: "n"))
        pauseItem = NSMenuItem(title: "暂停", action: #selector(togglePause), keyEquivalent: "p")
        menu.addItem(pauseItem)
        menu.addItem(.separator())
        for (m, title) in [(CameraMode.fixed, "镜头：固定（完全不动）"), (.breath, "镜头：呼吸（原地缩放、明暗起伏）"), (.drift, "镜头：漂移（左右横移、微微转动）")] {
            let item = NSMenuItem(title: title, action: #selector(setCamera(_:)), keyEquivalent: "")
            item.representedObject = m.rawValue
            cameraItems[m] = item
            menu.addItem(item)
        }
        updateCameraChecks()
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "退出动态壁纸", action: #selector(quit), keyEquivalent: "q"))
        menu.items.forEach { $0.target = self }
        statusItem.menu = menu
    }

    @objc func nextColor() { colors.tick(force: true) }
    @objc func togglePause() { userPaused.toggle(); pauseItem.title = userPaused ? "继续" : "暂停"; updateRunning() }
    @objc func quit() { NSApp.terminate(nil) }
    @objc func setCamera(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let m = CameraMode(rawValue: raw) else { return }
        camera.set(m)
        updateCameraChecks()
    }
    func updateCameraChecks() {
        for (m, item) in cameraItems { item.state = m == camera.mode ? .on : .off }
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)  // 不占 Dock
app.run()
