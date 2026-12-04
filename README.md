# RingWallpaper

一段星环视频做成的 macOS 动态壁纸。离线运行，60fps，颜色随机慢变，镜头有三种模式。

> **Credit:** the ring video is by **Jakub Trzebiatowski** ([@Jacob_Treb](https://x.com/Jacob_Treb/status/2127518566668714143) on X). All rights to the footage belong to him. This repo contains only the code that turns it into a live macOS wallpaper — no video files.

视频素材来自 Jakub Trzebiatowski（X 用户 [@Jacob_Treb](https://x.com/Jacob_Treb/status/2127518566668714143)）的帖子，版权归原作者。仓库里只有代码，不含视频文件，也不提供打包好的 app（app 里会带上视频）。

## Quick start (English)

Requirements: an Apple silicon Mac. Rendering (step 2) uses Apple's ML frame interpolation and needs macOS 15.4 or later; the finished app runs on macOS 14 or later. You also need Xcode Command Line Tools (`xcode-select --install`), and Python 3 with `opencv-python` and `numpy` (`pip3 install opencv-python numpy`).

1. Save the first video from [Jakub's post](https://x.com/Jacob_Treb/status/2127518566668714143) as `video/source.mp4` in this folder (create the `video` folder first).
2. Render the 60fps wallpaper loop. This needs about 3 GB of temporary space and takes about 4 minutes on an M5:

   ```bash
   tools/render.sh video/source.mp4 /tmp/ring-work 3264 1920 luma60.mp4
   ```

3. Build the app. This copies `luma60.mp4` into the app bundle:

   ```bash
   ./build.sh
   ```

4. Run it:

   ```bash
   open RingWallpaper.app
   ```

   A ✦ icon appears in the menu bar. Use it to change colors, pause, switch the camera mode (fixed, breathing or drifting) or quit.

The app sets a snapshot of the current frame as your system wallpaper every 15 seconds, so the Space-switch animation shows the ring too. It does not save your previous wallpaper. After you quit, pick a new one in System Settings if you want.

The rest of this README is in Chinese.

## 效果

- **画面**：原片做了防抖，残余晃动小于 1 像素；首尾无缝循环；用 Apple 的 ML 插帧补到 60fps，插出来的帧清晰度约为原帧的 93%。
- **颜色**：灰度视频在显示时实时上色。每组配色由三种相邻色相组成，在 Display P3 色域里取色，避开容易发灰、发棕的黄绿一带。每 3–10 分钟随机换一组，过渡 30–90 秒；停留期间色相也在 ±15° 内慢慢游走。
- **镜头**（状态栏菜单里切换）：
  - **固定**：完全不动，1:1 像素，最清晰。
  - **呼吸**：原地放大约 3% 再缩回，同时整体变亮约 12%。每口气 10–14 秒，吸短呼长，没有平移。
  - **漂移**：左右横移约 ±180 像素，同时微转 ±1.5°，周期 40–80 秒。
- **运行策略**：插电和电池都是 60fps。被其他窗口挡住时照常渲染。低电量模式、屏幕睡眠、手动暂停时停在当前帧。
- **系统壁纸跟随**：切换 Space 的滑动动画只画系统壁纸，不画本 app 的窗口。所以 app 每 15 秒把当前画面存成图片，设为系统壁纸；滑回桌面时动画里露出的也是星环。停在静态帧时只截一次。
  - app 不读取、不记录、也不还原你原来的壁纸。退出后系统壁纸停在最后一张星环截图；想换回别的壁纸，在系统设置里自己选。
  - 截图存在 `~/Library/Application Support/RingWallpaper/`：`当前画面-<显示器 UUID>-0.jpg` 和 `-1.jpg` 轮流写入。

## 系统要求

Apple 芯片。运行 app 要 macOS 14 或以上；生成壁纸视频（`tools/render.sh`）用到 Apple 的 ML 插帧，要 macOS 15.4 或以上。在一台 Apple M5、2880×1864 屏幕上测过。

## 构建和运行

1. 准备原片：从上面的原帖保存第一段视频，放到 `video/source.mp4`。
2. 生成壁纸视频（需要原片、`python3` 和 `opencv-python`、`numpy`、Xcode 命令行工具；中间文件约 3 GB，M5 上约 4 分钟）：

   ```bash
   tools/render.sh video/source.mp4 /tmp/ring-work 3264 1920 luma60.mp4
   ```

3. 编译并打包成 `RingWallpaper.app`（会把 `luma60.mp4` 拷进 app 包）：

   ```bash
   ./build.sh
   ```

4. 运行：

   ```bash
   open RingWallpaper.app
   ```

   状态栏会出现一个 ✦ 图标，可以换颜色、暂停、切镜头、退出。

## 资源占用（实测）

| 项目 | 数值 |
|---|---|
| app CPU | 约 10%（单核） |
| 系统解码服务 CPU | 约 8%（单核） |
| 内存 | 约 85 MB |
| GPU | 比空闲时多约 11 个百分点 |
| 系统壁纸跟随 | 系统壁纸进程合计约 2.3%（单核），app 本身几乎不变；每 15 秒写约 1 MB 截图和 0.5 MB 系统壁纸配置 |

## 调试用环境变量

| 变量 | 作用 |
|---|---|
| `VW_STATS=1` | 每 4 秒打印帧节拍统计，每秒打印镜头位姿 |
| `VW_RECORD=out.mp4` `VW_RECORD_SECONDS=15` | 把壁纸逐帧输出录成视频（和屏幕上同一份画面），录完退出 |
| `VW_LOWPOWER=1` | 当作低电量模式 |
| `VW_PIN_BREATH=0..1` | 把呼吸曲线钉在某个值 |
| `VW_FPS=30` | 强制渲染帧率 |
| `VW_NO_SYSWALL=1` | 不碰系统壁纸（录演示 `VW_RECORD` 时也自动不碰） |
| `VW_SYSWALL_SECONDS=15` | 系统壁纸同步间隔 |

启动参数 `--fast` 让配色几秒换一次；`-cameraMode fixed|breath|drift` 临时指定镜头。

## 文件

- `main.swift`：整个 app（解码、Metal 渲染、配色、镜头、系统壁纸跟随、菜单）。
- `build.sh`：编译和打包。
- `tools/render.sh`：从原片生成 `luma60.mp4` 的一键流程，依次调用：
  - `tools/stabilize.py`：防抖、无缝循环、对比度。
  - `tools/interp.swift`：ML 插帧和 10-bit HEVC 编码。
  - `tools/compose60.py`：合成 60fps，校准每帧细节强度。
- `docs/验收报告.md`：各项指标的实测结果。

## 许可

代码使用 MIT 许可，见 `LICENSE`。视频素材属于 Jakub Trzebiatowski，不在许可范围内，见 `NOTICE`。
