# RoomTwin — 主动式住宅与家具物理数字孪生系统 Technical Specification

**版本：** v0.3 · 2026-12-12  
**状态：** 核心架构定型基线（Ready for S0 implementation）  
**目标平台：** iPhone 16 Pro（iOS 27.2.1 真机）主力闭环；核心引擎跨平台兼容 macOS（Apple Silicon）可选离线重算与调试  
**当前工具链：** Xcode 26.6 / Swift 6.3.3 起步（后续通过 `xcodes` 升级以匹配 iOS 27.2.1 真机部署）  
**开发签名约束：** 个人免费版 Apple Developer 账号（通过不入库的 `Config/LocalSigning.xcconfig` 注入 Personal Team ID、证书与自定义 Bundle ID，默认如 `com.joey.roomtwin`，不依赖付费开发者专属 Entitlements）  
**语言：** 中文正文，英文技术名词及接口名

---

## 0. 文档约定与核心决策

- **MUST**：设计必须满足的约束；**SHOULD**：建议默认采用，实验可推翻；**MAY**：可选扩展。本文是设计规格，不是已有实现的声明。
- **核心优先级**：**互动式 UX 闭环优先**；**几何优先于色彩/主动光学**。首期围绕“采集 → 实时可见不确定性与未知区域 → 定向补拍/工具注入 → 秒级收敛反馈 → 编辑与排布碰撞”打通完整体验，色彩与主动光学在首期仅做硬件可行性探针并预留线性数据契约。
- **固定硬件与算力拓扑**：首期只针对 iPhone 16 Pro（A18 Pro）保证完整端侧闭环；核心算法与渲染采用跨平台 **Swift + 纯 Metal + C++20**，支持将项目包导出/通过 USB-C 外置 SSD 接入 Mac，使用同一套引擎做全局重算与验证实验。
- **纯 Metal 统一管线**：计算（视觉/对齐/高度场/碰撞/BRDF）与渲染（实时 Overlay、不确定性可视化、交互光栅、静止期硬件光追）全部统一在纯 Metal 管线上，不绕行 RealityKit，实现零拷贝直通与 iOS/macOS 复用。
- **Handheld-first（去支架化）**：所有核心功能默认支持纯手持完成；手机支架/三脚架仅为可选的高精度增强模式，不作为硬性前提。
- **Observation-first 与容量边界**：原始可得观测与派生模型分离，支持分层保留、容量预算、外置 USB-C SSD 归档与双端直读，不无限无压缩留存所有帧。

## 1. 产品目标及范围

### 1.1 产品愿景

将真实住宅、家具与照明环境转化为可持续精化、可互动编辑的物理数字孪生。用户能以极低心智负担获取可信尺寸，在真实空间中移动、旋转、组合、拆装家具，检查空间适配、碰撞与搬运路径，并在后续阶段预览不同光源、家具位置与房间中的自适应外观变化。

系统核心不是一次性生成视觉逼真的大 Mesh，而是构建**可编辑、可追溯、不确定性显性化、对真实环境变化免疫**的空间物理资产。模型允许局部不完整或处于多假设状态，不得以虚构几何冒充实测。

### 1.2 核心原则

| 原则                             | 设计含义                                                                    |
| -------------------------------- | --------------------------------------------------------------------------- |
| Interactive UX first             | 围绕“人机实时协同收敛”设计双速引擎，任何补拍或尺量都能快速呈现直观反馈      |
| Geometry before appearance       | 先打通几何精度、不确定性、未知/可变处理与排布碰撞闭环，再叠加上层材质与光照 |
| Human-in-the-loop & Personalised | 用户是主动测量资源；充分复用其自有文具、标记、光度参考与操作偏好            |
| Uncertainty-aware                | 保留误差、共享相关性、不可观测性、系统偏差与假设来源                        |
| Change-resilient                 | 现实中标记移动、开关门、窗帘变形不得导致定位或优化崩溃                      |
| Handheld-first                   | 默认纯手持可用，支架/外设仅作可选精度增益                                   |
| Spatial Focus & LOD              | 采集、视觉计算、解算、存储、渲染全链路按 Focus ROI 分级加速与降耗           |
| GPU-first, energy-aware          | Metal 承担高吞吐视觉与渲染，CPU FP64 保障稀疏优化数值稳健                   |
| Observation-first & Local-first  | 原始证据不可变，默认全本地运行，支持 USB-C 外置 SSD 迁移与跨 Mac 重算       |

### 1.3 初期非目标

不追求一次扫描即获全屋毫米级保证；不提供工程施工或安全认证；不假定可读取 LiDAR 原始 ToF/SPAD 数据；不在首期强求完美的可变物体运动学或软体物理仿真；不把 NeRF/3DGS 视觉效果等同于度量精度；不依赖云端服务、付费开发者专属云能力（如 iCloud Container）或其他型号手机。

## 2. 互动式几何 UX 闭环（最高优先级）

### 2.1 五大核心互动环路

#### 环路 1：快扫建骨架 + 实时“可信度透视”

- 端着 iPhone 16 Pro 快速扫描时，屏幕实时渲染正在成型的墙体与家具参数化骨架，而非只显示一团不可编辑的灰网格。
- 表面/边缘以视觉编码区分三种状态（不单靠颜色，结合线型与纹理）：
  - **实线/清晰面**：观测充分，不确定性已收敛至目标范围内；
  - **误差光带（误差条）**：已观测但误差仍大（如基线不足或白墙缺特征）；
  - **斜线半透明区**：未观测/推断区（柜子背面、贴墙侧面、顶面）或可变占位包络。
- 支持随时点选交互：**手动拆分/合并**黏连的墙体与家具，标记**镜面/透明玻璃**（立即屏蔽虚像/穿透深度），标记**可变/软性物体**。

#### 环路 2：任务聚焦 + 个性化行动建议

- 用户选择关注目标（特定尺寸、某条误差过大的边、某件家具，或具体决策如“柜子放入凹槽，容差 ±2mm”），锁定当前 **Focus ROI**。
- 系统结合用户已录入的个人工具库，按“预期信息增益 / 操作成本”给出可选行动卡片，由用户自由选择或跳过：
  - 贴便利贴或打印 AprilTag 后补拍特定视角；
  - 放上已建档的尺子/三角板/量角器拍一帧校准尺度与角度；
  - 移到待测平面正侧面拍一帧验证有无凸起/凹陷/把手；
  - 直接用卷尺/激光测距仪量取并手工录入数值（最快消除大尺度误差）；
  - 确认或切换某个未知面/可变物体的假设。

#### 环路 3：Overlay 容差靶区引导 + 自动采集 + 秒级正反馈

- **容差靶区（Capture Frustum Zone）**：Overlay 叠加目标物体半透明轮廓、方向指引与进度环。目标是具有合理角度/基线容差的区域，绝不要求严丝合缝卡点。
- **自动采集状态机**：`searching → aligning → stabilising → capturing → validating → accepted / retry`；随时支持手动快门、暂停或拒绝。
- **即时质检与秒级反馈**：GPU 实时监测 IMU 稳定度、清晰度、曝光与工具/标记可见性；全绿灯保持约 0.25s 自动触发高分辨率采集并给轻震动提示，使用实际曝光帧重检（不得用触发时刻位姿代替曝光位姿）。**1 秒内**通过增量快环刷新误差带并给出量化反馈（如：`已采纳，宽度误差 ±6.5mm → ±1.8mm`），若模糊或错配立即提示重试。
- **正侧面轮廓验证**：Overlay 画出目标平面的延伸基准线，引导用户退至正侧面使基准线收成直线后自动抓拍，当场在残差图上高亮凸起、把手或凹陷。

#### 环路 4：日常文具与个人工具“即放即认”

- 将已建档的直尺、三角板、量角器、AprilTag 或光度参考物放入场景，镜头扫过时 Overlay 实时框出工具并叠加刻度对齐线与识别尺寸，供用户肉眼当场确认无反光误识别；确认后尺度/角度约束立即注入并刷新误差带。

#### 环路 5：未知面/可变态编辑 + 不确定性实时排布

- 点选未知表面（如柜子背面），可一键切换：**默认平直贴墙 / 内凹 X mm / 凸出 X mm / 保持未知**，或移开补拍彻底转为实测。
- 点选可变物体（如门、抽屉），可切换当前假设状态（如关门 / 开门 90° / 扫掠包络）。
- 拖动家具试排布、检查开关门余量、模拟搬运过转角时，叠加显示 **Inner Bound（确定实心）** 与 **Outer Bound（半透明误差壳）**，输出四态判定：
  1. **确定可行**：误差壳无重叠；
  2. **确定冲突**：确定实心发生碰撞；
  3. **临界不确定**：实心不碰但误差壳重叠，提供一键跳转到最高收益复测动作；
  4. **未知/可变阻断**：涉及未观测表面或未确认可变态，不得给出确定性适配概率，直接引导确认假设或补拍。

### 2.2 精度研发目标（待实测校准，非保证）

局部表面偏差、绝对尺寸误差与 95% 置信区间经验覆盖率必须分开验证。

| 对象                  | 普通消费级扫描量级 |                   主动几何采集研发目标 |
| --------------------- | -----------------: | -------------------------------------: |
| 小型刚性零件/局部结构 |            5–20 mm |      0.1–1 mm（受控近距离 + 可靠参考） |
| 椅子、小桌            |           10–30 mm |                               0.5–3 mm |
| 大型柜子、床架        |           10–30 mm |                                 1–5 mm |
| 单房间主要尺寸        |           10–50 mm |                                3–10 mm |
| 全屋跨房间整体尺寸    |         30–100+ mm | 5–20 mm（配合激光测距/卷尺大尺度控制） |

## 3. 硬件、双轨采集与容错对齐

### 3.1 固定硬件与开发签名约束

- **硬件**：iPhone 16 Pro（A18 Pro、6 核 GPU 含硬件光追、16 核 ANE、48 MP 主摄与超广角、12 MP 5× 长焦、12 MP 前摄、后置 LiDAR、IMU、后置 Flash/Torch、120 Hz OLED、USB-C USB 3 标称 10 Gb/s）[R1]。实际可用分辨率、帧率、RAW/深度组合及外盘写速均须通过 P0 硬件探针写入设备专属 `DeviceCapabilityProfile`。
- **免费个人开发者账号约束**：
  - 本地真机构建使用用户自己的免费版 Apple Developer Personal Team ID 与本地签名证书，通过**不入库的本地配置文件（如 `Config/LocalSigning.xcconfig`）**注入（同时允许覆盖 Bundle ID 以保证个人账号下唯一性），严禁将个人 Team ID 或证书凭据提交至仓库；
  - 架构严禁依赖付费账号专属 Capabilities（如 iCloud Container、Push Notifications、App Groups 跨扩展共享等），完全契合 Local-first 与 Files/USB-C 外部授权目录方案；
  - 为应对免费签名 7 天重签周期，App 从 S0 起开启 `UIFileSharingEnabled` 与 `LSSupportsOpeningDocumentsInPlace`，确保 `Documents/` 中的项目数据在系统「文件」App 直接可见，并支持导出至外置 SSD，避免重签或重装丢失观测证据。

### 3.2 双轨采集后端（Handheld-first）

彻底解耦“实时低功耗交互引导”与“精密可控观测”，两套后端互斥切换并输出统一的 `Observation` 契约：

| 轨道              | 底层框架                                    | 职责                                                                                                               | 定位角色                                                     |
| ----------------- | ------------------------------------------- | ------------------------------------------------------------------------------------------------------------------ | ------------------------------------------------------------ |
| **A. 实时引导轨** | ARKit + `captureHighResolutionFrame()` [R2] | 快扫建骨架、30–60 fps Overlay 导航、常规补拍与自动抓拍                                                             | ARKit VIO 仅作低功耗实时导航与位姿**初值**，不做最终几何真值 |
| **B. 精密实验轨** | AVFoundation + CoreMotion [R3–R4]           | 锁定曝光/ISO/白平衡的线性 RAW（ProRAW/Bayer DNG）、未滤波 LiDAR、MultiCam 实测、Flash/Torch 短连拍、前摄+OLED 序列 | 脱离 ARKit 黑盒，完全掌控 ISP、深度过滤与光源时序            |

- Apple 公开的 LiDAR Depth Camera 输出为 RGB 与稀疏 ToF 融合结果；关闭 `isFilteringEnabled` / `isDepthDataFiltered` 仅减少部分滤波/填补，不是原始 SPAD 读数，严禁将同帧 RGB 与融合深度当作完全独立证据重复计权 [R3]。
- 所有精密模式默认支持 **Handheld-first**：通过短爆发连拍 + IMU 糊帧剔除 + Metal GPU 帧间单应/光流对齐稳住画面；支架仅作为可选的高精度增益模式。

### 3.3 跨会话、跨轨道容错对齐（Placement Epoch + 三级降级）

不得假设切换前后摄、切换 ARKit/AVFoundation 或隔天补拍时世界坐标系连续，也不得假设贴过的标签或放过的文具从未移动：

- **Placement Epoch（放置批次）**：每次摆放文具、贴便利贴或 AprilTag 属于独立 Epoch。跨会话默认不绑定旧世界坐标（除非用户明确确认该标记未动），但其**已知物理尺度与局部刚体约束依然完全有效**。
- **三级降级对齐策略（Registration Fallback Ladder）**：
  1. **自动静态重定位**：仅在未标记为可变/非刚体的静态锚点（墙角、门框、确认静止的标记与特征）上做 RANSAC 与残差门控校验；不达标绝不静默硬拼。
  2. **人机辅助对齐（用户接管）**：当自动失败或用户声明“Tag/工具已移动”时，同时提供两种交互并共享底层配准接口供实测迭代——优先使用**半透明叠图粗拖对齐 + 自动精配准**，并保留**点选 2–3 个稳定刚性特征点/墙角**作为备选。
  3. **独立子图（Submap）**：完全无法对齐或进入新区域时，允许从当前特征点开启独立子图独立完成高精度建模，待未来观测到重叠刚性结构时再桥接进主图。

### 3.4 坐标、重力锁定、时间与标定

- 内部几何统一 SI 单位（米、弧度），右手系世界 Y 向上，变换显式命名 `T_target_from_source`；UI 展示支持 mm/度。
- **4-DoF 重力锁定与独立重力修正开关**：借助 iPhone 高精度 IMU 重力向量，所有房间/子图以及半透明叠图重定位默认锁定水平面（4-DoF：平移 X/Y/Z + 绕竖轴 Yaw 旋转，Pitch/Roll 仅作微小残差优化）。同时提供独立的**「重力向量修正开关」**——开启后仅专门修正重力方向（Pitch/Roll，例如借助物理水平尺、已知水平面或手工微调校正 IMU 偏差/地面倾斜），与日常 4-DoF 拖动严格解耦。
- 时间系统以单调时钟为主记录曝光区间、IMU 时间戳、同步偏差与 Rolling Shutter，另存 UTC 用于跨会话追溯。
- 每台设备维护版本化标定记录（内参、畸变、对焦相关变化、外参、LiDAR 距离/材质噪声模型、屏幕/闪光灯与相机几何及光度响应），历史标定永不覆盖。

## 4. 个人工具库与 Human-in-the-loop

### 4.1 统一 PersonalMeasurementToolkit（几何 + 泛化光度参考）

按需录入、拍照建档、长期复用，支持同类多件实物独立建档：

| 工具类别           | 示例                                                                  | 约束能力                                            | 关键建模要点                                                                                             |
| ------------------ | --------------------------------------------------------------------- | --------------------------------------------------- | -------------------------------------------------------------------------------------------------------- |
| 线性/角度文具      | 钢尺、卷尺、塑料直尺、45°/30°/60° 三角板、量角器                      | 绝对尺度、共线、已知角度、二维 Homography           | 记录实际测量边长、制造公差、材质（透明/反光）及**板厚引起的视差偏移**                                    |
| 视觉定位标记       | 家用打印 AprilTag/ArUco、编号便利贴、方格纸                           | 唯一 ID、亚像素角点、无纹理墙面特征锚点             | 记录打印实际缩放实测值、Placement Epoch；便利贴默认无绝对尺寸                                            |
| 大尺度量具         | 卷尺、蓝牙/手持激光测距仪                                             | 全屋及大件家具最高权威绝对距离约束                  | 显式定义测量端点（内净宽/外包宽）与仪器误差                                                              |
| 泛化光度参考       | 标准 18% 灰卡、色卡、**A4 白纸、哑光黑纸/黑布、用户自备纯色哑光材料** | 相对白平衡、黑电平、线性度校验、相对/绝对反射率基准 | 允许用户输入具体材质与标称反射率，区分 `CalibratedReference` 与 `ApproxMaterialPrior` 并携带对应不确定度 |
| 可选辅助光源与支架 | 手机 Flash/Torch、OLED、家用手电筒/台灯、普通手机支架                 | 主动照明、解耦入射角、长序列稳拍                    | 记录光源特性；支架仅为可选增益                                                                           |

- **文具识别与 GPU Direct Alignment**：针对塑料尺反光与细刻度易失效问题，建档时生成该件实物的参数化模板；实拍时先粗定位，再在 Metal GPU 上做边缘梯度与刻度周期的亚像素直接对齐（Direct Alignment），平均单点噪声并扣除厚度偏移。
- **尺度依赖图（Scale Provenance Graph）**：支持用钢尺交叉校准三角板或打印的 AprilTag，但必须在依赖图中记录共享尺度来源——同源校准出的多个工具不得在 Factor Graph 中当作独立尺度证据重复降低方差。

### 4.2 MeasurementProfile

本地维护用户已有工具列表、常用精度档位、对补拍/贴标签/量尺的成本权重偏好及历史锚点；全部本地可控、可编辑、可清除。

## 5. 几何表示、未知表面与可变物体

### 5.1 Primitive-First 三层混合几何表示

针对“规则结构为主 + 少量异形/软包”的居家场景，采用 **Hybrid Semantic Scene Graph**，避免“先大 Mesh 再拟合尺寸”导致协方差丢失：

1. **层 1 — 参数化基元骨架（Factor Graph 核心）**：墙面、门窗、板材、柱体、拉伸体、角点、平面约束与拓扑。参数维度低，支持高精度解析协方差传播、实时交互拖拽与用户尺寸约束注入。平面垂直/平行仅作可检验软约束，禁止擅自把真实斜墙强行规整为 90°。
2. **层 2 — 局部 2D 残差高度场 + 可见性掩码**：挂载在基元平面上，用于表示门把手、轻微板材翘曲、墙面凹凸与正侧面轮廓观测，并精确记录每个局部单元的实测/未观测状态。
3. **层 3 — 异形/软包局部网格与内外包络**：沙发、曲线椅、异形摆件以局部封闭高精网格/Surfel 存在，同时维护 **Inner Bound（确定占据）** 与 **Outer Bound（保守可能占据）**，无缝接入不确定性碰撞。

### 5.2 未知表面是一等公民

所有几何参数与表面区域显式记录来源：`Observed`、`Constrained`、`Inferred`、`UserMeasured`、`UserAssumed`、`Unknown`（可多来源并存）。

- 未观测区域（如靠墙柜背）可挂接默认平板 `Hypothesis` 并显式标为未观测，允许用户编辑为内凹/凸出/自定义/保持未知，或日后移开补拍转为 `Observed`。
- 无观测支撑时禁止虚构高斯方差或假定实心；外观填充、假设几何与确定占据体严格分离。

### 5.3 可变物体与软性材料（两阶段演进）

真实住宅包含可动刚体（平开门、推拉门、窗扇、抽屉、折叠家具）与非刚体/软性材料（窗帘、床品、靠垫、桌面杂物）。系统分两阶段处理：

- **阶段 1（首期 MVP — 隔离防崩溃 + 轻量 Hypothesis）**：
  - **变化检测与提示**：新旧扫描出现成片局部大残差时，鲁棒核（Huber/Cauchy）自动降权避免拉歪静态墙体，并提示用户确认归类：**可变物体 / 物体被移动 / 历史测量误差**。
  - **轻量表示**：不追求精细建模，只求不坏且够用——门/抽屉保存粗略轮廓并像未知表面一样挂载可切换的基础 `Hypothesis`（如关闭态 / 开启 90° / 扫掠包络）；窗帘等软性物仅建松散占位包络（`SoftEnvelope`）。
  - **锚点隔离**：所有标记为可变或非刚体的区域自动移出视觉重定位与全局配准的刚性锚点池。
- **阶段 2（后续专题 — 多态配置切换与软体形变建模）**：
  - **可变物体多态与运动学系统**：支持复杂多情况状态切换（如折叠桌展开/收起、推拉门多档位、多扇柜门/抽屉独立开合角度、可拆卸/可调层板、组合家具不同拼装形态），支持保存命名配置方案（Scenario Presets）并联合检验多件可变物体同时展开时的动态干涉（如开门与抽屉碰撞），且跨状态复用共享几何与材质证据。
  - **软性材料专题建模**：按需引入可压缩区间、垂坠/拉合范围（如窗帘拉开与闭合的占据包络）及与刚体接触的柔性约束，仍以概率/区间而非虚假刚体边界表达。

### 5.4 手动切分与资产管理

支持住宅—楼层—房间—物体层级，资产定义与场景实例分离；真实测量状态（Measured World）与虚拟设计排布方案（Design Layouts）严格隔离。支持用户在快扫与精测任意阶段手动切分/合并黏连几何——同时实现**2D 画面画线/涂抹反投影切分**与**3D 切面/包围盒切分**两种交互（共享底层 `SegmentationOp`）以在真机试用中迭代优化；所有编辑可撤销并沉淀为受版本追踪的约束或操作记录。

## 6. 概率模型、双速解算与主动实验

### 6.1 Factor Graph 与双速几何引擎

统一优化目标：`x* = argmin Σ ρ_i(r_i(x)^T W_i r_i(x))`，涵盖重投影、深度、IMU、AprilTag/文具模板对齐、尺量/激光测距、几何约束、用户编辑约束与后续光度因子。

为支撑丝滑的互动式 UX，求解器采用 **双速架构（Dual-Speed Engine）**：

- **快环（Interactive Incremental Loop，< 500ms，iPhone 端）**：针对当前 Focus ROI 内的受影响子图做局部增量优化与局部边缘协方差更新，确保补拍一帧、识别一把尺或输入一个激光测距值后，1 秒内即可看到误差带收窄与适配判定更新。
- **慢环（Global Precision Refinement，秒~分钟级，空闲/手动/Mac 可选）**：运行全屋高分辨率 SfM + 全局 FP64 稀疏 BA + 残差高度场融合 + 按需边缘协方差块提取与校准，输出新的不可变 `ModelRevision`。
- **求解器演进路线**：首期通过交叉编译引入 **Ceres Solver + Eigen** [R5] 建立可靠的 FP64 数值基线（Golden Reference）；后续按需针对 Apple Silicon（CPU ARM64 intrinsics/NEON + Metal GPU）自研轻量高性能求解器，并与基线做逐残差数值对拍验证。

不确定性严格区分随机误差、共享尺度/标定引起的跨参数相关性、系统偏差与不可观测性；对非线性碰撞、搬运路径和离散假设切换采用 GPU 蒙特卡洛采样与区间传播，并用独立留出（Holdout）真值校准 95% 区间覆盖率。

### 6.2 Active Experiment Planner

统一抽象所有测量干预（补拍视角、贴标签、放文具、拍正侧面、手工量尺、确认假设、后续光学采样）。目标函数在 Focus ROI 内最大化“当前任务决策风险下降 / (时间 + 能耗 + 人力负担 + 存储成本)”，根据用户的 `MeasurementProfile` 推荐最顺手的高收益动作，避免对非关注区域无休止补拍。

## 7. 主动材质测量与逆向渲染（第二阶段主线，首期预留）

> **推进策略**：几何闭环优先。首期仅完成两项工作：（1）在采集与存储契约中预留线性光度 RAW、曝光与光源元数据；（2）在硬件探针中实测 iPhone 16 Pro 的 Flash/Torch 与前摄+OLED 线性响应可行性。完整 SVBRDF 与光照反演在几何 MVP 打通后推进。

- **材质表示**：初期采用 RGB PBR（GGX Microfacet），按区域（`MaterialRegion`）分离固有属性与拍摄光照，禁止将阴影/高光直接烘焙为可重照明 Albedo；同质区域支持局部采样后带不确定性地扩展，用户可手工圈选镜面、玻璃、金属、织物、发光体以反馈几何解算。
- **手持优先的主动光源实验**：
  - **后置 Flash/Torch（手持主力）**：支持短间隔 Flash/No-Flash 对与多角度视频 Reflectometry [R6–R7]，利用 Metal GPU 帧间对齐抵消手持微抖，兼顾暗部补光与大面积材质采样；
  - **前置 OLED + 前摄**：支持短序列快速连拍（Black/R/G/B/White + 互补梯度，手持 1–2 秒内完成）以及可选支架模式下的精密 Phase-shifting Deflectometry（镜面/亮面法向恢复）[R8–R9]；
  - **外部手电筒/台灯**：纳入个人工具库，实现入射方向与相机解耦。
- **泛化光度校准**：使用个人工具库中登记的灰卡、白纸、黑纸或纯色哑光材料完成线性度/白平衡/暗电平校正；缺少校准灰卡时显式保留相对反射率不确定性。锁定曝光/ISO/白平衡/对焦，优先采集线性/准线性 RAW，禁止将受 Smart HDR/Tone Mapping 破坏的有损视频直接作精密光度真值。

## 8. 环境光照与物理场景渲染（第二阶段主线）

- **三层光照模型**：L1（ARKit HDR Probes / 曝光包围环境图）→ L2（显式 `PhysicalLightSource`：灯具开关、色温/强度、窗户与日光）→ L3（基于 Metal 硬件光追的动态全局光照：阴影、间接反弹、Color Bleeding、镜面反射与玻璃透射）。
- **去支架的开关灯差分**：不要求固定机位像素直减；借助 Overlay 回到大致视角拍摄开灯/关灯画面，将其重投影至三维几何表面空间（Surface/UV 空间）进行线性差分，同时监控并排除日光变化干扰。
- **统一纯 Metal 渲染器**：交互态（移动家具、拖拽、Overlay 引导）跑 30–60 fps Metal 光栅 + PBR + 实时不确定性/未知面/碰撞壳叠加；静止浏览时按电量与热预算自动切入 Metal 硬件光追 Progressive Path Tracing 渐进累积，支持不同光源方案与多材质假设对比。

## 9. 系统架构、全链路 LOD 与性能预算

### 9.1 跨平台核心架构

```mermaid
flowchart LR
  subgraph iOSApp[iOS App Shell: Swift / SwiftUI]
    C1[ARKit 引导轨]
    C2[AVFoundation 精密轨]
    C3[个人工具 & 交互编辑 UI]
  end

  subgraph Bundle[Observation Bundle 本地 / USB-C SSD]
    B1[(不可变分块 Blob + SHA-256 Manifest)]
    B2[(本地热索引 SQLite)]
  end

  subgraph Core[跨平台 Core Engine: iOS & macOS 共享]
    M1[Metal Compute: ROI视觉 / 对齐 / 高度场 / 碰撞 / 光度]
    P1[C++20 FP64: 双速 Factor Graph / 协方差 / 依赖图]
    A1[Active Experiment Planner & LOD Manager]
  end

  subgraph Render[纯 Metal 统一渲染层: iOS & macOS 共享]
    R1[Overlay / 不确定性 / 未知与可变可视化 / 光栅]
    R2[硬件光追 Progressive Path Tracing]
  end

  iOSApp --> Bundle
  Bundle --> Core
  Core --> Render
  A1 -.实时引导与ROI裁剪.-> iOSApp
```

- **计算资源分工与跨语言边界**：
  - **Swift ↔ C++20 边界**：采用 **Pimpl 门面 + 原生 Swift C++ Interop**——对外只暴露不含 Eigen/Ceres 重模板头文件的纯 C++ POD 结构体与 Pimpl 门面类，既实现 `std::span` 零拷贝与编译期类型安全，又彻底隔绝模板编译膨胀；
  - **Metal / MPS GPU**：ROI 内去畸变/线性化、金字塔/特征/光流、文具亚像素 Direct Alignment、残差高度场融合、帧间对齐、蒙特卡洛碰撞、BRDF 拟合与硬件光追；
  - **Core ML / ANE**：可选的语义/家具分割、材质分类与先验辅助（按实测算子落盘 ANE 减少 GPU 争用）；
  - **CPU C++20 / ARM64 Intrinsics / Accelerate**：FP64 稀疏优化（双速 Factor Graph）、边缘协方差块、工具尺度依赖图、图拓扑与存储事务调度。OpenCV/COLMAP/Open3D 仅作为桌面验证参考与 Golden Test 基线。

### 9.2 全链路 Focus-ROI + LOD 加速机制

为避免全屋高精度处理拖垮手机帧率、显存与热墙，将 LOD 贯通采集、计算、解算、渲染四层：

| 层级                           | 作用范围                         | 采集与 GPU 视觉                                                        | 几何与解算                                         | Metal 渲染与显存                    |
| ------------------------------ | -------------------------------- | ---------------------------------------------------------------------- | -------------------------------------------------- | ----------------------------------- |
| **LOD 0（Active Focus）**      | 当前精测物体、凹槽或交互编辑目标 | 投影 2D ROI 掩码内全分辨率特征、文具模板对齐、残差高度场融合与即时质检 | 完整参数基元 + 2D 残差场 + 精细协方差 + 精细碰撞壳 | 全细节 + 误差带/斜线/碰撞壳完整着色 |
| **LOD 1（Same Room Context）** | 当前房间内其余墙体与家具         | ROI 外仅保留稀疏刚性角点/固定锚点维持位姿，滤除其余像素计算            | 参数化基元骨架 + 粗不确定性包络                    | 简化着色，卸载高精残差图与密集纹理  |
| **LOD 2（Other Rooms / Far）** | 非作业房间与远景                 | 完全跳过视觉与深度融合                                                 | 静态房间壳 / Proxy Box                             | 视锥与门洞剔除，显存常驻近零        |

用户点选新目标或切换房间时，`LOD Manager` 平滑升降级目标并按需从存储加载/释放对应高精数据。

### 9.3 内存与热管理

通过 `CVPixelBuffer` / `IOSurface` / `CVMetalTextureCache` 保持零拷贝数据流；严格控制队列有界与纹理池复用。交互 Overlay 优先级最高，写盘独立解耦，慢环重算与光追可随时暂停/取消，过热或低电量时自动降档但不静默劣化已采纳证据的度量质量。

## 10. Observation-first、容量管理与外置存储

### 10.1 数据分级与保留策略

原始可得观测不可变；模型迭代通过生成新 `ModelRevision` 推进，人工测量、编辑操作与工具标定版本全部独立追溯。

- **E0 核心证据**：采纳的高分辨率关键帧、对应深度/confidence、IMU 片段、工具/标记帧、手工测量、标定记录、后续主动材质序列（优先保留，不静默删除）。
- **E1 支撑证据**：关键帧间跟踪帧、短连拍序列（按预算保留或受控压缩）。
- **E2 调试记录**：失败/重复帧、高频流与性能日志（默认临时回收）。
- **D0 权威派生模型**：参数化场景图、残差图、假设、协方差、用户编辑与证据引用（体积小，常驻本地）。
- **D1 可重建缓存**：描述符、渲染缓存、临时网格（LRU 优先回收）。

提供 **Compact / Standard / Research** 三档采集策略；写入前实时预估占用，保留安全磁盘余量，任何删除操作前明确告知将丧失的重算能力。

### 10.2 Hot / Warm / Cold 与 USB-C 外置 SSD 规范

- **Hot（iPhone 内部）**：活跃 SQLite 索引、D0 派生模型、个人工具库、近期 E0 证据与有界写缓冲。
- **Warm（USB-C 外置 SSD，可选）**：用户通过 `UIDocumentPickerViewController` 授权并持久化 security-scoped bookmark 的外部目录 [R10–R12]，采用 `NSFileCoordinator` 协调读写。**拔盘后本地 D0 模型仍可完整查看、编辑与排布**；SSD 插到 Mac 后可由同套跨平台核心引擎直接打开重算。
- **Cold（可迁移项目包）**：完整或精选的自包含版本化归档，支持跨设备长期保存。
- **可靠性红线**：
  - **绝不将活跃 SQLite WAL 数据库放在外置盘**；外盘仅存不可变、分块（兼容 exFAT/FAT32 单文件限制）、SHA-256 内容寻址的 Blob 与独立 `manifest`；
  - 默认本地暂存 → 算 SHA-256 → 写外部临时块 → 校验提交 manifest → 确认归档成功后才允许按策略释放内部副本；
  - 写速不足或热拔盘时触发 backpressure 暂停采集或降级本地缓冲，明确提示状态，绝不静默丢弃已采纳关键帧；重连后按 ID/hash 幂等续传。

## 11. 核心数据契约与编码规范

### 11.1 两层编码分工

- **结构化元数据（Manifest、Observation 索引、SceneGraph、Toolkit、ModelRevision）**：采用 **CBOR**（带 `schemaVersion`，调试工具支持 1:1 转出 JSON 检查）。
- **高频与大块数值载荷（深度图、Confidence、残差高度场、IMU 时序、协方差块）**：采用**自定义对齐二进制协议**（固定头：`magic + format_version + dtype + shape + stride + sha256`），支持零拷贝 `mmap` 直接映射至 C++ `std::span` 与 Metal `MTLBuffer`。
- **视觉图像载荷**：首期几何关键帧默认 **HEIF**（兼顾几何质量与磁盘占用），并支持抓取少量 **Bayer DNG / ProRAW** 用于 S0 光学线性链路验证；后续按光学与高精度实测需要扩展无损封装。

### 11.2 概念数据契约

语言无关的概念契约（带 `schemaVersion`、稳定 ID 与 SI 单位），所有模块围绕其解耦：

```text
Project            { id, schemaVersion, rooms[], assets[], designLayouts[],
                     toolkit, observationManifest, modelRevisions[], storagePolicy }
Observation        { id, sessionId, epochId, sensorId, clockId, timestamp, exposureInterval,
                     frameId, calibrationVersion, payloadRefs[], metadata, quality, retentionClass }
CalibrationTarget  { id, kind(geometry|photometric|light), nominalProps, measuredProps,
                     thicknessOffset?, tolerance, reflectancePrior?, confidenceLevel,
                     templateRef?, dependencies[], revisions[] }
SceneObject        { id, category, rigidity(static|articulated|soft), focusLod,
                     parametricPrimitives[], residualHeightfields[], fallbackMesh?,
                     innerOuterBounds, hypotheses[], activeHypothesisId,
                     materialRegions[], observationRefs[] }
AnchorEpoch        { id, targetId, sessionId, status(stationary|moved|unverified), worldPose? }
Estimate           { parameterId, value, units, uncertaintyRef, provenance[],
                     assumptionIds[], observabilityStatus, modelRevision }
ActiveExperiment   { id, focusRoi, targetParameters[], sensors, illumination, referenceIds[],
                     userActions[], captureConditions, expectedGain, cost, resultRefs[] }
ModelRevision      { id, parentIds[], observationIds[], calibrationVersions[],
                     solverVersion, configHash, estimates[], userEdits[] }
BlobRef            { sha256, byteCount, chunkRefs[], format, encoding, locations[], state }
```

导出交换格式（USD/USDZ、glTF、OBJ/PLY、2D DXF/SVG）按需支持，但原生 `Observation Bundle` 是承载证据、不确定性、未知/可变假设与完整历史的唯一权威格式。

## 12. 研发路线与验收（垂直切片驱动）

抛弃漫长瀑布阶段，优先用**单物体真机闭环垂直切片**验证最核心的互动 UX 与硬件边界：

| 阶段                                      | 核心交付物                                                                                                                                                                                                                                                                                                                                                                                                                  | 退出验收标准                                                                                                                                                   |
| ----------------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| **S0 硬件探针与底座**                     | 1. iOS/macOS 共享工程骨架（Swift + Metal + C++20 Pimpl Interop + 免费账号 `LocalSigning.xcconfig` 签名与 Files 可见配置）；<br>2. ARKit（HEIF + 深度 + IMU）与 AVFoundation（少量 Bayer DNG 光学探针 + MultiCam/Flash/OLED 能力报告）写入 CBOR + 自定义二进制块 `Observation Bundle`，Mac 端可回放校验；<br>3. USB-C 外置 SSD 授权、写速实测与断连恢复；<br>4. 纯 Metal 零拷贝摄像头画面 + 简单 3D 线框 Overlay 稳跑 60 fps | 真机摸清可用 API 与热/I/O 基线；可复现录制/回放；外盘断连恢复与 SHA-256 校验零损坏；纯 Metal 60 fps 管线跑通                                                   |
| **S1 单物体几何互动垂直切片（MVP 核心）** | 纯 Metal 实时摄像头合成 + Overlay 容差靶区自动抓拍 + Focus-ROI 裁剪 + 个人工具库（AprilTag + 直尺/三角板模板对齐 + 手工尺量）+ 双速增量几何引擎 + 未知背面/可变物体基础 Hypothesis + 四态概率碰撞试放                                                                                                                                                                                                                       | 在 iPhone 16 Pro 上对单个柜子与墙角跑通全套 5 个互动环路：拍完 1 秒内看到误差收窄、可手动切分与编辑背面、拔盘可离线查看、在独立真值下验证尺寸误差与 95% 覆盖率 |
| **S2 房间级扩展、容错对齐与排布**         | 多物体/整房间 LOD 0/1/2 管理、Placement Epoch 与三级降级对齐（含用户选点接管/独立子图）、变化检测防崩溃、多家具排布/搬运路径/门窗扫掠检查、Mac 同核离线重算工具                                                                                                                                                                                                                                                             | 完成至少一个完整房间与多件家具的跨天增量建模与布局决策；模拟移位标签与开关门不引发系统崩坏                                                                     |
| **S3 可变物体多态专题 & 主动材质光学**    | 可变物体多状态配置切换与联动干涉检查；Handheld-first Flash/No-Flash 与快速 OLED 采样、泛化光度参考校准、RGB PBR/SVBRDF 拟合与镜面/玻璃反哺几何                                                                                                                                                                                                                                                                              | 多态家具支持一键切换与冲突检查；未见光照下材质重渲染误差显著优于纹理烘焙基线                                                                                   |
| **S4 环境照明与硬件光追渲染**             | HDR 环境、显式灯具与手持 Surface-space 开关灯差分、Metal 硬件光追 Progressive Path Tracing、动态家具移动重算阴影/反射与跨房间复用                                                                                                                                                                                                                                                                                           | 移动家具或开关指定灯具后阴影与反射物理合理更新，满足 iPhone 16 Pro 热/功耗预算                                                                                 |
| **S5 软性材料深化与联合优化**             | 软性材料压缩/垂坠包络专题、几何—材质—照明联合优化、按实测收益决定是否引入多目/自定义 VIO                                                                                                                                                                                                                                                                                                                                    | 通过消融实验证明量化收益，全历史项目包向后兼容                                                                                                                 |

### 12.1 质量指标

- **互动体验**：Overlay 稳定 30–60 fps、快环更新 < 500ms（目标）、自动采集误触/废片率可控、无主线程长时间卡顿。
- **几何与不确定性**：按物体/材质/距离分层报告 MAE/RMSE、系统偏差、独立绝对长度误差与 95% 区间经验覆盖率；错误确定性适配率趋近于零。
- **鲁棒性与存储**：移位标签/开关门/窗帘变化注入测试不崩溃；外置 SSD 断连、满盘、进程终止后 manifest 与 SHA-256 一致、无静默丢失。

## 13. 待实测项与工程启动项（Open Decisions）

1. **工程脚手架细节（S0 开工前确认）**：Deployment Target（建议 iOS 26.0 / macOS 26.0，匹配 Xcode 26.6 SDK 且无老版本包袱）、Xcode 工程维护方式（`XcodeGen` vs 直接维护 `.xcodeproj`），以及 S0 是否先以纯头文件 Eigen 跑通 Pimpl Interop、S1 再引入 Ceres 交叉编译 XCFramework。
2. **真机硬件底牌（S0 实测前不拍板）**：iPhone 16 Pro（iOS 27.2.1）下 `captureHighResolutionFrame` 分辨率与深度并发能力、MultiCam+LiDAR 组合、少量 Bayer DNG 抓拍开销、前摄最近对焦与 OLED PWM 干扰、USB-C 外置盘持续写速与供电表现。
3. **交互迭代（S1 真机手感调优）**：2D 画线/涂抹 vs 3D 切面切分、半透明叠图 + 自动精配准 vs 选点重定位、极简工具建档流程、以及独立重力修正开关的实际手感。
4. **数值阈值与长期专题**：置信区间校准系数与四态风险阈值（S1 实测标定）；可变物体多态配置切换框架（S3）与软性材料形变专题（S5）。

## 14. 参考资料

- [R1] Apple, iPhone 16 Pro 技术规格：<https://support.apple.com/zh-cn/121031>
- [R2] Apple, ARSession / high-resolution frame：<https://developer.apple.com/documentation/arkit/arsession>
- [R3] Apple WWDC22, Discover advancements in iOS camera capture（LiDAR 融合、过滤、多摄）：<https://developer.apple.com/videos/play/wwdc2022/110429/>
- [R4] Apple, AVCaptureDevice.extrinsicMatrix(from:to:)：<https://developer.apple.com/documentation/avfoundation/avcapturedevice/extrinsicmatrix(from:to:)>
- [R5] Ceres Solver, Covariance Estimation：<https://ceres-solver.readthedocs.io/latest/nnls_covariance.html>
- [R6] Apple, torchLevel：<https://developer.apple.com/documentation/avfoundation/avcapturedevice/torchlevel>
- [R7] Albert et al., Approximate svBRDF Estimation From Mobile Phone Video (2018)：<https://research.nvidia.com/publication/2018-07_Approximate-svBRDF-Estimation>
- [R8] Mobile Surface Reflectometry (2016)：<https://wp.doc.ic.ac.uk/rgi/project/mobile-surface-reflectometry/>
- [R9] Northwestern, Mobile phase-measuring deflectometry：<https://3dim.northwestern.edu/project/mobilepmd/>
- [R10] Apple, Connect external storage devices to iPhone：<https://support.apple.com/en-gb/guide/iphone/iph95baac91f/ios>
- [R11] Apple, Providing access to directories：<https://developer.apple.com/documentation/uikit/providing-access-to-directories>
- [R12] Apple, UIDocumentPickerViewController：<https://developer.apple.com/documentation/uikit/uidocumentpickerviewcontroller>

---

**最终设计准则：** 互动闭环优先、几何先于外观。只有当系统让用户能直观看到“哪里准、哪里虚、哪里未知/可变”，并在几秒内通过顺手的人机协作把关键不确定性收敛下来时，物理数字孪生才真正具有长期使用价值。
