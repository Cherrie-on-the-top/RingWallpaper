"""把 30fps 原帧和 ML 插值帧合成 60fps，并把每一帧的细节强度校准到同一条平滑曲线，输出到 stdout（uint16 灰度）。

用法：python3 -I compose60.py <stab30.raw> <mids.raw> <宽> <高> | interp encode ...

为什么要校准细节：
  1. ML 插帧把细小的亮闪点和网格纹理抹平了，插值帧比原帧软（拉普拉斯方差约 0.73 倍）。
  2. 原片是 H.264，帧类型按 P B B B 循环，B 帧本身就比 P 帧软（拉普拉斯方差低 20–30%）。
  两者叠加，60fps 播放时细节会以 7.5–30Hz 忽清忽软地闪。
做法：
  插值帧 = ML 插值帧的低频 + 前后两原帧的高频（各自用 DIS 稠密光流推进半帧后取平均）
  低频（整体亮度、运动位置）信 ML；高频（闪点、纹理）取自真实原帧，并按运动对齐。
  然后所有帧（原帧和插值帧）都做同一种校准：把两个细节频带（σ<0.6 和 0.6..1.2 像素）的能量
  调到目标曲线。目标曲线是原帧能量的上包络（约等于 P 帧水平）沿时间平滑，所以是把软的帧提上来，
  不是把清楚的帧压下去。
  校准是“裁剪感知”的：画面大半是纯黑，直接放大高频会有一半（负的那一半）被裁掉，
  所以反复调增益，直到裁剪到 0..255 之后的能量等于目标。
"""
import sys
import cv2
import numpy as np

s30, mids_path, W, H = sys.argv[1], sys.argv[2], int(sys.argv[3]), int(sys.argv[4])
A = np.memmap(s30, dtype=np.uint8, mode="r").reshape(-1, H, W)
M = np.memmap(mids_path, dtype=np.uint8, mode="r").reshape(-1, H, W)
N = len(A)
assert len(M) == N, (len(A), len(M))

SIG_FINE, SIG = 0.6, 1.2  # 两个细节频带的分界；SIG 也是“低频信 ML、高频取原帧”的分界
dis = cv2.DISOpticalFlow_create(cv2.DISOPTICAL_FLOW_PRESET_MEDIUM)
gy, gx = np.mgrid[0:H, 0:W].astype(np.float32)
log = sys.stderr


def blur(x, s):
    return cv2.GaussianBlur(x, (0, 0), s)


def bands(x):
    """拆成：最细一层、次细一层、低频。三者相加等于 x。"""
    g1, g2 = blur(x, SIG_FINE), blur(x, SIG)
    return x - g1, g1 - g2, g2


def rms(x):
    return float(np.sqrt(np.mean(x * x)))


def half_warp(img, flow, sign):
    """把 img 沿光流推进半帧：在中间时刻的位置 p，取 img 在 p - sign*flow/2 处的值。"""
    return cv2.remap(img, gx - sign * 0.5 * flow[..., 0], gy - sign * 0.5 * flow[..., 1],
                     cv2.INTER_CUBIC, borderMode=cv2.BORDER_REFLECT)


def calibrate(x, t1, t2, gmin, gmax, iters=4):
    """调两个细节频带的增益，使裁剪到 0..255 后的频带能量等于 (t1, t2)。返回校准后的帧和两个增益。"""
    f1, f2, lo = bands(x)
    g1 = g2 = 1.0
    for _ in range(iters):
        c1, c2, _ = bands(np.clip(lo + f1 * g1 + f2 * g2, 0, 255))
        g1 = float(np.clip(g1 * t1 / max(rms(c1), 1e-6), gmin, gmax))
        g2 = float(np.clip(g2 * t2 / max(rms(c2), 1e-6), gmin, gmax))
    return np.clip(lo + f1 * g1 + f2 * g2, 0, 255), g1, g2


def envelope(e):
    """原帧能量的上包络，沿循环平滑：5 帧滑动最大（盖住 P B B B 一个周期）→ 13 帧中值（去掉 I 帧尖峰）→ 高斯平滑。"""
    n = len(e)
    i = np.arange(n)[:, None]
    mx = e[(i + np.arange(-2, 3)) % n].max(1)
    med = np.median(mx[(i + np.arange(-6, 7)) % n], 1)
    k = np.exp(-0.5 * (np.arange(-9, 10) / 3.0) ** 2)
    return (med[(i + np.arange(-9, 10)) % n] * (k / k.sum())).sum(1)


# 第一遍：量每个原帧的两个频带能量，定目标曲线。
E = np.zeros((N, 2))
for i in range(N):
    f1, f2, _ = bands(A[i].astype(np.float32))
    E[i] = rms(f1), rms(f2)
T = np.stack([envelope(E[:, 0]), envelope(E[:, 1])], 1)
print(f"原帧细节能量：最细层 逐帧相对起伏 {np.std(E[:, 0] / T[:, 0]):.3f}，次细层 {np.std(E[:, 1] / T[:, 1]):.3f}"
      f"（相对目标曲线的标准差）", file=log, flush=True)

# 第二遍：逐对合成并输出 [原帧 i, 插值帧 i+0.5]。
out = sys.stdout.buffer
for i in range(N):
    j = (i + 1) % N
    a = A[i].astype(np.float32)
    b = A[j].astype(np.float32)
    m = M[i].astype(np.float32)
    f_ab = dis.calc(A[i], A[j], None)  # a -> b
    f_ba = dis.calc(A[j], A[i], None)  # b -> a
    wa = half_warp(a, f_ab, +1)  # a 推进到中间时刻
    wb = half_warp(b, f_ba, +1)  # b 倒推到中间时刻
    # 光流可信度：两边推到中间后越一致越可信；不一致处（遮挡、闪烁）只信 ML。
    agree = np.exp(-np.abs(blur(wa - wb, 3)) / 12.0)
    detail = 0.5 * ((wa - blur(wa, SIG)) + (wb - blur(wb, SIG))) * agree
    mid = blur(m, SIG) + detail

    real, ga1, ga2 = calibrate(a, T[i, 0], T[i, 1], 0.8, 1.8)
    tm = 0.5 * (T[i] + T[j])
    mid, gm1, gm2 = calibrate(mid, tm[0], tm[1], 0.8, 3.0)
    for f in (real, mid):
        out.write((f * 257.0 + 0.5).astype(np.uint16).tobytes())
    if (i + 1) % 30 == 0:
        print(f"  合成 {i + 1}/{N}  原帧增益 {ga1:.2f}/{ga2:.2f}  插值帧增益 {gm1:.2f}/{gm2:.2f}", file=log, flush=True)
