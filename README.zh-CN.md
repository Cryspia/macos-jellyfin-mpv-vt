# macos-jellyfin-mpv-vt

[English](README.md) | 简体中文

为 macOS(Apple Silicon)准备的播放方案,给 mpv 加入 **VideoToolbox 插帧**与**超分辨率**,并提供一个使用同一套
流水线的 Jellyfin 投屏客户端。包含两个 app:

- **MPV.app** —— 播放本机文件的本地播放器。
- **Jellyfin MPV Shim.app** —— 菜单栏客户端,播放从 Jellyfin app / 网页端投屏过来的内容。

## 功能

- 基于 Apple VideoToolbox 的 **插帧(2×)**。原始帧原样输出,只有合成的中间帧走 VideoToolbox 路径;高于
  1080p 的源先降采样到 1080p 插帧再上采样,以保证实时。
- **超分辨率**:小分辨率源走 VideoToolbox 低延迟 2×(Apple 神经网络引擎),其余走 FSRCNNX GLSL 着色器
  (HD→显示分辨率)。
- **KrigBilateral** 色度重建到 4:4:4,仅在源色度为次采样时启用。
- **颜色处理**:从源读取(或推断)matrix / transfer / primaries 并在整条流水线中保留;无法识别的格式原样跳过。
- **按源智能默认**,且**开关跨视频、跨重启记忆**(两个 app 共享):
  - 插帧默认开启,源 fps > 25 时关闭(本就流畅);
  - 超分默认开启,源像素 > 4K(3840×2160)时关闭;
  - 一旦手动切换某个开关,之后所有视频都沿用你的选择,直到你再次切换。
- **可选弹幕插件**([Cryspia/mpv-dandanplay-danmaku](https://github.com/Cryspia/mpv-dandanplay-danmaku)),按需安装。
- 一个 VapourSynth↔VideoToolbox 桥接插件(`libvsvt.dylib`),通过 mpv 的 `vapoursynth` 视频滤镜驱动插帧 / 超分。

## 环境要求

- Apple Silicon Mac。
- macOS 26 或更新(超分需要 macOS 26;插帧需要 15.4+)。
- [Homebrew](https://brew.sh)。

## 安装

```sh
git clone https://github.com/Cryspia/macos-jellyfin-mpv-vt.git && cd macos-jellyfin-mpv-vt
./install.sh install            # 运行时 + 两个 app + Jellyfin shim
./install.sh install --danmaku  # 额外安装可选的弹幕插件
```

安装脚本会:

- 通过 Homebrew 安装 `mpv` 和 `vapoursynth`(仅在缺失时);
- 把 **MPV.app** 和 **Jellyfin MPV Shim.app** 复制到 `~/Applications`;
- 为 `jellyfin-mpv-shim` 及其 GUI 依赖创建一个 Python 虚拟环境;
- 带 `--danmaku` 时,下载并安装弹幕插件。

## 使用

- **MPV.app** —— 打开后直接播放本机文件。
- **Jellyfin MPV Shim.app** —— 启动后用**菜单栏图标**添加你的 Jellyfin 服务器;在 Jellyfin app 或网页端投屏到
  "jellyfin-mpv-shim"。退出请用菜单栏图标里的 **Quit**。

快捷键(两个 app 通用):

| 按键 | 作用 |
| --- | --- |
| `F9` | 切换插帧 |
| `F8` | 切换超分 |
| `F10` | 切换弹幕*(已安装时)* |
| `Shift+F10` | 弹幕设置*(已安装时)* |
| `Ctrl+F10` | 弹幕搜索*(已安装时)* |

## 配置

默认情况下,安装会把 stock 配置(`config/mpv/mpv.conf.example`)直接装进 app——所以每次安装(包括跨版本
更新)都是一键的,且拿到最新推荐设置,你什么都不用动。

要自定义:把模板复制为 `config/mpv/mpv.conf` 并改这个副本。安装就会改用你的 `config/mpv/mpv.conf` 且不再覆盖它
(它被 git 忽略,因此能在 `git pull` 时存活);跨版本更新时由你自己维护这份配置。

运行时:**MPV.app** 读自己 bundle 的 `Contents/Resources/config`;**Jellyfin MPV Shim** 每次启动会把该配置同步到
`~/Library/Application Support/jellyfin-mpv-shim/`(其中你的 Jellyfin `conf.json` 凭据会保留)。开关记忆存放在
`~/Library/Application Support/macos-jellyfin-mpv-vt/toggles.json`。

## 卸载

```sh
./install.sh uninstall
```

会移除两个 app、shim 的虚拟环境,以及它安装的配置。**只**移除本安装脚本新装的 Homebrew 包——安装前就已存在的
一律保留——并保留你的 Jellyfin 登录凭据。

## 性能说明

当前设置仅在 **M4 Max** GPU 上调试与测试。更弱的 GPU 上,插帧与超分可能无法保证实时流畅。请按自己的硬件用
`F9`(插帧)/ `F8`(超分)自行开关;你的选择会被记住。
