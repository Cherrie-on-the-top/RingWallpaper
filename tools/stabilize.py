"""稳定镜头 + 无缝循环 + 输出到屏幕原生分辨率的灰度帧。

用法：python3 -I -u stabilize.py <source.mp4> <out.raw> <宽> <高>
输出：uint8 灰度原始帧（30fps，已做首尾交叉淡化），逐帧顺序写入 out.raw。

做法：
1. 光环下沿亮边是一条刚性亮线。只用它做参照：逐列找亚像素最亮位置，
   拟合出每帧的平移和小角度旋转，平滑后把每帧对齐到平均姿态。
   不用粒子纹理做参照，因为纹理本身在旋转流动，会把想要的旋转也抵消掉。
   注意：追踪用的列范围、搜索窗口和旋转中心（COLS、XC、YC、tip_x）是按这段 1920x1080 原片写死的，
   换别的视频要重新标定。
2. 稳定、缩放、裁切合成一个变换，只做一次 Lanczos 重采样，直接出屏幕原生分辨率。
3. 首尾 FADE 秒交叉淡化，得到无缝循环。细节层按局部方差补偿，淡化期间清晰度不下降。
4. 对比度曲线：压掉底噪，提亮光环；再做轻度锐化。
"""
import sys
import cv2
import numpy as np

src, out_path, W, H = sys.argv[1], sys.argv[2], int(sys.argv[3]), int(sys.argv[4])
FPS, FADE = 30, 2.0

cap = cv2.VideoCapture(src)
frames = []
while True:
    ok, f = cap.read()
    if not ok:
        break
    frames.append(f[:, :, 1].copy())  # 原片是青绿色，G 通道就是亮度（uint8，省内存）
n = len(frames)
assert n > 0, f"读不出视频帧：{src}"
h0, w0 = frames[0].shape
print(f"读入 {n} 帧 {w0}x{h0}")
assert (w0, h0) == (1920, 1080), "追踪参数（COLS、XC、YC、tip_x）是按 1920x1080 的原片标定的，换视频要重新标定"
assert n > 2 * int(FADE * FPS), "视频太短，不够做首尾交叉淡化"

# 追踪光环下沿亮边：逐列找亚像素最亮位置，在上一帧位置附近搜索，避免跳到上沿亮边。
COLS = np.arange(1300, 1912, 4)
XC, YC = 1600.0, 420.0  # 旋转中心取在光环中部


def subpix_argmax(c, lo, hi):
    i = lo + int(c[lo:hi].argmax())
    if 0 < i < len(c) - 1:
        a, b, d = c[i - 1], c[i], c[i + 1]
        return i + 0.5 * (a - d) / (a - 2 * b + d - 1e-9)
    return float(i)


def tip_x(b):
    band = b[160:300, 1050:1400]
    xs = np.where(band.max(0) > 0.75 * band.max())[0]
    return 1050 + float(xs.min())


rim = np.zeros((n, len(COLS)))
tips = np.zeros(n)
prev = None
for i in range(n):
    b = cv2.GaussianBlur(frames[i].astype(np.float32), (0, 0), 2)
    tips[i] = tip_x(b)
    ys = []
    for k, x in enumerate(COLS):
        c = b[:, x]
        if prev is None:  # 第一帧：取 y>260 一侧（下沿）的最亮点
            ys.append(subpix_argmax(c, 260, 720))
        else:
            p = int(prev[k])
            ys.append(subpix_argmax(c, max(p - 25, 1), min(p + 26, h0 - 1)))
    rim[i] = prev = np.array(ys)

# 以第 0 帧为参照：dx 由尖端给出；dy 和旋转由整条边的偏移线性拟合。
dx = tips - tips[0]
dy = np.zeros(n)
th = np.zeros(n)
for i in range(n):
    ref_y = np.interp(COLS - dx[i], COLS, rim[0])
    r = rim[i] - ref_y
    ok = (COLS - dx[i] >= COLS[0]) & (COLS - dx[i] <= COLS[-1])
    b_, a_ = np.polyfit(COLS[ok] - XC, r[ok], 1)
    dy[i], th[i] = a_, np.arctan(b_)


def smooth(v, s=1.5):  # 去掉测量噪声，保留真实的镜头运动
    k = np.exp(-0.5 * (np.arange(-5, 6) / s) ** 2)
    k /= k.sum()
    return np.convolve(np.pad(v, 5, mode="edge"), k, mode="valid")


dx, dy, th = (smooth(v - v.mean()) for v in (dx, dy, th))
print(f"原片镜头漂移：上下 {dy.min():.1f}..{dy.max():.1f} px，左右 {dx.min():.1f}..{dx.max():.1f} px，"
      f"旋转 {np.degrees(th).min():.2f}..{np.degrees(th).max():.2f}°")


def pose(i):
    """平均姿态坐标 -> 第 i 帧坐标：绕 (XC,YC) 旋转，再平移。"""
    c, s = np.cos(th[i]), np.sin(th[i])
    R = np.array([[c, -s, XC - c * XC + s * YC], [s, c, YC - s * XC - c * YC], [0, 0, 1]])
    return np.array([[1, 0, dx[i]], [0, 1, dy[i]], [0, 0, 1]]) @ R


Wi = [pose(i) for i in range(n)]
Wbar_inv = np.eye(3)

base = max(W / w0, H / h0)
corners = np.array([[0, 0, 1], [W, 0, 1], [0, H, 1], [W, H, 1]], dtype=np.float64).T


def out_to_frame(i, zoom):
    s = base * zoom
    S_inv = np.array([[1 / s, 0, w0 / 2 - W / (2 * s)], [0, 1 / s, h0 / 2 - H / (2 * s)], [0, 0, 1]])
    return Wi[i] @ Wbar_inv @ S_inv  # 输出像素 -> 第 i 帧像素


zoom = 1.0
while not all(
    (p[0] >= 0).all() and (p[0] <= w0).all() and (p[1] >= 0).all() and (p[1] <= h0).all()
    for p in (out_to_frame(i, zoom) @ corners for i in range(n))
):
    zoom += 0.002
print(f"额外放大 {zoom:.3f}（盖住稳定后的边缘）")


def warped(i):
    M = out_to_frame(i, zoom)[:2]
    return cv2.warpAffine(frames[i].astype(np.float32), M, (W, H),
                          flags=cv2.INTER_LANCZOS4 | cv2.WARP_INVERSE_MAP, borderMode=cv2.BORDER_REFLECT)


# 稳定效果：在输出里用同样的办法追踪光环下沿亮边（在上一次位置附近找，不会跳到上沿），看残余漂移。
def check_residual():
    s = base * zoom
    cols = [int(round((x - w0 / 2) * s + W / 2)) for x in range(1300, 1912, 40)]
    cols = [c for c in cols if 0 <= c < W]
    to_out_y = lambda y: int(round((y - h0 / 2) * s + H / 2))
    prev_y, ys = None, []
    for i in range(0, n, 5):
        b = cv2.GaussianBlur(warped(i), (0, 0), 2 * s)
        if prev_y is None:
            cur = [subpix_argmax(b[:, c], max(to_out_y(260), 1), min(to_out_y(720), H - 1)) for c in cols]
        else:
            r = int(25 * s)
            cur = [subpix_argmax(b[:, c], max(int(p) - r, 1), min(int(p) + r + 1, H - 1)) for c, p in zip(cols, prev_y)]
        prev_y = cur
        ys.append(np.mean(cur))
    ys = np.array(ys)
    print(f"稳定后光环下沿位置残余：std {ys.std():.2f} px，峰峰值 {np.ptp(ys):.2f} px（输出分辨率；原片约 {np.ptp(dy) * s:.0f} px）")


check_residual()

# 对比度：黑场压到底噪之上，白场对齐光环最亮处。
sample = np.stack([warped(i)[::4, ::4] for i in range(0, n, 30)])
lo, hi = np.percentile(sample, 60), np.percentile(sample, 99.97)
print(f"黑场 {lo:.1f}  白场 {hi:.1f}")

def crossfade(a, b, t):
    """交叉淡化 a -> b。两帧的粒子纹理互不相关，直接线性混合会让细节对比度在中段掉到约 70%，
    每圈循环都能看到一次“变软”。这里把画面分成低频和细节两层：低频线性混合；
    细节层混合后按局部方差放大回两帧的加权水平（两帧本来就一致的地方，如光环亮边，增益为 1）。"""
    la, lb = cv2.GaussianBlur(a, (0, 0), 4), cv2.GaussianBlur(b, (0, 0), 4)
    ha, hb = a - la, b - lb
    h = ha * (1 - t) + hb * t
    want = cv2.GaussianBlur(ha * ha, (0, 0), 12) * (1 - t) + cv2.GaussianBlur(hb * hb, (0, 0), 12) * t
    have = cv2.GaussianBlur(h * h, (0, 0), 12)
    gain = np.clip(np.sqrt((want + 1e-3) / (have + 1e-3)), 1.0, 1.5)
    return la * (1 - t) + lb * t + h * gain


# 无缝循环：输出 = 第 k..n-1 帧；最后 k 帧逐渐淡入第 0..k-1 帧。
k = int(FADE * FPS)
out = open(out_path, "wb")
count = 0
for i in range(k, n):
    f = warped(i)
    j = i - (n - k)
    if j >= 0:
        t = (j + 1) / (k + 1)
        t = t * t * (3 - 2 * t)
        f = crossfade(f, warped(j), t)
    v = np.clip((f - lo) / (hi - lo), 0, 1) ** 1.12
    blur = cv2.GaussianBlur(v, (0, 0), 1.2)
    v = np.clip(v + 0.45 * (v - blur), 0, 1)  # 轻度锐化
    out.write((v * 255 + 0.5).astype(np.uint8).tobytes())
    count += 1
    if count % 60 == 0:
        print(f"  写出 {count}/{n - k}")
out.close()
print(f"完成：{count} 帧 {W}x{H} -> {out_path}")
