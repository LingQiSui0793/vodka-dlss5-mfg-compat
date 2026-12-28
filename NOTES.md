# DLSS 5 (openNR) + MFG Unlocker 3x/4x 兼容补丁说明

状态：实验性 opt-in 补丁，基于公开源码镜像 `git.lago.dev/Lago/vodka` 的
`v0.9.2`（HEAD `330ec304`）。用户实际运行的是 VODKA 1.1.1，补丁很可能需要
移植到 1.1.1 源码后重新构建，不能直接套用到已安装的二进制上。

## 背景与根因假设

- RTX 40（Ada）上 DLSS 5 Neural Rendering 走 openNR direct 路径。当前代码在
  `crates/larp-gpu/src/dlss/nr/runtime.rs` 的 `Evidence::conflict` 中规定：
  MFG Unlocker 已加载且 DLSS FG 生成帧数 > 1（即 3x/4x）时暂停 NR；
  原生 2x 可以共存。`LARP_NR_DIRECT_LEGACY=1` 只是跳过这道保护。
- 已知 hang 证据：#3756 中 RTX 4080 在 4K、DLSS Balanced、RR 开、NR 100%、
  FG 4x 下用 legacy 强制开启，约 25 秒后 GPU hang / device removed；带
  0.7.6 pre-guard NR 代码的 fork 同设置跑了约 2 小时 40 分钟。#2435 中
  RTX 4090 openNR + FG 4x 约 1 分钟 hang、2x 约 37 分钟 hang，且当时仍在
  编译 pipeline。#3123 中 RTX 3080 Ti 在 FG 2x 下整机冻结约 5 分钟。
- v0.7.6..v0.7.7 中 `nr.rs`/`nr/runtime.rs`/`nr/timing.rs` 的全部实质
  变化来自一个提交 `f87f5a65`（NR session/VRAM/direct guardrails，
  #3123）。逐项对比后最可疑的回归有两条：
  1. **VRAM pause 全量拆建 session（首要嫌疑）**。0.7.7 新增：显存压力
     level>=3 或 over-budget 时每帧检查并 pause，随后 `presenter.stop()`
     把整个 State 拆掉——feature/textures retire 后，openNR session 被
     drop，执行 NGX `Shutdown1(device)` + FreeLibrary；压力回落并稳定
     300 帧后又重新 LoadLibrary + Init + CreateFeature。0.7.6 没有这条
     路径，session 一旦 Init 就不会中途 Shutdown，这与 fork 跑 2h40
     正常的性质吻合。NR 自己的 fence 只覆盖 NR list，不覆盖 Streamline
     pacer；在 FG 4x 活跃时做 device/module 级拆建，正是旧版从不发生
     的动作。约 25 秒也与 streaming 压力累积到触发阈值的时间尺度吻合。
     当前 v0.9.2 仍保留 pause→全量 teardown（多 pass 时先 shed 额外
     pass，单 pass 仍全量 stop），relapse backoff 只延长恢复等待。
  2. **INFO 级 GPU timestamp 采样（强共嫌疑，HEAD 已回退）**。0.7.7 把
     timing query 从 DEBUG-only 改为 INFO 默认开启，首次采样固定在第
     600 次 evaluate（约 24fps 时正好约 25 秒）。当前 v0.9.2 已改回
     DEBUG-only，所以基于 0.9.2 的本补丁天然不含这一项；若移植到
     含 INFO timing 的版本，必须确认它已回退。
- 架构上 NR 在 title present 时、FG 读取画面之前运行，guides 来自
  `dlssfg::peek_for_nr`，NR 的 list 在 graphics queue 上提交，输出的
  resolved surface 再被 FG 拷贝/tag 给 Streamline pacer。单张 resolved
  surface 每帧复写、NR list 可多帧在途、NR 每帧工作量（多 pass / 100%
  scale）与 pacer 抢时间、以及设置变化时立即 retire/rebuild，是次一级
  的同步与资源生命周期压力。更深一层：Streamline 的
  `inputs_processing_completion_fence`（pacer 输入处理完成信号）在
  `dlssg_state()` 中被直接丢弃，全仓无引用；所有资源复用都建立在
  `eOnlyValidNow`（SL 在 tagged list 上拷贝）假设上，MFG Unlocker 若
  不严格遵守该 lifecycle 就没有 fence 能发现。本补丁没有接这条 fence
  （无编译环境验证 FFI 所有权语义，贸然 CPU 等待可能把 hang 变成
  死锁）；它是残余风险，也是下一步最值得做的事。
- 因此本补丁不宣称修好 hang。它做的是：显式 opt-in 后，在 Ada 3x/4x 时
  把 NR 工作量与在途深度 bound 住，降低上述压力，并保留默认暂停行为。

## 改了什么

新增环境变量（必须在启动器打开前设置）：

```text
LARP_NR_MFG_COMPAT=1
LARP_SL_REFLEX_SLEEP=1
```

第二个是 MFG 本身 pacer/Reflex crash 的已知 workaround，与本补丁独立，
建议同时开。

代码改动（4 个文件）：

1. `crates/larp-gpu/src/dlss/nr/runtime.rs`
   - `Evidence::conflict` 增加 compat 参数。compat 开启时只放行 Ada 且
     generated 为 2..=3（3x/4x）；Legacy 卡（RTX 20/30）仍拦截，
     generated > 3 仍拦截，Blackwell 不变。
   - 更新并扩展冲突矩阵单测。
2. `crates/larp-gpu/src/dlss/nr.rs`
   - `begin_run` 读取 `LARP_NR_MFG_COMPAT`（只接受精确值 `1`），开启时
     打 warn 日志。
   - compat 且证据为 Ada + openNR direct、DLSS FG 3x/4x 实际/想要
     运行时（覆盖切换两侧）：NR 限 1 pass、工作 scale 上限 75%
     （立即生效，绕过 250ms 设置 debounce，切换瞬间即 bounded）、
     至多一个 NR list 在途（上一 list 未完成时本帧跳过 NR、原样
     显示；feature 创建 list 同样等排空）、表面/feature 重建前等
     NR fence 排空。Blackwell 与 signed 路由不受 cap 影响。
   - resolved 输出改为环：普通路径 1 张，compat 开启时 3 张；选
     最久未写且 NR fence 已完成的槽位，全部在途时跳过本帧 NR。
     注意 fence 只证明 NR 写完、不证明 pacer 读完，环靠的是复用
     间隔；ring 多出的显存已计入 memory pause 预算。
   - F10 暂停文案与日志指向 compat 开关；新增槽位选择与 compat 计数
     纯函数单测。
   - compat 开启时，MEMORY/DIRECT pause 改走 `shed_compat`：只 retire
     feature/textures（仍等 NR fence 后释放），保留 State、openNR
     session、fence 与 session marker，不再中途 `Shutdown1`/FreeLibrary/
     重新 Init；恢复判定改为“已 shed 且预算够且稳定 300 帧”，恢复时
     只重建 feature/textures。用户关闭 NR 或 give_up 时仍走原全量
     teardown。注意：shed 期间 marker 保持 armed，若此时崩溃，下次
     启动会按 interrupted session 处理，与 active 时崩溃一致。
3. `crates/larp-gpu/src/pipeline/manifest.rs`
   - 把 `LARP_NR_MFG_COMPAT` 登记为 runtime-only 开关，不影响 pipeline
     cache identity，并加入对应单测清单。
4. `README.md`
   - DLSS 5 章节说明 compat 开关、限制与风险。

默认行为不变：不设变量时 Ada 3x/4x 仍暂停 NR；`LARP_NR_DIRECT_LEGACY=1`
仍是无 bound 的强制开启，不推荐与 compat 同时使用（legacy 会绕过 bound
的判定前提时仍有 bound 生效，但语义混乱，测试时只开 compat）。

## 如何应用

在与补丁基线一致的源码 checkout 中：

```bash
git apply dlss5-mfg-compat.patch
git diff --stat
```

若应用到 1.1.1 源码时冲突，优先手工移植这四处语义：conflict 放行条件、
evaluate 的 bound、resolved 环、manifest 登记。不要只移植放行条件。

## 如何构建

官方路径是 Windows：rustup（仓库 `rust-toolchain.toml` 锁定 1.98.1 +
`x86_64-pc-windows-msvc`）+ VS Build Tools（C++ x64 + Windows SDK）+
x64 DXC。仓库根目录 PowerShell：

```powershell
cargo test --locked -p larp-gpu --lib direct_conflict
cargo test --locked -p larp-gpu --lib mfg_compat
cargo test --locked -p larp-gpu --lib resolved_ring
.\scripts\check.ps1 -Scope Runtime
cargo build --locked --release -p larp
```

Linux 上官方有 `linux/build.sh` 交叉编译路径（需 cargo-xwin、LLVM、
Linux DXC），产出 Windows 二进制；但 `larp-gpu` 测试无法在 Linux 原生
运行。构建通过不等于真机行为正确，必须真机验证。

补丁经一轮独立代码审查（手工逐行，无工具链）：cap debounce 延迟、
compat 波及 Blackwell/signed、环槽位非 LRU、显存账目、F10 状态
文案等问题已逐项修正；shed→恢复路径审查未发现死循环/永不恢复。

本次制作环境（Linux VM）没有 rustc/cargo/rustfmt，也没有 cargo-xwin /
clang-cl / lld-link / dxc，因此未能运行 rustfmt、cargo check 或单测；
只做了 `git diff --check` 与人工代码审查。这一点不要误读为已验证。

## 测试矩阵（RTX 4080 SUPER / 2560x1440 / 260Hz）

每轮开始前完全关闭启动器，用带两个环境变量的启动方式开游戏；先存档。
观察 F10 中 NR 状态应为 Active（不是 Paused），日志应出现
`LARP_NR_MFG_COMPAT=1` 与 `MFG compat path active`，且
`presented_each=3` 或 `4` 与所选倍率一致。

| 轮次 | FG | NR 设置 | 时长 | 通过标准 |
|---|---|---|---|---|
| 0 基线 | 4x | 关 | 15 分钟 | 不崩，确认 MFG 本身稳定 |
| 1 | 3x | 50% / 1 pass | 15 分钟 | NR Active，无 hang/device removed |
| 2 | 4x | 50% / 1 pass | 15 分钟 | 同上，输出帧率约真实帧率×4 |
| 3 | 4x | 75% / 1 pass | 30 分钟 | 同上，含驾驶、切场景、开菜单 |
| 4 | 4x | 100%（会被 cap 到 75%）/ 多 pass（会被 cap 到 1） | 30 分钟 | 确认 cap 生效且不崩 |
| 5 | 4x→2x→4x 切换 | 75% / 1 pass | 每档 5 分钟 | 切换不 hang，NR 状态正确 |
| 6 | 4x | 75% / 1 pass，改 NR scale/preset | 10 分钟 | 重建不 hang |
| 7 | 4x | 75% / 1 pass，提高 texture detail 逼近显存上限 | 20 分钟 | 触发 memory pause 后能恢复，日志无 session 重建、无 hang |

任一轮出现整机冻结、device removed（0x887A0006）、
`pacer timed out` 后崩溃，立即停止该轮，保留 `launcher.log`、
`crashes.log` 与 Windows 事件查看器 1000/153 记录，并注明第几分钟、
当时场景与设置。不要在 hang 后连续重试同一组合。

## 风险与回滚

- 风险：GPU hang 可能导致整机冻结或驱动重置；未保存进度可能丢失。
  本补丁降低的是可疑压力，不是已证实的根因修复。若 hang 仍复现且
  日志里没有 memory pause、没有 session 重建，说明嫌疑转向
  openNR+FG 本体冲突或 pacer inputs fence 缺口，应停止 compat 测试。
- 判别日志：hang 前出现 `paused for GPU memory pressure` /
  `streaming pressure … level 3/4` / 第二次 `feature made`，指向
  teardown/rebuild 路径；无 pause 日志且 hang 在约第 600 次 evaluate
  附近，指向旧版 INFO timing。
- 回滚：删除 `LARP_NR_MFG_COMPAT`（和按需删除
  `LARP_SL_REFLEX_SLEEP`）后重启启动器即恢复默认暂停行为；源码回滚用
  `git apply -R dlss5-mfg-compat.patch` 或还原四个文件后重新构建。
- 显存：compat 环在 2560x1440 下多两张 resolved 表面，约多 30MB 量级；
  4K 下约多 66MB 量级，显存紧张时 NR 仍有原有 memory pause 保护。

## v2：时序稳定（整屏明暗闪烁）

真机实测（RTX 4080 SUPER，compat path active，NR 1 pass / 75% cap /
3 resolved surfaces ring）：NR strength 100% 时整屏明暗闪烁明显，
strength 20% + local tone 0% + NR scale 50% 时消失。关 NR 不闪，
确认闪烁来自 NR 本身：模型每帧独立推理，光影/曝光帧间不一致，
strength 越高 ratio 放大越明显；ring slot 交替也可能贡献曝光跳变。

v2 设计（最小侵入，复用现有 resolve shader 管线，无新 FFI）：

- 新增一张 work 尺寸的 history 纹理，保存上一帧**未混合**的 model
  输出。resolve pass 新增 t3 输入，在算 ratio 前把本帧 model 输出与
  history 在线性光下按权重 blend：`given = lerp(given, history, w)`。
  当前帧原图仍提供细节，只有 NR 的光影变化被时序平滑。
- resolve 后同 list 内加一次 mode 2 copy dispatch，把本帧 model
  输出写入 history。descriptor 每帧从 8 扩到 15（3 个 dispatch ×
  4 SRV + 1 UAV），history 计入 VRAM budget。
- 权重环境变量 `LARP_NR_TEMPORAL_BLEND`（上一帧权重，0..0.9，
  启动器启动前设置）：compat 模式默认 0.5；非 compat 默认 0
  （行为不变），显式设置正值则普通路径也启用；设 0 关闭。
  compat 激活日志会打印当前权重。
- 历史失效条件：gap（跳帧/暂停）、guide reset、feature fresh、
  纹理重建（分辨率/scale 变化）、shed、evaluate 被拒——这些帧
  权重强制 0，只刷新 history，避免场景切换残影。
- 未做 motion vector reprojection（该路径的 MV 格式/缩放未经验证）：
  快速转镜头时高权重可能拖影，0.5 为保守默认；闪烁仍明显可试
  0.7，拖影明显降到 0.3 或 0。

v2 测试方法：strength 拉回 100%、local tone 50%，静止与慢速移动
看整屏闪烁是否消失/减轻；快速转镜头看拖影；切场景/读档看有无
残影；分别试 `LARP_NR_TEMPORAL_BLEND=0 / 0.3 / 0.5 / 0.7` 对比
（每次改变量需完全重启启动器）。日志确认
`MFG compat path active; ... temporal blend 0.5`。

## v3：低频时序平均（修 v2 拖影+仍闪）

真机反馈（4080 SUPER，strength 100%，v2 默认 blend 0.5）：仍整屏
闪烁，且拖影太重。逐像素 history 混合方向不对：权重高拖影、
权重低压不住闪；且 v2 history 存未混合输出，本质只是两帧平均，
对交替闪烁衰减有限。

v3 设计：只平滑低频光影，不碰当前帧细节。

- resolve 中 `corrected = given + w * confidence * (low(history) -
  low(given))`，low() 为 5 tap、跨度约屏宽 1/20 的低通采样（线性
  光）。闪烁是近全局亮度振荡，属低频；物体边缘/纹理是高频，
  完全来自当前帧，运动不拖影。
- history 改 ping-pong 双表面，存上一帧**已校正**输出，低频成为
  真 EMA（w=0.5 时交替闪烁衰减约 3 倍，强于 v2 两帧平均）。
  多一张 work 尺寸纹理，已计入 VRAM budget。
- 置信度：低频亮度变化大（转镜头、切场景）时权重自动趋近 0，
  避免亮度滞后；运动中闪烁本就不明显。未用 motion vectors：
  该路径 MV 纹理格式随标题而变、未经验证，差异置信度达到同样
  目的且零格式风险。
- `LARP_NR_TEMPORAL_BLEND` 语义不变，compat 默认仍 0.5（EMA 下
  强于 v2 的 0.5）；仍闪可试 0.65，亮度滞后明显降 0.35。
  历史失效逻辑保留（失效帧权重 0、只种子刷新）。

v3 测试方法：strength 100%、local tone 50%，静止看闪烁、快速转
镜头看拖影与亮度滞后、切场景看残影；日志确认
`temporal low-frequency blend 0.5`。

## v4：ratio 域变化率钳制（修 v3 仍微闪）

真机反馈（4080 SUPER，真实 25fps×4，strength 60%，blend 0.8，
detail 25%，auto mask 关）：仍有全屏明暗微闪+树木重影；
strength 20% 不闪，幅度随 strength 线性；NR 关不闪。提高基础
帧率能缓解但不是解法。

根源证据（读源码后）：

1. **ratio 无钳制**：resolve 结果 = (original+K)·(given+K)/(shown+K)−K，
   SDR 下 ratio 逐帧跳变无任何上限（只有 HDR 增亮 cap），模型曝光
   跳变直通画面，再被 strength mix 线性缩放——与"幅度随 strength
   线性、20% 不闪"完全吻合。
2. **v3 置信度淡出自废武功**：低频亮度差 >0.08 开始淡出、>0.30
   完全关闭。25fps 下相邻帧场景内容差异大，EMA 经常被关掉；
   且 history/given 存的是绝对亮度，场景本身变亮变暗也触发淡出。
3. **低通采样太稀**：5 个稀疏 tap，树木/建筑纹理漏进低频估计，
   校正量本身带噪。
4. 排除项：guide 与 picture 同帧（peek_for_nr 取同一已提交
   dispatch 的 copies，serial 新鲜度校验）；ring 表面每帧全像素
   覆写，槽位交替不产生内容差异；FG 只是插值放大已有的 NR
   亮度跳变，不是源头。树木重影是 25fps×4 插帧伪影，v4 不修。

v4 设计：只钳制低频 ratio 的变化率，不依赖帧率。

- history 改存上一帧**已校正 ratio 场**（log 编码进 8-bit 表面，
  范围 1/8..8），不再存绝对亮度，场景明暗变化不使 history 失效。
- 低频 log ratio 先按 blend 权重向 history 做 EMA，再**硬钳制**：
  每帧最多移动 `LARP_NR_RATIO_CLAMP`（默认 compat 0.02 log 单位
  ≈2% 亮度/帧）。模型跳多狠，施加的光影只能以钳制速率变化，
  交替跳变被压成慢漂移。0.003 以下死区直接不动。
- 去掉置信度淡出（钳制取代它）；低通改 3×3 密采样。
- 校正是对 ratio 的逐通道标量因子，细节/边缘全是当前帧，不拖影。
  真实光影变化（如进出阴影）以钳制速率收敛：0.02 时 20% 变化
  约 10 帧（25fps 下 0.4 秒），只影响 NR 光影分量。
- `LARP_NR_RATIO_CLAMP`（0..0.2，启动器前设置）：仍闪降 0.01，
  光影跟随太慢升 0.04，0 关闭钳制（退回纯 EMA）。非 compat
  默认 0，行为不变；blend 语义不变。日志打印
  `temporal ratio blend {}, ratio clamp {}`。

v4 测试方法：strength 60% 和 100% 各看静止/慢移全屏明暗闪；
进出阴影、快速转镜头看光影跟随滞后；clamp 0.01/0.02/0.04 对比
（改变量需完全重启启动器）。shader 已用 DXC cs_6_0 编译验证
语法（运行时 cs_5_1）；Rust 未在 VM 构建，笔记本编译验证。

## v5：detail 100% 纹理闪（高频残差钳制）

v4 实测：ratio 钳制 0.01 + blend 0.8 把 strength 100% 全屏明暗闪
压到"不太闪"。剩余：NR detail 100% 时建筑/树木纹理闪烁。detail
是模型 tuning（LocalStructureStrength），不是 shader 施加的——高频
细节在模型输出里逐帧重算抖动，v3/v4 只稳了低频光影。

v5 设计：高频残差变化率钳制 + 运动门控，不混合像素位置。

- history 本就存全像素已校正 ratio 场。高频分量 = 逐像素
  log ratio 减其低频部分（残差）。残差像光影一样钳制变化率：
  静止像素每帧最多移动 `LARP_NR_DETAIL_STABILIZE`（compat 默认
  0.04 log 单位），交替抖动压成慢收敛。
- 运动门控：history alpha 改存上一帧 shown（proxy）亮度。像素
  shown 亮度相对变化 <4% 视为静止（全钳制），>25% 视为运动
  （钳制限放开到 1.0，detail 原样通过），中间 smoothstep 过渡。
  转镜头/物体运动/切场景不拖影、不抹细节。
- 校正仍是 ratio 逐通道标量因子。resolve 与 history 写回用同一
  detail_factor，history 存已校正残差，钳制是真硬界。
- `LARP_NR_DETAIL_STABILIZE`（0..0.2，启动器前设置）：仍闪降
  0.02，静止纹理收敛太慢/发糊升 0.08，0 关闭。非 compat 默认
  0 行为不变；显式正值普通路径也启用（自动建 history）。
  历史失效门控与 blend 相同（gap/reset/fresh 时不施加，只播种）。
  日志打印 `detail stabilize {}`。
- 代价：resolve/history 各多一次 history 低通采样（3×3），
  NR list 略长。HDR 下 alpha 亮度饱和到 1，亮部运动门控变钝
  （偏向多钳制），SDR 不受影响。

v5 测试方法：detail 100% + strength 100% 静止看建筑/树木纹理闪；
慢移/快速转镜头看拖影与纹理抹糊；进出阴影看收敛；
DETAIL_STABILIZE 0.02/0.04/0.08 对比（改变量需完全重启启动器）。
shader 已用 DXC cs_6_0 编译验证语法（运行时 cs_5_1）；Rust 未在
VM 构建（Constants 13→14 words），笔记本编译验证。

## v6：紧急修复红黑棋盘 corruption（校正因子硬上限）

真机事故：strength/detail 100%、blend 0.9 + clamp 0.005 +
stabilize 0.01 时画面大面积红黑斑块、规则重复图案化
corruption；blend 0.8/clamp 0.01/stabilize 0.02 时只是高频闪。

根源：校正因子无硬上限。逐像素 ratio 在 shown 近黑/近白处
合法地极端（(given+K)/(shown+K) 可达 ~20），其高频残差在细
纹理上逐帧翻号、而 shown 亮度几乎不变使运动门控保持关闭；
残差被 slew 钳制拖住时，exp(已校正残差 − 当前残差) 逐通道
可达数倍、方向交替 → 红黑棋盘。钳制越紧越严重，与实测
一致。低频 factor 同理无界。history alpha 存 shown 亮度本身
无冲突（alpha 不参与 ratio 编码），ping-pong 读写不同表面
无误；8-bit 编码饱和（ratio>8 截断）放大了残差失真。

v6 修复（shader 安全钳制，任何参数下不可再 corruption）：
- log ratio 全程钳制 ±ln4；ratio 本体钳制 [1/4, 4]（编码前、
  解码后、history 写回前），饱和/陈旧 history 表面不能播种
  极端 ratio。
- 高频残差与 history 残差钳制 ±0.7 log 单位。
- 校正因子硬上限：低频 exp(±0.45)、detail exp(±0.3)，逐通道
  最多约 1.57x / 1.35x 的有界推动。
- NaN/Inf 防护：ratio、因子、given、result、运动门控亮度
  全部 finite 校验；given 钳制 [0,2]，result 钳制 [-2,16]。
- 参数安全下限：blend 上限 0.8；clamp 非零最小 0.01、
  stabilize 非零最小 0.02（更小自动抬升，日志打印实际值）。
  compat 默认回到 blend 0.5 / clamp 0.02 / stabilize 0.04。
- 顺带修 manifest 里 DETAIL_STABILIZE 重复登记、第二份名单
  缺登记。

v6 测试：先用默认参数（不设 blend/clamp/stabilize，或
0.5/0.02/0.04）strength/detail 100% 确认无 corruption；
再逐步 0.8/0.01/0.02。注意启动器 customEnv 会过滤新变量，
参数必须写进启动 bat。shader DXC cs_6_0 编译通过（运行时
cs_5_1）；Rust 未在 VM 构建，笔记本编译验证。

## v7：紫红斑块真根源（分歧饱和 + 编码量化）

v6 真机仍 corruption：blend 0.8/clamp 0.01/stabilize 0.02、
strength/detail 100%，大面积紫红斑块+规则点阵，暗部/人物/
墙面最重，亮部正常。逐项核对结论：history 格式
R8G8B8A8_UNORM 与 shader 读写一致；descriptor 布局
t0-t3/u0、slot/+5/+10 与 root signature 一致；ping-pong 读写
不同表面；history_valid/gap 门控首帧只播种；barrier 状态
转换齐全（read 表面 UAV→NON_PIXEL_SR→UAV，write 表面恒
UAV）。这些都不是根源。

真根源是 detail 残差校正的饱和：暗部 shown 近黑、K=0.05
主导，逐像素 ratio 本质是噪声，三通道残差与 history 残差
之差 routinely 比 0.02 的 slew 上限大一个量级。校正残差被
钉在陈旧 history 残差附近，factor 长期饱和在上限、且逐
通道符号不同 → 静态紫红斑+点阵，暗部最重亮部没有，与实测
完全吻合。v6 上限 exp(±0.45)/exp(±0.3) 合计仍可推单通道
约 2.1x，所以没止住。附带问题：history 编码 sRGB+[1/8,8]
量化步长约 0.025 log 单位，大于 0.01/0.02 的 slew 上限，
存下的残差根本表示不了要保持的校正。

v7 修复（shader）：
- 分歧淡出：detail 残差分歧 >0.12→0.35 时校正淡到 0，
  shown 亮度近黑（<0.002→0.03）同样淡出；低频分歧
  >0.25→0.6 淡出。history 说不清的像素交还当前帧。
- factor 上限收紧：低频 exp(±0.18)、detail exp(±0.10)；
  残差钳制 ±0.7→±0.4。
- history 编码改线性全量程：log2 ratio [1/4,4] 线性映射
  [0,1]，不再 sRGB 编码；history 低通单独 lowpass_history
  直接平均 log 域存储值。量化步长降到约 0.011 log 单位。
- resolve 与 history 写回共用同一 factor 函数，淡出后
  history 存的仍是实际施加的校正，钳制保持真硬界。

v7 测试：同场景 strength/detail 100%、blend 0.8/clamp
0.01/stabilize 0.02 先确认紫红斑消失；再看暗部纹理闪是否
可接受（暗部 detail 现在基本不校正，可能微闪但不该有色斑）。
shader DXC cs_6_0 编译通过（运行时 cs_5_1），git diff
--check 通过；Rust 本版未改，笔记本照常编译。

## v8: FG pulse smoothing (2026-12-27)
Hardware isolation: v7 removed the magenta corruption; NR at full
strength/detail does not flicker with frame generation off, but
flickers at 4x. Pipeline order (evidence): NR runs at the title's
present before frame generation reads the picture
(`host.rs` present: `nr::present` then `dlssfg::present`;
`nr.rs` module doc). The HUD-less colour DLSS-G interpolates is
copied from the NR-resolved picture (`dlssfg.rs` streamline_frame),
and Streamline presents the generated frames itself through its
proxy swap chain -- there is no per-generated-frame hook a pass of
ours could post-correct, and NR after FG is therefore not
available on the DLSS-G path (the FSR path owns its generated
pictures, but that is not the 4x unlocker path). So the pulse --
real frame at full NR lighting/detail, generated frames
interpolating and softening it, at the real-frame rate -- can only
be attacked from the real frame: introduce per real frame only the
lighting change one presented frame should carry.
- `LARP_NR_FG_SMOOTH` (default on for compat, `0` disables): slew
  limits (ratio clamp, detail stabilize) divided by the presented
  multiplier (generated+1, e.g. 4 at 4x: clamp 0.01->0.0025,
  detail 0.02->0.005 with the current bat), blend raised to
  1-(1-w)/multiplier (0.8->0.95 at 4x).
- History surface RGBA8 -> RGBA16F (same [0,1] log encoding):
  quantization step ~0.011 log units exceeded the divided clamp,
  so the stored field stepped by whole codes; half float's step is
  ~0.0001. Budget accounting doubled for the pair.
- Shader dead zone scales under divided clamps
  (min(0.003, clamp*0.3)); at 0.003 it would have frozen the
  0.0025 clamp entirely.
- Log line gains `FG smooth divisor {}`; manifest registers the
  variable in both lists; README updated.
Cost: lighting follows genuine changes ~multiplier times slower
at 4x (a 20% change settles over ~2.5 s of real frames at clamp
0.0025 -- if that feels laggy, raise bat clamp to 0.02/0.04, now
safe under v7's disagreement fade); history VRAM +~16 MiB at
1920x1080 work size. No extra passes.
Test: same scene/params, strength/detail 100%, 4x: flicker vs v7;
then LARP_NR_FG_SMOOTH=0 in bat as A/B; watch lighting-change lag
(entering/exiting interiors) and static detail settle.

## v9: v8 device-removed fix (2026-12-27)
Hardware: v8 crashed ~1 s after compat active with GPU device
removed 0x887A0001 (invalid call); v7 fine. Root cause: the v8
history format change (RGBA8 -> RGBA16F) updated the resource
creation, the resolve pass's history SRV, and the copy pass's UAV,
but missed the copy pass's history SRV, which still declared
DXGI_FORMAT_R8G8B8A8_UNORM over an R16G16B16A16_FLOAT resource --
an SRV whose format is not cast-compatible with the resource,
hence the invalid call once the copy dispatch ran. The shader
declarations (Texture2D<float4>/RWTexture2D<float4>) are format
agnostic and fine; barriers and budget were already updated.
Fix: copy-pass history SRV uses HISTORY_FORMAT; also gate NR on
usable(HISTORY_FORMAT, typed UAV store + sample) when the temporal
history is wanted, so an unsupported format pauses NR instead of
crashing. No other v8 change touched.
Test: same bat/params, 4x strength/detail 100%: confirm no device
removed, log shows FG smooth divisor 4, then judge flicker vs v7.

## v10 (2026-12-27)
v9 hardware: no corruption, no crash, FG divisor 4 active, still flickers at 4x; FG off no flicker; log tuning auto_mask=true.
- Compat forces auto_mask=false in Tuning::current (mask recomputed per real frame pulses against generated frames).
- FG divisor squared: 4x -> divisor 16 (clamp 0.01->0.000625, detail 0.02->0.00125, blend 0.8->0.9875). Genuine lighting changes converge via divergence fade.
- Lowpass radius widened 0.02 -> 0.04 screen width in both lowpass() and lowpass_history() (same taps, no cost).
Test: same bat/params, log should show auto_mask=false in tuning and FG smooth divisor 16. Watch indoor/outdoor lighting follow lag.

## v11 (2026-12-27)
Hardware: v10 at strength 60% / detail 100% / local_tone 100% / 4x
flicker reduced to acceptable, not gone. Goal: zero at those settings.
Diagnosis: local tone is baked into the model answer, but its spatial
scale (local contrast over tens of pixels) sits between the 0.04
lighting low-pass and the per-pixel detail residual, so until v10 it
rode the detail residual -- whose motion gate fully released moved
pixels (limit 1) and whose disagreement fade (0.12-0.35) handed the
band back to the current frame wherever it moved. Camera sway opens
the gate over most of the screen most of the time.
Changes:
- Mid band stabilized like lighting: band = log-ratio low-pass at
  0.008 minus at 0.04 screen width, pulled to history by the temporal
  weight, slew-clamped by g_mid, dead-zoned, disagreement fade
  0.15-0.45. Detail residual is now above the mid band on both the
  current and history sides. LARP_NR_MID_STABILIZE (0, or 0.005-0.2;
  compat default 0.02), divided by the FG divisor and by
  (1 + local_tone): at the test settings 0.02/16/2 = 0.000625
  log units per real frame. 0 disables (band passes through).
- Detail motion gate capped: LARP_NR_DETAIL_GATE_CAP (0-1; compat+FG
  default 0.06, else 0 = old full release). Gate ramp widened
  0.04-0.25 -> 0.08-0.45 when capped. New detail still settles in a
  few real frames; factor bound unchanged.
- Detail disagreement fade widened 0.12-0.35 -> 0.18-0.5 (mid band no
  longer inflates the residual; darkness fade and factor cap remain).
- Constants 14 -> 16 words (g_mid, g_gate_cap); manifest both lists
  register the two new env vars; compat log line prints both values.
  Extra cost: 4 more 3x3 low-passes per resolve/copy pixel (model,
  proxy, history at MID_RX in temporal_factor; history at MID_RX in
  detail_factor), no extra passes or surfaces.
- Not done: pre-compensating generated-frame interpolation direction
  (overshooting the real frame) -- Streamline presents generated
  frames itself, the interpolation direction/weights are not ours to
  know, and overshoot would trade pulse for ringing on cuts.
Test: same bat/params, strength 60% detail 100% local_tone 100% 4x;
log should show mid stabilize 0.02, detail gate cap 0.06. A/B with
LARP_NR_MID_STABILIZE=0 and LARP_NR_DETAIL_GATE_CAP=0 in bat. Watch:
local-contrast follow lag entering/exiting interiors (raise mid to
0.04 if dragging), detail settle behind fast turns (raise gate cap),
any magenta in shadow (fade widening).

## v12 (final): ratio-field freeze -- overlay jump
Hardware v11: flicker mostly gone at strength 100% / detail 100% /
local_tone 100% / 4x, but the NR overlay still jumped back and forth.
Diagnosis: the slew limits were already tiny (divisor 16); the pulse
came from (a) the detail gate cap 0.06, the one slew never divided by
the FG divisor -- moved pixels stepped detail 48x the static limit
per real frame -- and (b) the disagreement fades toggling regions
between history-corrected and current-frame raw NR at the real-frame
rate, against generated frames interpolating the corrected field.
Changes:
- FG divisor cubed: 64 at 4x (27 at 3x). Bat params effective:
  temporal 0.9969, clamp 0.000156, detail 0.00031, mid 0.000156
  log units per real frame.
- Gate cap divided by multiplier squared: default 0.06/16 = 0.00375
  at 4x. Explicit LARP_NR_DETAIL_GATE_CAP=0 still fully releases.
- LARP_NR_FREEZE (0-1; compat+FG default 1, else 0): widens every
  disagreement fade -- low 0.25-0.6 -> 0.7-1.4, mid 0.15-0.45 ->
  0.45-1.0, detail 0.18-0.5 -> 0.5-1.1 -- and the detail gate ramp
  0.08-0.45 -> 0.15-0.7. History wins through ordinary model
  disagreement; only another lighting state hands pixels back.
  Factor bounds (0.18/0.10) and darkness fade unchanged, so a stale
  field can only nudge. 0 restores v11 fades (A/B).
- Constants 16 -> 17 words (g_freeze); manifest both lists register
  LARP_NR_FREEZE; compat log line prints freeze. No extra passes.
- Not done: pre-attenuating NR toward generated-frame softening --
  it only scales pulse amplitude by the attenuation while costing
  full-strength effect everywhere; freezing the field removes the
  difference itself.
Test: same bat/params strength/detail/local_tone 100% 4x; log should
show FG smooth divisor 64, freeze 1. Watch: lighting/local-contrast
follow lag entering/exiting interiors (genuine changes converge via
the widened fades; if dragging, LARP_NR_FREEZE=0.5), stale tint after
scene changes, detail settle behind fast turns.

## v13 (2026-12-27): motion-vector history reprojection
Hardware v12 (freeze 0 after ghosting at freeze 1/0.5/0.25,
strength 60% detail 75% local tone 75% Cinematic, ~39 real fps):
ghosting still severe, none with NR off. Diagnosis: the ratio
history was sampled in screen space, so in motion each pixel got
last frame's correction for whatever surface was there before --
NR lighting/detail smeared behind camera/object motion. Freeze
only widened how long the wrong field won.
MV facts verified in source: guides come from peek_for_nr copies
resting in NON_PIXEL_SHADER_RESOURCE; raw vector * vectors_scale
= displacement in pixels of the vectors texture toward the
previous frame (upscaler convention, same as rr/motion.hlsl
surface * pixel_scale and Streamline mvec_scale). Format is the
title's own, so binding is gated to float formats
(R16G16/R32G32/RGBA16F/RGBA32F); anything else keeps
screen-space history.
Changes:
- Shader t4 = motion vectors; history_uv() reprojects every
  history sample (low/mid low-passes, detail stored ratio+luma)
  by mv * mv_scale * LARP_NR_REPROJECT. Validity fades all
  correction out for non-finite vectors, displacement >~0.15-0.25
  screen, or off-screen landing (disocclusion passes current
  frame through).
- LARP_NR_REPROJECT (0-1; compat default 1, else 0; 0 = v12
  screen-space history A/B). Constants 17 -> 20 words
  (mv_scale, reproject); descriptors 5 SRV + 1 UAV per pass,
  VIEWS_PER_FRAME 15 -> 18, slots +0/+6/+12. Manifest both
  lists register the env; compat log prints reproject.
- Detail motion gate now compares shown luma against the
  reprojected stored luma (same surface), so aligned detail
  stays slew-limited instead of releasing.
Test: same bat (freeze 0) strength 60/detail 75/local 75 4x;
log reproject 1. A/B bat LARP_NR_REPROJECT=0. Watch: ghosting
behind turns/pans, disocclusion edges, flicker return.

## v14 (2026-12-28): motion-adaptive history release
Hardware v13 (strength 100%, detail/local_tone high, 4x, ~28.5
real fps, Native/draw 150%/BVH high/reflection ultra): log
reproject 1, divisor 64, blend 0.8 clamp 0.01 detail 0.02
freeze 0 -- ghosting still severe, and the symptom is the
WHOLE SCREEN dragging, not only character/object edges; none
with NR off. Whole-screen drag points at the low-frequency
correction field itself lagging camera motion (or reprojection
not actually sampling / wrong direction or scale), not at
per-object detail. v14 covers both, in that priority order.

1. MV binding/direction/scale check (first priority). The v13
log only proved the reproject amount was passed; a format the
gate rejected would silently keep screen-space history and
look identical. v14 logs once per distinct guide shape:
"history reprojection guides" with vectors_format,
vectors_texture, vectors_region, vectors_scale (raw),
mv_uv_scale (derived), vectors_bound, reproject,
motion_release, depth_format/texture/inverted.
vectors_bound=false means screen-space history -- report the
format code (float formats that bind: 2 R32G32B32A32_FLOAT,
10 R16G16B16A16_FLOAT, 16 R32G32_FLOAT, 34 R16G16_FLOAT).
Scale sanity: vectors_scale ~[2560,1440] means raw vectors
are UV; ~[1,1] means raw pixels; a negative component means
the sign lives in the scale. Source evidence for direction:
raw * vectors_scale = pixels toward the previous frame is
the upscaler convention the guides already carry (Streamline
mvec_scale in dlssfg.rs divides the same scale by the vectors
size; NGX MVecScale is set from the same values in nr.rs).
That is convention evidence, not hardware proof for this
title: LARP_NR_REPROJECT=-1 now flips the displacement as a
diagnostic. If -1 drags less than 1 (with vectors_bound
true), the direction assumption is wrong for this title.
2. Motion-adaptive release (the frozen-field fix). Divisor 64
makes every slew negligible per real frame (clamp effective
0.000156, blend 0.9969, detail 0.00031, mid 0.000156 at the
bat values): at 28 fps the field needs seconds to converge,
so any reprojection error (half-res vectors, jitter,
disocclusion, skinning) smears a full-strength stale field.
Static pixels keep divisor-64 stability (that is what killed
flicker/overlay jump). A pixel that plainly moved releases:
release = steepen(max(smoothstep(1,6,disp_px),
smoothstep(0.05,0.20,shown-luma disagreement at the
reprojected landing), 1-valid)) * LARP_NR_MOTION_RELEASE,
steepen = smoothstep(0.1,0.55) so moved pixels' history
weight goes to zero, not halfway. Aggressive default per
Blake (kill the drag first, flicker risk second; static
pixels keep divisor-64 stability as the flicker backstop;
MOTION_RELEASE=1 is the aggressive tier, lower it to A/B).
Mid/detail bands release fully (weight to 0, slew widened to
0.2 / limit 1, correction faded to current frame). The LOW
band releases 0.85x for plain motion and fully under
camera-scale displacement (disp 6->20px), slew widened to
0.25, because the whole-screen drag is this band lagging
the camera.
3. Depth occlusion: not bound. The depth copy keeps the
title's format (may be a D-format, not SRV-readable as-is)
and there is no previous-frame depth stored to compare
against; binding it safely needs a descriptor expansion and
a depth history surface. Occlusion instead uses the
reprojected shown-luma disagreement + MV magnitude + invalid
landing, which cover revealed surfaces. Depth format/size
are logged for a future version.
- LARP_NR_MOTION_RELEASE (0-1; compat default 1, else 0;
0 = v13 behaviour). Constants 20 -> 21 words
(g_motion_release); manifest both lists register the env;
compat log prints motion release; parse unit test. No extra
passes or surfaces; one extra history-alpha sample per pixel
in resolve/copy. DXC cs_6_0 + cs_5_1 (transfer.hlsl prefix)
pass; Rust not compiled on the VM (desktop cargo build).
Test (strength 100, detail/local_tone high, 4x, same scene,
camera pan/turn + character movement; full launcher close
between bat changes):
  a) defaults (MOTION_RELEASE=1, REPROJECT=1): check log
     "motion release 1" and the guides line vectors_bound.
  b) LARP_NR_MOTION_RELEASE=0: v13 behaviour, drag baseline.
  c) LARP_NR_REPROJECT=0 (release still 1): luma-only
     release, no reprojection -- separates the two fixes.
  d) only if (a) still drags and vectors_bound=true:
     LARP_NR_REPROJECT=-1 direction diagnostic.
Watch: whole-screen drag in pan/turn, static flicker return,
brightness pulse during pan (low band releasing), interior/
exterior lighting follow. If pan pulse appears but drag is
gone, MOTION_RELEASE=0.5 is the knob, not strength.

## v15 (2026-12-28): release-signal dead zone + EMA (static flicker fix)
Hardware evidence (v14, strength 100, motion release 1,
vectors_bound=true format 34 scale 1,1, 22-31 real fps):
whole-screen drag GONE, but flicker returned, standing still
included; v13 was steady static. Conclusion: the release
signal itself toggled -- v14 triggered from 1px displacement /
0.05 luma disagreement and steepened (smoothstep 0.1-0.55), so
MV jitter, animated detail, dark-area luma noise (moved
denominator +0.05: luma 0.01 vs 0.02 already reads 0.14) and
the screen-edge valid fade flipped static pixels' history
weight frame to frame. Not a strength problem; release
strength unchanged in v15.
Changes (shader + log line; no new surfaces/descriptors,
Constants still 21 words):
1. Strict static dead zone: mv smoothstep(2.5, 9, disp)
   (disp normalized to 2560-wide), luma smoothstep(0.12, 0.32,
   moved) with denominator +0.10 and an absolute-diff gate
   smoothstep(0.015, 0.06); invalid landing only counts scaled
   by the same motion ramp (static screen edges no longer
   release). Steepen gentled to smoothstep(0.2, 0.7).
2. Release amount temporally smoothed, asymmetric EMA
   (attack 0.8 / decay 0.15 per real frame), stored packed in
   the history alpha: alpha = level + min(luma, 0.999), level
   0-8 (release/8) in the half-float surface, read back with
   nearest Load (never filtered). Cost: luma precision ~0.008
   while fully released (gate irrelevant then), full precision
   at release 0; release-off alpha is plain luma as before.
   One-frame spikes cannot toggle the correction; re-engage
   after motion is gradual (~0.2s at 28fps).
3. Low (lighting) band: object-scale motion releases 0.35x
   (was 0.85x), camera-scale (disp 6->20px) still full, so a
   pan still cannot drag but object motion / signal noise
   cannot pulse whole-screen lighting. Static = divisor-64.
   Mid/detail release unchanged from v14.
Log: compat line now prints "motion release {} (v15 deadzone
2.5px, release EMA 0.8/0.15)". MOTION_RELEASE default still 1;
0.5/0 A/B unchanged. DXC cs_6_0 + cs_5_1 pass; git diff
--check, patch reverse-apply and clean-HEAD apply-check pass.
Rust not compiled on the VM (desktop cargo build). Guess vs
evidence: thresholds are reasoned from v14 signal ranges, not
measured distributions -- if static flicker persists, the
next knob is the dead-zone width, not strength; if slow
character motion ghosts at edges, narrow it.
Test (strength 100, 4x, same scene; full launcher close
between bat changes):
  a) defaults (MOTION_RELEASE=1): stand still 30s (flicker?),
     then pan/turn + character movement (drag back?).
  b) MOTION_RELEASE=0.5: only if (a) still flickers static.
  c) MOTION_RELEASE=0: v13 baseline sanity.
Watch: static flicker, pan drag, brightness pulse on pan
start/stop (EMA re-engage), screen-edge behaviour.

## v16 (2026-12-28): release decay fixed point (static flicker root cause)
Hardware evidence: v15 release=1 no ghosting, still flickers;
v15 release=0.5 still flickers. Not a strength problem.
Root cause (arithmetic, verified by enumerating levels):
v15 decay EMA 0.15 composed with the 9-level round()
quantization in encode_history_alpha has fixed points.
Level 3 (0.375) decays to 0.319, which rounds back to
level 3; levels 1-2 are also fixed, levels 4-8 decay down
to 3 and stop. So once any motion triggered a release,
static pixels stayed at 0.375 release forever -- at
MOTION_RELEASE=0.5 too (max level 4 decays to the same
level 3), exactly matching "0.5 still flickers". At 0.375
release the bands' trust/slew are partly open, so the
correction follows the model's per-real-frame noise again:
the FG pulse divisor-64 had killed in v13. The alpha luma
precision at level 3 (~0.002 half spacing) is not the issue;
the stuck release amount is. Dead zone width and attack
rate were not changed: with decay reaching exact 0, static
pixels return fully to v13 behaviour, which hardware proved
steady.
Also found: v15 notes said low band object release 0.35x,
but the shipped shader still had v14's 0.85x. v16 lands 0.35.
Changes (shader + log line; no new surfaces/descriptors,
Constants still 21 words):
1. Decay linear: one stored level (0.125) per real frame
   toward raw, exact 0 within 8 frames (~0.3s at 28fps).
   Attack unchanged (EMA 0.8).
2. Raw deadband: raw < 0.15 snaps to 0, so sub-level noise
   cannot hold a partial release.
3. Low band object-scale release 0.85x -> 0.35x as intended
   in v15; camera-scale (6->20px) still full.
Log: "motion release {} (v16 deadzone 2.5px, attack 0.8,
linear decay 1 level/frame to exact 0, low band object
0.35x)". MOTION_RELEASE default 1; 0.5/0 A/B unchanged.
DXC cs_6_0 + cs_5_1 pass; git diff --check, patch
reverse-apply and clean-HEAD apply-check pass. Rust not
compiled on the VM. Guess vs evidence: the fixed point is
proven arithmetic and explains both strengths flickering;
that 0.375 residual release is the visible flicker (vs some
second mechanism) is inference from v13-steady/v14-v15-
flicker. If static still flickers on v16, next suspects are
dead-zone penetration by animated detail (trees/water luma)
or the detail gate itself, not strength.
Test (strength 100, 4x, same scene; full launcher close
between bat changes):
  a) defaults (MOTION_RELEASE=1): move/pan first (trigger
     release), then stand still 30s -- flicker must die
     within ~0.3s of stopping and stay dead; then pan/turn
     + character movement (drag back? low band 0.35 check).
  b) MOTION_RELEASE=0: v13 baseline sanity (steady static,
     ghosting expected).
Watch: flicker decay after stopping, pan drag, brightness
step during the 8-frame re-engage.

## v17 (2026-12-28): per-band release ceilings (motion flicker)
Hardware evidence: v16 release=1, intensity 1.0 -- standing
still flicker faint, moving flickers, no ghosting. Reasoning:
in sustained motion the release amount sits at 1, so motion
flicker is not signal toggling (that was v14/v15 static). Full
release hands the real frame back to the model's per-frame
noise while generated frames carry no NR correction step: the
FG pulse in motion. v13 was steady because the divisor-64
field barely changed per real frame; it ghosted because it
also barely tracked. The middle ground is per-band ceilings:
every band keeps some smoothing along the reprojected
trajectory, with slews that settle in 2-4 real frames instead
of seconds.
Changes (shader + log line; no new surfaces/descriptors,
Constants still 21 words):
1. Lighting band release ceiling: object-scale 0.25x,
   camera-scale (6->20px) at most 0.6x, never full; slew
   widened to 0.12 log units (was 0.25 at full release).
2. Mid band ceiling 0.8, slew widened to 0.08 (was full
   release, slew 0.2).
3. Detail slew cap 0.2 log units at full release (was fully
   open, limit 1.0).
4. Attack rate-limited +0.34/frame (full in ~3 real frames)
   instead of EMA 0.8 (0 -> 0.8 in one frame, a correction
   step at motion onset). Linear decay to exact 0 unchanged;
   spatial smoothing cannot resurrect the v15 fixed point
   (smoothed prev <= max neighbour level, decay subtracts a
   full level before quantization).
5. Stored release amount spatially smoothed (centre x2 +
   4 taps at +-4px) before attack/decay, so the release map
   itself does not shimmer with MV/luma noise. Luma unsmoothed.
Log: "motion release {} (v17 deadzone 2.5px, attack
+0.34/frame, linear decay to exact 0, band ceilings low
0.6/mid 0.8/detail slew 0.2, release spatially smoothed)".
MOTION_RELEASE default 1; 0.5/0 A/B unchanged; strength
untouched. DXC cs_6_0 + cs_5_1 pass; git diff --check, patch
reverse-apply and clean-HEAD apply-check pass. Rust not
compiled on the VM. Guess vs evidence: the FG-pulse-in-motion
mechanism is inference from v13-steady/v16-motion-flicker and
the release amount being saturated in sustained motion; the
ceiling values are reasoned (settle 2-4 frames), not measured.
If motion flicker persists, lower ceilings; if pan drag or
edge ghosting returns, raise the specific band that drags.
Test (strength 100, 4x, same scene; full launcher close
between bat changes):
  a) defaults (MOTION_RELEASE=1): stand still (flicker?),
     steady pan/turn (flicker vs v16), character movement
     (ghosting back?).
  b) MOTION_RELEASE=0.5: ceilings scale down; flicker should
     drop further if the mechanism is right, watch drag.
  c) MOTION_RELEASE=0: v13 baseline sanity.
Watch: motion-onset brightness step (attack limit), pan
lighting lag (low ceiling), detail smear on fast objects
(detail cap).

## v18: camera release raised + shadow-edge halo fade
Hardware v17 (2026-12-28, release=1, intensity 1.0): turning
the view in place ghosts; slight flicker remains (lighter
than v16 motion flicker); yellow-white rim along the
character shadow contour on beach daylight, present static.
Diagnosis: v17 ceilings (low camera 0.6, mid 0.8, detail
slew 0.2, attack +0.34) leave the correction field behind
whole-screen displacement. Rim: stabilized low/mid ratio
field low-passed across the shadow boundary (radii
0.04/0.008 width); bright-side correction leaks onto the
rim and slew/dead zone stop it converging away -- static
too, so not a release-lag artefact.
Changes (shader + log line; no new surface/descriptor):
1. Camera-scale displacement (6->20px smoothstep, 2560-
   normalized) raises ceilings toward v16 but not all the
   way, to keep flicker below v16: low 0.25 object /
   0.85 camera, slew 0.12->0.18; mid 0.8/0.9, slew
   0.08->0.14; detail slew 0.2 object / 0.5 camera.
   Object motion keeps v17 ceilings.
2. Attack +0.34 object / +0.6 camera per real frame.
3. Edge fade: shown-luma gradient at mid-band scale
   (4 taps +-0.008 width vs centre, log ratio); correction
   (low+mid) faded out smoothstep(0.30,0.70) at strong
   edges, handing rim pixels to the current frame. If the
   rim is the model's own local-tone halo, this will not
   remove it -- that is the A/B discriminator.
Log prints v18 parameters. MOTION_RELEASE default 1,
0.5/0 A/B unchanged; strength untouched.
DXC cs_6_0 + cs_5_1 pass; git diff --check, patch reverse
+ clean-HEAD apply-check pass (see build report). Rust not
compiled on VM. Ceiling values reasoned, not measured.
Test: stand + turn view (ghost gone?), steady pan
(flicker vs v17/v16), shadow rim on beach (gone?),
character movement ghosting.

## v19: speed-tiered release (fast object opens mid/detail only)
Hardware: v16 full release no ghosting, motion/fight flicker;
v17 caps ghosted view turn, slight flicker, shadow rim;
v18 camera raise: sprint occasional flicker, character
double image back. Global ceiling moves oscillate, so v19
tiers by displacement speed (2560-normalized px/real frame):
very fast (>18->40px smoothstep: sprint/fight limbs) opens
mid ceiling to 1.0 (slew 0.20), detail slew to 1.0, attack
+1.0/frame -- silhouette ghosting lives in mid/detail.
Low (lighting) band keeps v18 ceilings (0.25 object/0.85
camera, slew 0.12/0.18): whole-screen brightness pulse is
the low band stepping against generated frames, so it is
not opened further. Mid-speed and camera turn keep v18;
edge fade (shadow rim) retained, v18 rim result unknown.
Log prints v19 parameters. MOTION_RELEASE default 1,
0.5/0 A/B unchanged; strength untouched.
DXC cs_6_0 + cs_5_1 pass; git diff --check, patch reverse
+ clean-HEAD apply-check pass. Rust not compiled on VM.
Tier thresholds reasoned, not measured.
Test: sprint double image/flicker, fight flicker, view-turn
ghosting, static flicker, shadow rim.

## v20: flicker-only (low-band time constant + static residual)
Hardware v19: only flicker remains, all scenes (static,
view turn, sprint, fight), lighter than v18; ghosting and
shadow rim gone. Static flicker means a residual release
path at rest: animated luma (trees/water/idle) triggered
luma_release with near-zero MV. v20: (1) luma-only release
gated by displacement smoothstep(0.8,2.5px) -- at disp ~0
reprojected history is exact, holding cannot ghost;
raw deadband 0.15->0.22. (2) Low band object ceiling
0.25->0.15, slew 0.12->0.07; camera ceiling stays 0.85
(v17 0.6 ghosted turn), slew 0.18->0.13. (3) Mid object
ceiling 0.8->0.7, slew 0.08->0.06; camera/fast mid and
fast detail fully open unchanged (ghosting just cleared).
Theoretical floor: generated frames carry no NR correction
step, so any per-real-frame correction change pulses at
the real-frame rate under 4x; v20 only slows that change.
A residual faint pulse in fast motion may be irreducible
without per-generated-frame correction (no hook exists).
Log prints v20 parameters. MOTION_RELEASE A/B unchanged.
DXC cs_6_0 + cs_5_1 pass; git diff --check, patch reverse
+ clean-HEAD apply-check pass. Rust not compiled on VM.
Test: static 30s, view turn, sprint, fight -- flicker
degree each; ghosting must stay gone.

## v21: amplitude decoupling (release modulated correction strength)
Hardware: v20 release 0.5 accepted 22:05, later scene flicker
intolerable; release 0.25 + DETAIL 0.01 + RATIO 0.005 still
flickered (23:24), no ghosting. Root cause in temporal_factor:
the applied low/mid correction was multiplied by (1 - rel) /
(1 - rel_mid), so release controlled not only how fast the
stored field tracks but the STRENGTH of correction applied:
object motion ~96% of the field, camera motion ~79% at
release 0.25 (85% vs 15% at release 1). MV/cam noise toggling
rel therefore modulated correction amplitude per real frame --
flicker even with a perfectly steady stored field, and why
lowering release/slews (v17-v20) only lightened it.
Changes (shader + log line; no new surface/descriptor):
1. Remove (1 - rel) and (1 - rel_mid) from applied low/mid
   correction. Release now only sets target blend + slew
   (field tracking speed); applied correction is always the
   full stabilized field.
2. Motion slews halved: low 0.07/0.13 -> 0.035/0.065,
   mid 0.06/0.14/0.20 -> 0.03/0.07/0.10, detail
   0.2/0.5/1.0 -> 0.10/0.25/0.5. Tracking settles in
   ~4-8 real frames; full-amplitude converging field is
   ordinary temporal smoothing, not a strength pulse.
Risk: stale field at full amplitude during convergence =
ghosting/halo return, esp. view turn (cam rel was suppressing
it). Counterweights: reprojection, release-accelerated target
blend. If ghosting returns but flicker dies, next step is
partial decoupling (e.g. amplitude floor 0.85), not re-adding
full (1 - rel). Bat: keep MOTION_RELEASE=0.5 for A/B vs
accepted v20 (0.25 also fine); DETAIL/RATIO back to
0.02/0.01 optional. DXC cs_6_0 + cs_5_1 pass; git diff
--check, clean-HEAD patch apply-check pass. Rust not compiled
on VM.
Test: same flicker scene first, then view turn, sprint,
fight, shadow rim -- flicker degree + ghosting each.

## v22: long-tau field update
Hardware: v21 still flickered, no ghosting (23:52). Amplitude
decoupling was not the (only) pulse; the field update itself
steps: low/mid delta was ~26% of (current-history) per real
frame, slew cap 0.035-0.065 log units. v22: low/mid delta
x0.12 (settle ~30+ real frames, ~1.2s at 25fps), motion
slews ~9x down low 0.004/0.008, mid 0.004/0.008, detail
0.015/0.03 (static detail limit x0.25). Fast tier kept wide
for ghost guard: mid 0.06 no tau cut, detail 0.35.
Reprojection carries the slow field with the picture;
lighting-scale breaks hand back via disagreement trust fade.
Risk: lighting lag ~1s after scene/lighting change, possible
stale-field halo in sustained pan. Bat unchanged
(MOTION_RELEASE=0.5). DXC cs_6_0+cs_5_1 pass, diff-check pass.

## v23: disagreement-adaptive tau
Hardware: v22 flickered on game entry and fast terrain
change, driving objects dragged (00:21). Long tau is right
where history agrees, wrong where it describes another
lighting state. v23: per-pixel adapt from disagreement.
Low smoothstep(0.08,0.35): tau 0.12->1, slew 0.004/0.008
->0.035/0.065, plus speed tier (10-28px) slew 0.06.
Mid smoothstep(0.05,0.25): tau->1, slew->0.03/0.06,
fast 0.06->0.10. Detail smoothstep(0.10,0.40): slew
0.015/0.03->0.10/0.25, fast 0.35->0.5. Agreed pixels
keep v22 long tau; amplitude decoupled. DXC cs_6_0 +
cs_5_1 pass, diff-check pass. Bat unchanged.

## v24: disocclusion / sky streak fade
Hardware v23 screenshot: vertical streaks in sky while driving
(stale pole/building correction in disoccluded sky; sky MV ~0
vs fast foreground, wide low/mid low-passes smear it). v24
occlusion_fade: MV spatial discontinuity (centre vs +-8px,
smoothstep 5-14px) and/or reprojected-landing luma
disagreement while moving multiply `valid` -> applied
correction hands back to current frame and history write
reseeds from current ratio. Motion/discontinuity gated, so
static = v23 exactly. Rest of v23 adaptive tau unchanged.
DXC cs_6_0 + cs_5_1 pass, diff-check pass. Bat unchanged.
Test: drive same street (sky streaks gone?), indoor/entry
flicker report still pending from v23.

## v25: sky / far-field ghost reset
Hardware v24 screenshot (01:16, riding, overcast): whole building
silhouettes ghosted in sky. v24 +-8px MV discontinuity missed sky
interiors far from boundaries; sky MV ~0 keeps stale correction
screen-locked while world moves. v25 occlusion_fade: multi-scale
MV taps +-8/32/64px, disc threshold 5-14 -> 2.5-7px, luma moved
thresholds 0.08-0.30/0.18-0.45 -> 0.04-0.15/0.10-0.30, plus
far_field term: locally uniform (shown-luma gradient +-16px
<0.015-0.06) pixel whose displacement is far below neighbourhood
max motion (diff 4-12px, neigh 6-14px) fades correction to
current frame + history reseeds from current ratio, regardless of
landing agreement. Uniform foreground moving with neighbourhood
untouched; static (neigh motion ~0) = v23 exactly, no new static
flicker path. DXC cs_6_0 + cs_5_1 pass, diff-check pass. Bat
unchanged. Test: ride/drive same overcast street (sky ghosts
gone?), static/indoor flicker unchanged, uniform wall pan.

## v26: sky kill (unconditional bright-sky handback)
Hardware v25 screenshot (01:26, slow golf cart, bright cloudy
sky): vertical streaks upper-left sky still. Slow vehicle ->
neighbourhood motion under far-field gate; cloud texture ->
absolute grad over uniform threshold. v26: sky term in
occlusion_fade with no MV dependence: shown_luma
smoothstep(0.28,0.50) * relative-gradient uniform
(1-smoothstep(0.10,0.30, grad/(luma+0.08))) * upper frame
(1-smoothstep(0.35,0.55,uv.y)) -> correction = current frame,
history reseeds current ratio. Sky ratio smooth, no pulse;
ground/lower/textured keeps stabilization. Far-field gates
also lowered: neigh 6-14->3-8px, diff 4-12->2-6px, uniform
grad 0.015-0.06->0.03-0.12. DXC cs_6_0+cs_5_1 pass (with
transfer.hlsl prelude), diff-check pass. Bat unchanged.
Test: same bright-sky street slow drive (streaks gone?),
static sky flicker, ground NR unchanged.

## v27: dual-zone temporal partition
Blake asked for neither flicker nor ghosting. v21-v26: one
global time constant trades one for the other. v27 partitions
per pixel: static/slow zone near-locked (tau 0.04, slew
0.0015 log/frame low/mid, detail limit x0.10) = no visible
per-real-frame change, no pulse, reprojection exact at rest
so no ghost; motion/occlusion/sky zone current-frame
passthrough (tau 1, slew 0.35, detail limit 1.0, field =
current, history reseeds) = nothing stale to drag. Zone from
release amount (dead zone + attack limit + linear decay to
exact 0 + spatial smoothing = temporal hysteresis + spatial
feather) via smoothstep(0.20,0.70), plus occlusion/sky valid
handback (v26 sky kill retained). Disagreement opens static
zone only at lighting-break scale (low 0.35-0.90, mid
0.30-0.80, detail 0.35-0.90), ending entry/terrain flicker
from v23 adapt. Honest floor: generated frames carry no NR
correction step, no per-generated-frame hook exists; sustained
fast motion passthrough presents raw model noise on real
frames, motion masking hides most, zero fast-motion flicker
not claimable. DXC cs_6_0 + cs_5_1 pass, diff-check pass.
Bat unchanged. Test: static/indoor 30s, entry, slow drive
bright sky, fast drive/fight, view turn; log v27 dual-zone.

## v28: indoor / cutscene / fast-camera flicker
Hardware v27: no ghosting, driving no flicker, entry slight
flash; indoor, story cutscenes, fast camera turn flicker
(02:10-02:34). Those are partial-release zones toggling into
passthrough (raw model noise pulse) + low-light disagreement
opening adapt. v28: zone smoothstep 0.20-0.70 -> 0.45-0.90,
fast disp tier 18-40 -> 28-55px (reprojection carries locked
field through fast cam), static tau 0.04->0.015, slew
0.0015->0.0006, detail static x0.10->x0.04, disagreement
adapt thresholds raised (low 0.55-1.10, mid 0.50-1.00,
detail 0.55-1.10), indoor low-light adapt clamp x(1-0.7*dark).
Occlusion/sky valid passthrough retained = no ghosting path
unchanged. DXC cs_6_0 + cs_5_1 pass, diff-check pass.
Test: indoor, cutscene, fast turn, driving ghost check.

## v29: frozen static field + indoor amplitude cap
Hardware v28: indoor still flickers, outdoor occasionally, no
ghosting. v29: static tau 0.015->0.002, slew 0.0006->0.00005
(field frozen at rest), detail static x0.04->x0.01, unfreeze
only on lighting-state break (disagree low/detail 0.85-1.40,
mid 0.80-1.30), zone hysteresis widened smoothstep
0.60-0.98, fast disp 40-70px, indoor/low-light correction
amplitude cap x0.55 (low+mid, smooth by luma), indoor adapt
clamp x(1-0.85*dark) both bands. Motion/occlusion/sky
passthrough retained = no ghosting, driving unchanged.
DXC cs_6_0 + cs_5_1 pass, diff-check pass. Bat unchanged.
Test: indoor, cutscene, outdoor static, driving ghost check;
log v29 frozen static.

## v30: fast-camera / cut / indoor-outdoor flicker
Hardware v29: fast view movement and camera cuts flicker,
indoor->outdoor flickers; no ghosting. v30: zone smoothstep
0.60-0.98 -> 0.75-1.0, fast disp tier 40-70 -> 90-140px
(reprojection carries frozen field through fast cam, no
passthrough raw-noise pulse), adapt fast-cam freeze
x(1-0.85*cam_fast*valid) low+mid, disagreement reseed capped
x0.25 (gradual convergence over ~10+ frames, not jump),
trust fades widened (low 0.45-0.9/1.2-2.0, mid 0.35-0.65/
1.0-1.6), dark ramp 0.01-0.10 -> 0.01-0.35 for gradual
indoor-outdoor amplitude. Occlusion/sky valid passthrough
retained = no ghosting. DXC cs_6_0 + cs_5_1 pass, diff-check
pass. Bat unchanged. Test: fast turn, cutscene cuts,
indoor->outdoor, driving ghost check; log v30.

## v31: lighting-jump gradual reseed
Hardware v30 video: shadow->sunlight camera cut and
indoor->outdoor cut whole-screen brightness jump flicker.
v31: disagreement adapt cap 0.25->0.08 low+mid (multi-frame
fade-in reseed), global correction slew cap 0.35->0.06
log/frame (driving speed x zone path restores 0.35 = no
ghosting/driving unchanged), trust fade widened low
1.2-2.0->1.6-2.6, mid 1.0-1.6->1.4-2.2. DXC cs_6_0+cs_5_1
pass, diff-check pass. Bat unchanged. Test: shadow->sun
cut, indoor->outdoor cut, driving ghost check; log v31
lighting-jump gradual reseed.

## v32: cut-ramp (no per-gen hook) — feasibility + longer ramp
Feasibility (honest): true per-generated-frame NR correction is
NOT possible in this architecture. Streamline's proxy swapchain
generates, presents and paces generated frames internally
(crates/larp-gpu/src/streamline.rs header: "generated, presented
and paced by Streamline itself... the layer has no pacing of its
own for them"); there is no surface hook per generated frame.
NR correction runs on the real frame before present; DLSS-G then
interpolates the already-corrected picture. Fixing generated
frames individually would mean replacing Streamline pacing —
crash risk, out of scope. So v32 is mitigation only: make the
real-frame correction ramp after a lighting cut much longer and
smoother so interpolated frames inherit a gentler transition.
Changes (shader.hlsl low+mid bands): disagreement adapt cap
0.08->0.02 (reseed spread over ~4x more real frames), low-band
brightness slew cap 0.06->0.015 log/frame, trust handback
widened (low 1.6/2.6->2.2/3.4, mid 1.4/2.2->1.9/2.9). Driving
path unchanged: zone/fast still open adapt fully and
speed x zone restores 0.35 slew = no ghosting change expected.
Trade-off: after a hard lighting cut the correction now takes
noticeably longer to fully settle (slow fade instead of jump).
DXC cs_6_0 + cs_5_1 pass, git diff --check pass. Bat unchanged.
Test: shadow->sun cut, indoor->outdoor cut, cutscene cuts,
driving ghost check; log "v32 cut-ramp (no per-gen hook)".
