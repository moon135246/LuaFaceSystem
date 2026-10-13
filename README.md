# LUA Face System

《怪物猎人：崛起》(Monster Hunter Rise) 的 [REFramework](https://github.com/praydog/REFramework) Lua 脚本。

**核心作用：把游戏内的表情映射到防具部件上。**

游戏把眨眼、眉毛、口型等表情做成面部关节的位移，但这些关节在角色自带的脸上；穿上防具后脸部由防具部件呈现，表情就丢了。这个脚本把表情关节的位移读出来，按骨名一一对应写到防具部件（`face_base`）的骨骼上，于是穿着防具时脸也能正常做表情。

- 当前版本：**v1.1.0**（配置版本 18）
- 依赖：REFramework（含 Lua API）
- 环境：怪物猎人：崛起

## 功能

| 功能 | 说明 |
| --- | --- |
| 自动匹配目标 | `target_match = auto` 在装备部件里挑脸骨最多的那个作为写入目标，无需手填部件名 |
| 位移增量映射 | 以引擎静止位（`get_BaseLocalPosition`，取不到则退回首帧快照）为基准，只写入变化量，避免表情静止时脸被推偏 |
| 幅度倍率 | 眨眼 / 眉毛 / 表情三组各自乘倍率，0.2 一档，范围 0.0–5.0，默认都是 2.0（把原版表情放大一倍） |
| 材质级隐藏 | 可隐藏游戏原版脸、头发，解决穿防具时的穿帮 |
| 多角色 | 本地角色、联机队友、存档预览、过场角色分别收集与分析；联机队友可单独关掉 |
| 性能控制 | 分帧预算（每轮最多重分析 1 个角色）、安静关节按角色类别回看（本地/过场/预览每 3 帧，队友每 15 帧）、队友部件签名轮询（每 5 帧只查 1 个） |
| 自保护 | 写入失败会暂停若干帧后重扫；连续失败过多自动停止施加，面板上可「恢复施加」 |
| 诊断 | 分相位性能统计（帧均 / 峰值 / 次数 / 引擎调用数）、结构诊断报告 `probe_report.json` |

## 安装

1. 确认游戏目录里已经装好 REFramework。
2. 把本仓库 `LuaFaceSystem/reframework` 里的内容复制进游戏目录的 `reframework` 文件夹（合并），完成后应有：

   ```
   <游戏目录>/reframework/autorun/LuaFaceSystem.lua
   <游戏目录>/reframework/data/LUAFaceSystem/face_config.json
   ```

3. 进游戏，在 REFramework 菜单的 **Script Generated UI** 里展开 `LUA Face System`。

`face_config.json` 首次运行会自动生成，仓库里带的是默认值；如果 `data/LUAFaceSystem/` 写不进去，脚本会退到 `data/` 根目录并在日志里提示实际路径。

## 配置项

在 REFramework 面板里改完点「保存配置」即可写回 `face_config.json`；也可以直接改文件后点「读取配置」。

| 键 | 默认 | 说明 |
| --- | --- | --- |
| `config_version` | 18 | 配置版本。比脚本低时自动升级，旧配置备份为 `face_config.old.json` |
| `target_match` | `"auto"` | 写入目标的选择方式，`auto` = 自动挑脸骨最多的装备部件 |
| `joints` | `"expr"` | `expr` = 50 根表情骨（不含 Root / Spine_01 / Neck_00 / Head_00）；`all` = 54 根，含根链 |
| `write_pos_delta` | `true` | 写位移增量 |
| `write_rotation` | `false` | 是否同时写旋转（默认关闭） |
| `write_every_frame` | `true` | `true` 每帧都写；`false` 只在数值变化时写（省开销，但外部改写时可能被拉回去） |
| `scale_blink` | `2.0` | 眨眼幅度倍率 |
| `scale_brow` | `2.0` | 眉毛幅度倍率 |
| `scale_expr` | `2.0` | 其他表情幅度倍率 |
| `hide_face` | `false` | 材质级隐藏游戏原版脸 |
| `hide_hair` | `false` | 材质级隐藏头发 |
| `rescan_interval` | `120` | 定时刷新间隔（帧）。设为 0 可关闭定时刷新 |
| `enable_multiplayer` | `true` | 是否处理联机队友（其他玩家） |
| `miss_ttl` | `3.0` | 没能分析出脸的角色，多少秒后重试一次 |
| `hit_ttl` | `10.0` | 分析成功后的缓存有效期（秒），期内且部件签名没变就沿用 |
| `log_stats` | `true` | 每约 5 秒打印一次开销统计，排错完可关 |
| `debug_structure` | `false` | 结构诊断输出，排错用，平时关 |

## 面板说明

- **启用**：总开关。
- **联机队友(其他玩家)**：只处理本地角色的开关。
- **眨眼/表情幅度**：三个倍率的滑条（本版 imgui 无 `slider_float` 时退化为 `+/-` 按钮）。
- **部件与状态**：当前角色数、映射成功数 / 总数、写入失败数、每个角色的源部件 → 目标部件映射、材质隐藏开关。
- **重新扫描** / **重新记录静止位**：换装备或表情静止位不对时使用。
- **保存配置** / **读取配置**：写回或重新载入 `face_config.json`。

## 排错

- 先看 REFramework 控制台里 `[LUA Face System]` 开头的日志；`log_stats = true` 会每约 5 秒给出各相位耗时。
- 表情幅度不对或脸偏了：点「重新记录静止位」。
- 换装备后没生效：点「重新扫描」。
- 需要上报问题时，开 `debug_structure = true` 复现一次，把 `reframework/data/LUAFaceSystem/probe_report.json` 和日志一起附上。

## 版本

- **v1.1.0**：本地 / 过场 / 预览角色的安静关节回看间隔改为 3 帧（响应优先，≈0.02–0.05 秒），并加入每轮重新分析的分帧预算。

## 目录结构

```
LuaFaceSystem/
└── reframework/
    ├── autorun/
    │   └── LuaFaceSystem.lua          # 脚本本体
    └── data/
        └── LUAFaceSystem/
            └── face_config.json       # 默认配置
```

## 许可

未指定许可证；作者保留全部权利。若要转载或再发布，请先联系作者。
