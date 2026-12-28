# VODKA DLSS5 + MFG 兼容补丁 v32

**作者：华 / 凌柒穗**

让 RTX 40 系显卡在 VODKA 里同时开启 **DLSS 5 神经渲染（Neural Rendering）** 和 **MFG Unlocker 3x/4x 帧生成**。解决了 RTX 40 系不能同时使用 MFG 多帧生成和 DLSS 5 的崩溃问题。

## v32 更新（双时域分区）

v21–v26 证明单一时间常数必然在闪烁与拖影之间二选一。v32 按像素分区：

- **静止/慢速区近锁死**：校正场每真实帧变化远低于可见阈值，不脉冲、不闪；静止重投影精确，无鬼影。
- **运动/遮挡/天空区当前帧直通**：没有陈旧校正场可拖，开车拖影与天空残影无源。
- **分区边界迟滞+羽化**：部分运动保持锁死，明确运动才直通，边界不跳变。

实测（RTX 4080 SUPER，2560×1440，神经渲染强度 100%、4x 帧生成）：v32 为定版，**轻微闪、一点拖影**（光照突变切镜时最明显）；开车基本不闪。生成帧没有神经渲染校正步，这是当前机制下限。

## 适用范围

- 显卡：NVIDIA RTX 40 系（Ada）。RTX 50 系原生支持无需本补丁；RTX 20/30 系不在支持范围。
- 帧生成：DLSS FG 3x / 4x（需 MFG Unlocker）。2x 或关帧生成时补丁不生效（无副作用）。
- 基于 VODKA **v0.9.2** 源码修改。compat exe 是独立程序，**替代** Vodka Continued 本体运行（游戏本体与运行库共用同一文件夹），Continued 的独有改动不在其中；无法给闭源 Continued 打补丁。

## 一键安装（推荐）

1. 下载 Release 里的 `vodka-dlss5-mfg-compat-v32.zip` 并解压。
2. 双击 `install.bat`，在弹窗里选择你的 VODKA 文件夹（含 `vodka-launcher.exe` 的那个）。
3. 安装脚本会自动：复制 compat exe 与启动 bat、备份 `launcher-config.json`、把 `larpExe` 指向 compat exe、在桌面创建快捷方式。
4. 以后用桌面快捷方式启动（必须经 bat 启动，环境变量才生效）。
5. 游戏内设置：帧生成 DLSS 4x、MFG Unlocker 开、神经渲染开（强度可拉满 100%）、Reflex 开。

卸载/回滚：双击 `uninstall.bat` 选同一文件夹，恢复备份配置即可；或手动把 `launcher-config.json` 的 `larpExe` 改回原 exe。

> 安装/卸载前请完全关闭游戏和启动器，否则配置会被覆盖写回。

## 手动安装

把 `vodka-compat-v32.exe` 和 `launch-vodka-dlss5-mfg-compat.bat` 放进 VODKA 文件夹，把 `%APPDATA%\app.skuza.vodka\launcher-config.json` 里的 `larpExe` 改为 compat exe 的完整路径，用 bat 启动。

启动 bat 里的关键环境变量：

```bat
set LARP_NR_MFG_COMPAT=1
set LARP_SL_REFLEX_SLEEP=1
set LARP_NR_TEMPORAL_BLEND=0.8
set LARP_NR_RATIO_CLAMP=0.01
set LARP_NR_DETAIL_STABILIZE=0.02
set LARP_NR_FREEZE=0
set LARP_NR_MOTION_RELEASE=0.5
```

## 自己编译

补丁文件 `dlss5-mfg-compat-v32.patch` 基于 v0.9.2 源码：

```powershell
git apply dlss5-mfg-compat-v32.patch
cargo build --locked --release -p larp
```

产物 `target\release\vodka.exe` 即 compat exe。详细迭代记录见仓库 NOTES.md。

## 注意

- 本补丁为非官方修改，使用风险自担；建议先备份配置。
- 生成帧不带神经渲染校正步，持续高速运动下残余微闪是机制下限。
- 显存越小越吃紧，8GB 显卡请降低画质/绘制距离。
- 允许任何人下载、使用、修改和再分发，保留作者署名「华 / 凌柒穗」即可；基于 VODKA v0.9.2 源码的补丁部分遵循上游项目许可。

作者：华 / 凌柒穗
