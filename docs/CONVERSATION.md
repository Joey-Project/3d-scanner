# 主动式住宅与家具物理数字孪生系统 — 设计讨论记录

- 日期：截至 2026-12-11
- 配套文件：[`SPEC.md`](SPEC.md)，Technical Specification v0.1
- 文档性质：按对话顺序整理的设计讨论记录，而非聊天平台的逐字完整导出。
- 编辑说明：用户发言按原文保存；助手回复按原来的主题、论证及决策整理，保留关键公式、数据、限制和代码草案。交互组件、图片、重复叙述及部分展示细节以文字替代或省略。研究数字和 API 说明属于当时讨论中的引用与判断，未在本文件生成时重新核验；精度目标并非真机实测结果。

---

## 01. 从现有住宅扫描 App 到概率化数字孪生

### User（原文）

> 现在有哪些可以利用 iPhone 对住宅内部和家具进行建模的 app，并可以尝试组装、排布的吗？现在这些基于单/双目摄像头+Lidar的方案精度怎么样，提升精度主要的难点在哪？

### Assistant（整理）

截至 2026 年 12 月，利用 iPhone 对住宅进行三维建模，再虚拟移动家具、尝试不同布局，已经有相当成熟的消费级方案。不过，视觉上逼真的三维重建、尺寸准确的空间建模，以及可独立编辑的物体建模，实际上是三个不同的技术问题。

#### 现有工具

| App                                                                            | 讨论中的定位                                                                         |
| ------------------------------------------------------------------------------ | ------------------------------------------------------------------------------------ |
| [Polycam](https://poly.cam/)                                                   | LiDAR 房间扫描、摄影测量家具建模、Scenes 组合独立模型；Scenes 对某些重建表示有限制。 |
| [Live Home 3D](https://www.livehome3d.com/)                                    | RoomPlan 房间结构、模型导入、精确布局及 AR 预览；家具需要单独导入或放置。            |
| [EvTara](https://apps.apple.com/us/app/evtara-lidar-room-scanner/id6842643416) | 多房间扫描、家具识别、USDZ 导入、碰撞提示及尺寸编辑。                                |
| [OpenPlan3D](https://openplan3d.com/capture)                                   | 开源 RoomPlan 路线、户型编辑及多格式导出。                                           |
| [Planner 5D](https://planner5d.com/)                                           | 家具库、装修布局和效果预览。                                                         |
| [IKEA Kreativ](https://www.ikea.com/gb/en/)                                    | 数字化清空家具、摆放 IKEA 商品。                                                     |
| [magicplan](https://www.magicplan.app/)                                        | 室内测绘、工程制图，可结合激光测距仪。                                               |

如果希望把现有家具逐件数字化并重新组合，建议先尝试 Polycam + Live Home 3D。以上功能基于当时查阅的资料，并非逐个 App 上机验证。

#### 精度的区别

- Depth Accuracy：单次深度测量准确性。
- Spatial Resolution：可分辨的最小几何特征。
- Local Geometric Accuracy：单个家具或局部空间精度。
- Global Geometric Accuracy：整个住宅模型的空间一致性。

讨论中引用的 2026 年物体扫描研究，iPhone 12 Pro Max、15 Pro 的表面 RMSE 分别约 20.5 mm、20.6 mm，专业 GeoSLAM Zeb Horizon 约为 2 mm 量级。其他 2021–2026 年研究报告了约厘米级的小物体扫描、室内 1.41–3.94 cm RMSE、静态重叠扫描 1–2 cm 线性尺寸误差、中型空间 1–10 cm 局部误差，以及 RoomPlan 房间 3D IoU 最高约 0.93。测试对象、误差定义、设备和算法不一致，不应直接比较为同一种精度。

最初给出的实用参考：单面墙 1–3 cm、单房间 1–5 cm、大型家具轮廓 1–3 cm、全住宅 3–10 cm 或更大。柜子能否放入仅有 1 cm 余量的空间，不能单靠普通手机扫描判断。榫卯、连接件、螺丝孔和定制嵌入家具需要更精细测量。

#### 技术路线与误差来源

- RoomPlan / Parametric Reconstruction：可编辑的规则几何，牺牲部分真实细节。
- LiDAR Mesh Reconstruction：保留不规则表面，但家具与房间往往连成一个网格。
- Photogrammetry / SfM + MVS：利用多角度 RGB 照片恢复精细局部几何。
- NeRF / 3D Gaussian Splatting：逼真的新视角渲染，不天然等价于可信的物理尺寸或碰撞模型。

以 iPhone 12 Pro 公开研究为例，讨论了 576 个激光投射点与 256 × 192 的 ARKit 深度图之间的区别；输出像素并非全部独立物理测距。稀疏采样、RGB-LiDAR 融合、边界平滑和小结构遗漏均影响几何精度。

理想双目模型：

$$Z=\frac{fB}{d},\qquad \sigma_Z\approx\frac{Z^2}{fB}\sigma_d.$$

深度误差约随距离平方增长，与基线长度成反比。可通过手机移动形成更长的 Virtual Baseline，而非局限于手机物理摄像头间距。ARKit Scene Depth 不能简单理解为默认使用多个后置摄像头进行双目测距。

世界坐标中的点：

$$\mathbf p_w=\mathbf R\mathbf p_c+\mathbf t.$$

位姿误差引起全局变形，例如 0.5° 的角度误差在 10 m 处约产生 8.7 cm 横向误差。闭环检测、Pose Graph Optimization、Bundle Adjustment 和点云注册有助于缓解漂移。

镜子、透明玻璃、纯白墙、黑色表面、金属、柔软物体、细杆及遮挡面均构成困难。对于完全看不见的表面，是 Observability 问题，而不只是精度问题。AI 推断不等于观测。

RoomPlan 的公开架构还包含离散体素表示、家具检测、墙体及对齐约束。规整化可以让结果易用，但可能掩盖现实墙体并非严格垂直的情况。

#### 初始架构思路

将 LiDAR 用于粗略深度、尺度和弱纹理约束；高分辨率摄影测量负责局部精细几何；离线全局 BA、人工标记、平面及直线约束、激光测距控制尺寸用于提高可信度。

采用 Semantic Scene Graph，而不是将整个住宅作为一个不可编辑的大 Mesh。家具可同时拥有渲染网格、简单碰撞体、参数化尺寸、语义、测量不确定性、关节及排布约束。

```cpp
struct Furniture {
    Transform transform;
    Dimensions dimensions;
    Mesh visualMesh;
    CollisionShape collisionShape;
    SemanticCategory category;
    MeasurementUncertainty uncertainty;
    std::vector<Joint> joints;
    std::vector<PlacementConstraint> constraints;
};
```

由此支持家具自动排布、柜门抽屉开启空间、搬运路径、可拆装部件和空间利用率优化。对于狭窄空间，传播测量不确定性，区分确定能放下、可能放下和确定放不下，而不是简单的布尔碰撞结果。

核心结论：瓶颈不只是现实世界的三维重建，而是将重建转化为尺寸可信、语义明确、可独立操作、具有物理约束的数字孪生模型。

---

## 02. 主动补拍、人工特征、未知几何和不确定性

### User（原文）

> 不确定性估计和传播特别好。
> 如果可以接受互动性地补拍大量照片，对于无特征表面可以接受增加临时特征（比如贴便利贴），可以有多大的提升？
> 对于未知表面（比如柜子的背面）可以做简单估测且提示给用户，允许用户编辑修正

### Assistant（整理）

Human-in-the-loop 主动式三维重建改变了问题约束：不要求在一次连续扫描中实时完成所有工作，而允许系统主动获取最缺乏的信息并逐步收敛。在有利的受控条件下，局部从厘米到毫米甚至亚毫米有实验依据。

讨论引用了 2024 年 HafenCity University 的近距离手机摄影测量研究：10–100 cm 拍摄距离，复杂对象约 100–250 张照片，使用尺度标尺及离线 BA，与 ATOS 5 参考模型对照。论文报告的配准后表面偏差标准差示例为 0.06、0.10、0.25、0.59、0.86 mm，随对象、手机及软件而变化。这不等于绝对长度误差。2018 年相关研究在约 30 cm 条件下报告约 0.2 mm 精度，并指出人工特征对精度的重要性。2026 年一项 72 平方米四房间 ToF + SfM 研究，在无外部控制点条件下报告约 20–25 mm 的 2D 户型 RMSE。

| 对象           | 普通扫描参考 | 主动测量研发目标（非保证） |
| -------------- | -----------: | -------------------------: |
| 小型刚体       |      5–20 mm |                   0.1–1 mm |
| 椅子、小桌子   |     10–30 mm |                   0.5–3 mm |
| 大柜子、床架   |     10–30 mm |                     1–5 mm |
| 单房间主要尺寸 |     10–50 mm |                    3–10 mm |
| 整套住宅       |   30–100+ mm |                    5–20 mm |

#### Next-Best-View 与人工标记

照片数量不是主要指标，重要的是可见性、基线、特征分布、视差和信息增益。1000 张相似角度照片可能不如 20 张精心选择的照片。利用 NBV Planning 规划下一拍摄位姿，并根据任务目标决定何时停止采集。

理想化三角测量示例，假设 f = 3000 px、视差误差 0.2 px：

|   基线 |     1 m |      2 m |      3 m |
| -----: | ------: | -------: | -------: |
|   2 cm | 3.33 mm | 13.33 mm | 30.00 mm |
|  10 cm | 0.67 mm |  2.67 mm |  6.00 mm |
|  30 cm | 0.22 mm |  0.89 mm |  2.00 mm |
|  50 cm | 0.13 mm |  0.53 mm |  1.20 mm |
| 100 cm | 0.07 mm |  0.27 mm |  0.60 mm |

这是假设标定与位姿精确已知的理论误差项，并非手机实际精度。

人工特征分三类：普通便利贴（匹配）、AprilTag / ArUco 等编码标记（唯一 ID、角点定位）、已校准尺度参考（绝对尺寸）。50 mm 标记若有 0.2 mm 尺寸误差，单独用于全局尺度时会造成 0.4% 相对偏差，即 2 m 物体约 8 mm。大型对象应选择更长、可靠的尺度参考。

规则平面不必贴满便利贴。分布合理的少数高精度特征点可拟合平面：

$$\mathbf n^\top\mathbf x+d=0.$$

再结合边缘、LiDAR 和相邻面交线确定轮廓；平面内部凹凸仍需独立观测。

#### 未知表面是一等公民

| 类型          | 示例               | 表示             |
| ------------- | ------------------ | ---------------- |
| Observed      | 实拍柜门           | 几何与测量协方差 |
| Constrained   | 通过平面推算边界   | 约束与不确定性   |
| Inferred      | 假设柜子背面平坦   | 几何假设及来源   |
| User measured | 用户尺量宽度       | 测量值及仪器误差 |
| User assumed  | 用户认为背面垂直   | 用户先验         |
| Unknown       | 无法确定的内部结构 | 未知范围或区域   |

未观测背板可以默认平面，UI 显示为推测状态，用户可改为内凹、凸出、保持未知，并输入实际测量或估计深度。尺寸经测量不意味着表面形状也经过测量。

碰撞表示采用 Inner Bound（确定占据空间）和 Outer Bound（有依据的可能占据范围）。无法给出可信外界时应保留未知。

#### 不确定性传播

对于凹槽和柜子宽度，剩余空间为 $C=W_s-W_f$，其方差：

$$\sigma_C^2=\sigma_s^2+\sigma_f^2-2\operatorname{Cov}(W_s,W_f).$$

如要求最小余量 c，在独立正态、无系统偏差的假设下，可计算 $P(C\ge c)$。原对话提供了可交互模拟：凹槽 1000 mm、家具 995 mm、标准差 5 mm 和 3 mm、安装余量 2 mm；并依据方差贡献优先建议复测。该模型只涉及静态一维尺寸，不包括未知凸起及搬运路径。

这种传播还适用于柜门、沙发过转角、家具拼接、螺丝孔对齐及布局鲁棒性。

#### Factor Graph

优化目标：

$$E(\mathbf x)=E_{reprojection}+E_{lidar}+E_{imu}+E_{marker}+E_{geometry}+E_{user}.$$

残差按噪声模型加权。适当处理 gauge freedom、局部线性化及可观测性后：

$$\Sigma_{\mathbf x}\approx(J^\top WJ)^{-1},\qquad\Sigma_g\approx J_g\Sigma_{\mathbf x}J_g^\top.$$

不能丢失参数相关性。不能将 ARKit 的 Low/Medium/High confidence 直接视为方差。优化器内部协方差也不等于外部真实误差，应通过独立控制尺寸和重复测量校准，未知几何还可能需要区间、离散假设或 Monte Carlo。

候选观测 v 的近似信息更新：

$$\Sigma'_v\approx(\Sigma^{-1}+J_v^\top R_v^{-1}J_v)^{-1}.$$

目标驱动选择：

$$v^*=\arg\max_v\frac{\operatorname{Var}(g)-\operatorname{Var}'_v(g)}{\operatorname{Cost}(v)}.$$

候选操作包括移动视角、添加标记、尺量、移开家具、确认几何约束。用户本身是一种主动测量资源。

形成 Progressive Precision 原则：先粗扫，再针对重要家具补拍、添加标记及尺度约束，最后对装配相关参数精细测量。住宅模型可持续更新数年，不要求全部几何使用统一精度。

---

## 03. ARKit、AVFoundation、多摄像头和 Overlay

### User（原文）

> 对于尺寸基准我们可以提示用户增加一些基准参考，比如在要拍照的某个平面上增加一把尺。
> 对于平面的凸起凹陷既可以提示用户，也可以在比如拍某个平面的正侧面来确认。
> 互动的时候还可以利用 Overlay 来实时提示用户最合适的拍照角度并在重合时自动采集。
> 我们应该用 ARkit 还是其实可以直接同时得到 LiDAR 和另外两个摄像头的实时采集数据，自己进行解算？

### Assistant（整理）

建议 ARKit 负责实时定位和交互，但不将其作为最终几何解算的权威；保留 AVFoundation 独立采集后端。iOS 15.4 起公开 LiDAR Depth Camera API。Apple WWDC 2022 说明 LiDAR Depth Camera 使用主摄，可通过 MultiCam 与其他后摄组合，实际组合、分辨率、帧率必须实测 `supportedMultiCamDeviceSets`、`hardwareCost`、`systemPressureCost`。

| 能力                   | ARKit                    | AVFoundation / Core Motion |
| ---------------------- | ------------------------ | -------------------------- |
| 主摄 RGB、LiDAR 深度图 | 是                       | 是                         |
| 超广角、长焦独立流     | 无独立流                 | 视配置支持                 |
| 原始物理 ToF           | 不开放                   | 不开放                     |
| 内参、外参             | 内参；多摄外参不直接提供 | 视配置及标定 API           |
| IMU                    | Core Motion              | Core Motion                |
| 6DoF 位姿、SLAM、平面  | 内置                     | 自行实现                   |
| 曝光、对焦控制         | 有限                     | 较灵活                     |

WWDC 2022 公开的深度规格：ARKit 常见 256 × 192、AVFoundation 实时 320 × 240、静态照片 768 × 576；不是最新硬件的独立测距点数量或保证规格。

```swift
depthDataOutput.isFilteringEnabled = false
photoSettings.isDepthDataFiltered = false
connection.isCameraIntrinsicMatrixDeliveryEnabled = true
let extrinsics = AVCaptureDevice.extrinsicMatrix(from: wideCamera, to: ultraWideCamera)
```

关闭 filtering 可避免部分时间滤波及填补，但不等于原始 SPAD / ToF 数据。RGB-LiDAR 融合意味着两类观测可能相关，不能重复计入信息。外参平移单位是 mm；使用几何外参时需考虑防抖、相机切换及图像映射。`AVCaptureDataOutputSynchronizer` 可组织同步回调，但不保证绝对相同曝光时间，需处理 timestamp offset、rolling shutter、曝光及 IMU 时钟。

主摄用于精细几何，超广角用于环境跟踪和近摄时的更广范围特征，长焦用于远处细节，LiDAR 用于尺度和粗略深度，IMU 用于重力和运动信息。

#### ARKit 高分辨率 Keyframe

`ARSession.captureHighResolutionFrame()` 自 iOS 16 起支持在实时 tracking 期间额外采集高分辨率 `ARFrame`。采用双频率管线：实时跟踪帧用于 Overlay 和质量评估，目标位姿满足条件时获取高分辨率照片。离线优化重新估计位姿、点、尺度，必要时优化相机标定；ARKit 位姿只作为初值或经校准的约束。

Overlay 自动触发应检查目标位姿、特征分布、运动模糊、曝光、对焦、遮挡、尺度参考可见性和信息增益。实际照片采集后再次验收，不能把触发时位姿直接等同于曝光时位姿。Apple ObjectCaptureSession 可作为基准参考。

#### 规则平面专用测量

在已有平面度量约束的条件下，可通过 Homography $\mathbf x'\sim H\mathbf x$ 进行透视校正，直接测量柜门、安装孔等。单独一把尺只提供一维尺度；任意透视下的完整二维度量需要额外几何条件。

侧面、斜侧面验证面外几何，计算 $r_i=\mathbf n^\top\mathbf p_i+d$。正侧面能验证可见轮廓，但不能证明内部不存在凹陷，需要斜视角或深度观测。面、线、角、圆柱、拉伸体等 primitive 可使用专门测量流程。

#### 可替换后端

```cpp
struct ImageObservation {
    SensorId sensor;
    Timestamp timestamp;
    Image image;
    CameraIntrinsics intrinsics;
    DistortionModel distortion;
    std::optional<PoseEstimate> initialPose;
    std::optional<DepthObservation> depth;
    CaptureMetadata metadata;
};
struct CaptureBatch {
    std::vector<ImageObservation> images;
    std::vector<ImuSample> imu;
};
class CaptureBackend {
public:
    virtual ~CaptureBackend() = default;
    virtual void start() = 0;
    virtual void stop() = 0;
    virtual void requestKeyframe(const CaptureRequirements&) = 0;
    virtual void setObserver(CaptureObserver*) = 0;
};
```

两套采集后端共享 Observation Store、Factor Graph、Probabilistic Geometry、Active Measurement Planner。先设计为互斥可切换，不假定 ARKit 和独立 AVFoundation 会话并发。

初始栈：SwiftUI、ARKit、AVFoundation、Core Motion、Metal / RealityKit、OpenCV、AprilTag / ArUco、COLMAP、Ceres Solver、GTSAM、Eigen、Open3D、自定义 C++。COLMAP / Open3D 可先在 Mac 用作实验后端；Ceres 和 GTSAM 不必同时引入。后续 GPU-first 要求见下一轮。

开发顺序：P0 数据采集与 Replay；P1 标记和离线 BA；P2 参数几何；P3 不确定性和 Overlay；P4 MultiCam；P5 自定义 VIO（仅有足够收益时）。A/B 测试包括不同深度滤波、照片分辨率、主摄或超广角、ARKit 与优化位姿、有无尺度参考。指标包括 RMSE、重复性、系统偏差和 95% 区间实际覆盖率。

---

## 04. 固定 iPhone 16 Pro、常见文具、GPU-first 与主动光学测量

### User（原文）

> 没事只要我的 iPhone 16 Pro 支持就行，别的型号以后再说。
> 人工标记除了尺子还可以考虑三角板、量角器这些商店里就能买到的常见文具。
> 真正实现的时候考虑到运行效率和能耗，我们应该最大化 GPU，opencv等如果是纯 CPU 也许只能作为实现和测试参考
> 对的
> 以及我之后还想加上家具放进不同场景里针对光源的自适应渲染，以及如果改变光照条件大概可能是什么样子。这种需要对一些表面做多色光的采样，以及可以人工标定一些比如镜面之类的。多色光可以用手机前置和屏幕播放多色光动画和 pattern 动画来做。

### Assistant（整理）

项目目标扩展为 Physical Digital Twin：具有几何、材质、光学属性、环境光照和不确定性。几何与外观独立又互相约束。家具移动到新房间后保留自身属性，由新光照计算外观。

#### 固定硬件

首期只针对 iPhone 16 Pro，无需过早设计多型号适配。A18 Pro（6 核 GPU、硬件光线追踪、16 核 Neural Engine）、48 MP 主摄和超广角、12 MP 5× 长焦、12 MP 前置 TrueDepth、2622 × 1206 OLED（最高 120 Hz）、后置 LiDAR 和闪光灯。标称规格不等于任意采集会话的可用规格。

建立设备标定档案：内外参、畸变、LiDAR 噪声、屏幕与前摄几何关系、OLED 亮度和光谱角度响应、相机光度响应、性能及热限制。部分可以预置，部分需逐设备校准。

#### 普通文具标定

直尺提供绝对尺度、直线和刻度；三角板提供已知角度和非共线点、二维尺度与 Homography；量角器提供圆弧、圆心、径向刻度和角度验证；便利贴及编码标记提供跨会话匹配和材质分区；灰卡、色卡提供光度和颜色参考。白纸仅为粗略参考。

可以允许用户录入家中某把尺、某个三角板的实际规格，建立 `CalibrationTargetLibrary`。优化使用其轮廓、刻度、字符、直线、圆弧和角点。普通文具存在制造公差、磨损、变形和厚度偏移，不能作为无误差真值。

#### OLED 与前摄主动采集

三个相互关联的领域：Photometric Stereo（改变光照方向恢复法向量）、Reflectometry（材料反射特性）、Deflectometry（反射图案变形恢复镜面几何）。

讨论中的直接研究参考：

- [Mobile Surface Reflectometry (2016)](https://wp.doc.ic.ac.uk/rgi/project/mobile-surface-reflectometry/)：手机闪光灯、屏幕梯度照明和前摄测量不同反射材质。
- [Hand-guided qualitative deflectometry with a mobile device (2020)](https://3dim.northwestern.edu/project/mobilepmd/)：手机屏幕和前摄恢复镜面法向量，多视角扩展覆盖。
- [Approximate SVBRDF Estimation From Mobile Phone Video (2018)](https://research.nvidia.com/index.php/publication/2018-07_Approximate-svBRDF-Estimation)：持续闪光灯、视频和人工标记拟合平面材质，重新照明。

将 OLED 当作已标定的可编程面光源，设计序列：

| Pattern                    | 主要作用                     |
| -------------------------- | ---------------------------- |
| RGB / White / Gray / Black | 颜色响应及光度参考           |
| X+/X-/Y+/Y- 梯度           | 方向照明、法向量及反射约束   |
| 分区点亮                   | 不同虚拟光源、高光位置及扩散 |
| 多相位正弦条纹             | Phase-shifting Deflectometry |
| Gray Code / Hadamard       | 编码、消歧及采集效率         |

手机屏幕不是投影仪，漫反射表面一般不会出现清晰高频条纹投影；镜面和高光材质可以直接反射图案。早期利用 LCD 线偏振分离反射的算法，不能直接假设 OLED 具备相同特性。

屏幕照明简化估算：$E\approx LA/r^2$。假设均匀白光 1000 nits、发光面积约 0.01 m²，则 30 cm 处约 111 lux，20 cm 约 250 lux，50 cm 约 40 lux。该模型不含近场、角度、PWM、热降亮度和实际颜色亮度差异。建议从 20–40 cm 局部材质采集实验开始，依据实际 SNR 调整；不必逐点测量整个物体，可将代表性材质参数扩展至同质区域。

采集 Black → Red → Black → Green → Black → Blue → Black → White → Gradient 等帧，在线性光度空间计算：

$$I_{active}=I_{ambient+screen}-I_{ambient}.$$

锁定曝光、ISO、白平衡、对焦；避免不可控 HDR / Tone Mapping；标定屏幕亮度响应和相机响应；处理 OLED PWM、刷新率、rolling shutter、手持运动、环境光变化和配准。该模式使用 AVFoundation。

#### Inverse Rendering 与材质模型

传统照片贴图会烘焙拍摄时的光照，移动物体后无法正确重新照明。应恢复 Base Color、Normal、Roughness、Metalness、Height、Transmission，以及必要的 Specular、IOR、Anisotropy 等属性。

BRDF 表达为 $f_r(\mathbf x,\omega_i,\omega_o,\lambda)$；空间变化形式是 SVBRDF。首版采用 GGX Microfacet Model 等 RGB PBR 参数化，而非完整高维 BRDF。

多色光和相机通道响应：

$$I_{c,k}\propto\int S_c(\lambda)R(\lambda)L_k(\lambda)\,d\lambda.$$

RGB 照明 × RGB 观测得到 3 × 3 响应矩阵，但不是九个独立光谱采样点。混合出黄色或青色不产生新的发光基底。常规渲染先采用 RGB PBR，未来允许在合理材料先验下扩展低维光谱反射率，以更准确地模拟不同光源的显色差异。

#### 镜面、玻璃和材质标签反馈几何

Deflectometry 中若表面点、光源与相机位置已知，可由反射方向恢复法向量：

$$\mathbf n=\frac{\mathbf l+\mathbf v}{\|\mathbf l+\mathbf v\|}.$$

可检查镜面平整度、亮面柜门变形、抛光金属坡度、玻璃表面起伏。坡度到绝对高度仍有歧义，需要已知平面、边界及其他几何约束。

| 用户指定材质 | 几何解算策略                     | 渲染                            |
| ------------ | -------------------------------- | ------------------------------- |
| 镜面         | 排除虚像特征，使用边界及反射约束 | Planar Reflection / Ray Tracing |
| 透明玻璃     | 不直接信任穿透深度               | Reflection + Refraction         |
| 磨砂玻璃     | 边缘和表面约束                   | Rough Transmission              |
| 抛光金属     | 反射约束                         | Metallic BRDF                   |
| 哑光木材     | 常规摄影测量                     | Diffuse + Specular              |
| 织物         | 非刚体及微观结构                 | Sheen / Anisotropic BRDF        |
| 发光物体     | 不将全部亮度归因于反射           | Emissive Material               |

用户标记镜面后降低相关普通特征和 LiDAR 观测的权重，改用适当物理模型。材质帮助几何，几何也帮助材质解算。

#### 自适应光照和全局光照

Level 1：ARKit `AREnvironmentProbeAnchor` HDR Cubemap / Image-Based Lighting，快速模拟当前环境；不足以准确预测关闭某一盏灯的结果。

```swift
configuration.environmentTexturing = .automatic
configuration.wantsHDREnvironmentTextures = true
```

Level 2：显式建模灯具、窗户、方向、尺寸、强度、色温、灯罩和开关状态。用户依次开关灯采集差分。在静态几何材质和线性光度空间中，可组合各光源贡献：$L(\mathbf x)=\sum_i a_iL_i(\mathbf x)$。

Level 3：移动家具改变光传输，需要重新计算全局光照：阴影、间接反射、Color Bleeding、镜面、透射和日照。使用 Metal Ray Tracing；交互移动时 Rasterization，停止后 Progressive Path Tracing。

#### GPU-first，energy-aware

目标是最小化完成测量所需的总能量，而不是最大化 GPU 使用率。采用 GPU-first，而非 GPU-only。

| 执行资源             | 任务                                                                                              |
| -------------------- | ------------------------------------------------------------------------------------------------- |
| Metal / MPS GPU      | 图像金字塔、卷积、畸变校正、特征匹配、光流、稠密深度、TSDF、BRDF 拟合、光照积分、可见性、光线追踪 |
| Core ML / ANE        | 语义及材质分割、家具识别、学习型特征、深度法向先验                                                |
| CPU C++ / Accelerate | 稀疏求解、FP64、标定、Factor Graph、拓扑、任务调度、持久化                                        |

通过 CVPixelBuffer / IOSurface / CVMetalTextureCache 保持 GPU 数据流，避免无意义 readback 和转换；统一内存不代表同步没有成本。OpenCV 等 CPU 实现主要用于参考和测试。Core ML 的 `.cpuAndNeuralEngine` 可减少 GPU 争用，但模型是否完全在 ANE 上执行需实测。

BA 可以使用 GPU 批量 residual / Jacobian、部分累加和归约，CPU FP64 稀疏求解与 covariance；GPU 执行大规模 Monte Carlo 及可见性测试。iPhone GPU 不适合通用 FP64，不应牺牲数值稳定性。

运行调度：移动时低分辨率跟踪，接近目标提高质量评估频率，自动采集高分辨率 Keyframe，查看模型时优化，移动家具时 Rasterization，静止时渐进式光照，过热时降频。用 Instruments 实测延迟、带宽、GPU Counters、功耗和热状态。

#### 三类采集模式

1. Geometry Capture：后摄、ARKit、LiDAR、IMU、Overlay、人工标记。
2. Active Material Capture：前摄、OLED Pattern、AVFoundation、IMU，也可用后摄闪光灯。
3. Environment Capture：HDR 环境、显式光源识别、开关灯实验。

屏幕朝向待测物时，用户看不见 Overlay，改用语音、触觉及提示音，自动采集。前后摄像头切换后，通过人工标记、已知几何和 IMU 初值进行坐标注册，不假设 ARKit 世界坐标连续。

```cpp
struct PhysicalObject {
    ObjectId id;
    ProbabilisticTransform transform;
    ProbabilisticGeometry geometry;
    std::vector<MaterialRegion> materials;
    CollisionRepresentation collision;
    std::vector<Joint> joints;
    ObservationReferences observations;
};
struct MaterialRegion {
    SurfaceRegion region;
    TextureHandle baseColor, normalMap, roughnessMap;
    EstimatedParameter<float> metallic, specular, ior, transmission, anisotropy;
    std::optional<SpectralReflectance> spectrum;
    MaterialHypothesis hypothesis;
    ObservationReferences observations;
};
struct Environment {
    ProbabilisticGeometry geometry;
    std::vector<PhysicalObject> objects;
    std::vector<PhysicalLightSource> lights;
    std::vector<EnvironmentProbe> lightProbes;
    SkyModel sky;
};
```

材质不确定性同样保留参数相关性、联合分布或离散假设。可将不同材质假设渲染给用户选择，或通过新观测区分。

修订开发计划 P0 设备、采集及 Replay；P1 Metal、文具及摄影测量；P2 参数几何与概率图；P3 主动 Overlay；P4 OLED / Reflectometry / Photometric Stereo / Deflectometry；P5 SVBRDF；P6 环境光；P7 Path Tracing；P8 联合优化。P0 即进行 OLED 小实验。

尚待验证：iPhone 16 Pro 屏幕光度、前摄线性响应及近距离对焦、曝光和显示同步、MultiCam 组合。最终抽象为 Task-driven Active Measurement、Probabilistic Physical Reconstruction、Physically Based Scene Simulation；统一概念是 Active Experiment，用户和设备的操作都是已知干预。

---

## 05. Personalisation 与闪光灯

### User（原文）

> 「我们甚至可以允许用户录入自己家中某把尺、某个三角板的实际规格，建立一个 CalibrationTargetLibrary。」这个很棒，我们可以考虑多 personalise，毕竟我们已经决定了 human in loop。
> 「前后置摄像头切换后的坐标注册则通过人工标记、已知几何以及 IMU 位姿初值来解决。不能假定切换摄像头后 ARKit 的世界坐标系仍然连续有效。」是的以及我们也可以加上普通的闪光灯辅助测量

### Assistant（整理）

将 Personalisation 提升为测量系统的基础能力。充分利用用户现有工具、已知信息和历史观测，不要求所有用户遵循同一采集流程。后置闪光灯也作为独立主动测量光源。

#### Personal Measurement Toolkit

将 CalibrationTargetLibrary 扩展至钢尺、卷尺、三角板、量角器、水平尺、A4 纸、标准卡片、便利贴、方格纸、灰卡、色卡、镜子、手电筒、台灯、蓝牙激光测距仪等。按需登记，一次登记后长期复用。工具档案包含实际规格、标称或实测来源、厚度、测量不确定性、光源属性、使用记录、标定状态。

允许工具相互标定：钢尺量三角板、钢尺和三角板校准打印标记、已知平面检查尺子变形。但要记录依赖，最终源自同一尺度基准的工具不具备独立尺度信息。

#### Flash / Torch

- `AVCapturePhotoSettings.flashMode`：瞬时高亮照片。
- `AVCaptureDevice.setTorchModeOn(level:)`：连续照明和多强度采样。0–1 是相对控制量，实际输出受到硬件和温度影响。

后摄灯允许用户看到 Overlay。手机移动使入射与观察方向一起改变；2018 年手机视频 SVBRDF 研究可作为 baseline。外部手电筒则能独立改变光源方向，与摄像头位置解耦。

| 光源       | 主要特点                                                 |
| ---------- | -------------------------------------------------------- |
| 后置闪光灯 | 较高亮度，支持 Overlay，大范围及暗区采集，方向和观察耦合 |
| OLED       | 可编程 RGB、空间 Pattern，适合近距离及镜面，屏幕面向物体 |
| 外部手电筒 | 光源方向独立，用户可操作，需校准                         |
| 房间灯     | 可独立开关、适合大场景及光源分离                         |

Flash / No-Flash pair：相似位姿采集开灯和关灯，配准、线性光度校正后作差。用于反射属性、提高暗部 SNR、区分高光和固定纹理、材料分类、阴影检测凸起、Base Color 估计，以及柜底或桌底暗区。镜面高光可能饱和，应依材质决定是否采用或拒绝观测。

#### MeasurementProfile

本地维护用户可用工具、手持稳定性、补拍或尺量偏好、精度需求、历史标定、既有资产及稳定空间锚点。系统可以选择用户更容易完成的高信息增益操作，而不是统一的采集路径。

$$a^*=\arg\max_a\frac{\mathbb E[\Delta U(a)]}{w_tT(a)+w_eE(a)+w_hH(a)}.$$

其中信息改善、时间、能耗和人力负担共同决定下一实验，权重反映用户偏好。

#### ActiveExperiment 统一抽象

```cpp
struct ActiveExperiment {
    ExperimentId id;
    std::vector<ParameterId> targetParameters;
    SensorConfiguration sensors;
    IlluminationConfiguration illumination;
    std::vector<CalibrationTargetId> references;
    std::vector<UserAction> requiredActions;
    CaptureConditions conditions;
    CaptureSequence sequence;
    ExpectedInformationGain informationGain;
    EstimatedCost cost;
};
enum class ExperimentType {
    MultiViewGeometry, PlanarMeasurement, ScaleCalibration, AngleCalibration,
    FlashNoFlash, MultiIntensityIllumination, MultiViewReflectometry,
    ScreenPhotometricStereo, ScreenDeflectometry, ExternalLightCapture,
    EnvironmentLightIsolation, ManualMeasurement, UserHypothesisConfirmation
};
```

P0 加入 Torch 亮度扫描、Flash / No-Flash、白色平面多距离、镜面光源标定、OLED RGB、OLED Fringe、前后摄坐标注册、文具交叉标定及 Metal 性能实测。闪光灯光度、光谱、空间分布需要自行标定。

形成设计原则：Human-in-the-loop by design；Personalised instrumentation；Uncertainty-aware；Progressive precision；GPU-first, energy-aware；Observation-first；Physically grounded。

Observation-first：保留原始观测及元数据，今天的尺子照片、闪光灯视频或屏幕 Pattern 图像未来可以用更好的算法重新解算，无需重新扫描住宅。

---

## 06. Observation-first、存储限制与正式 Spec

### User（原文）

> observation-first 不过需要考虑系统内的存储容量限制，也许可以支持外置存储设备。据此我们出一个 spec 吧，覆盖我们讨论的所有问题和设计思路

### Assistant（整理）

形成配套文档 [`SPEC.md`](SPEC.md)，Technical Specification v0.1（2026-12-11）。包括产品范围、交互、iPhone 16 Pro 传感器、个性化工具库、几何、不确定性、材质、光照、GPU 架构、存储、数据契约、研发路线、开放决策和参考文献。正式规范以 SPEC.md 为准，本记录说明设计由来。

统一架构：

```text
ARKit / AVFoundation / Human Input
                   |
          Observation Store
                   |
       Metal / MPS / Core ML
                   |
  Factor Graph & Physical Inference
                   |
  Probabilistic Physical Scene Graph
           /                 \
 Active Experiment Planner   Scene Simulation
           |
   Human-in-the-loop feedback
```

#### Observation-first 不等于永久保留全部数据

容量估算（十进制单位，近似值）：12 MP YUV420 约 18 MB/张；48 MP RGB8 约 144 MB/张；1080p 30 FPS 未压缩 YUV420 约 5.6 GB/分钟；320 × 240 Float32 深度 30 FPS 约 0.55 GB/分钟；1000 张每张 4 MB 的关键帧约 4 GB。

| 等级            | 内容                                               | 策略         |
| --------------- | -------------------------------------------------- | ------------ |
| E0 核心观测     | 高分辨率关键帧、深度、标定、人工测量、主动材质序列 | 优先长期保留 |
| E1 支撑观测     | 跟踪帧、短视频、多目序列                           | 按预算保留   |
| E2 调试         | 重复帧、失败帧、高频流及性能记录                   | 临时保留     |
| D0 权威派生模型 | 参数几何、协方差、用户编辑、版本及证据引用         | 长期保留     |
| D1 可重建缓存   | 描述符、TSDF、Mesh、渲染及中间计算                 | 优先回收     |

三级物理存储：Hot（内部工作集及缓冲）、Warm（外置 SSD 历史观测及重算）、Cold（可迁移项目档案）。iPhone 16 Pro USB 3 标称最高 10 Gb/s；iOS 支持文件选择器授权外置目录并保存访问 bookmark。实际写入速度、供电、文件系统及断连行为需实测。

要求：拔盘仍可查看、编辑和排布已建立的本地模型；按块存储并 SHA-256 校验、断点恢复及去重；写入不足时暂停或内部缓冲降级，不静默丢失；校验归档完成才允许释放内部数据；删除前说明失去的重算能力。

预算示例：2000 张 × 5 MB = 10 GB；20 分钟 × 50 Mbps 视频 = 7.5 GB；20 分钟连续 320×240 Float32 30 FPS 深度 = 11.06 GB；30 组材质实验 × 48 帧 × 12 MB = 17.28 GB；合计约 45.84 GB，未计额外缓存、模型及安全预留。默认宜采用精选关键帧及必要的短序列，而非持续无压缩记录。

#### 研发路线与开放决策

| 阶段 | 核心内容                                                                      |
| ---- | ----------------------------------------------------------------------------- |
| P0   | iPhone 16 Pro 数据采集、Replay、标定、外置存储、OLED、闪光灯、Metal Benchmark |
| P1   | 高精度局部测量、文具、摄影测量和 GPU 图像处理                                 |
| P2   | 概率几何、Factor Graph、未知表面、人工编辑                                    |
| P3   | 主动测量、Overlay、个人工具库、布局及碰撞（MVP 边界）                         |
| P4   | 主动材质测量与 MultiCam                                                       |
| P5   | SVBRDF、PBR、逆向渲染                                                         |
| P6   | 环境光、HDR、显式光源                                                         |
| P7   | 全局光照与物理模拟                                                            |
| P8   | 联合优化及按需自定义 VIO                                                      |

提案而非既定决定：项目名称、Swift + Metal + C++ 的模块边界、SQLite、独立 Blob + Manifest、最低 iOS 版本、默认本地及可选归档、外盘直接采集时机、GPU FP32 / CPU FP64 边界、精度验收阈值、桌面重算产品化。无真机测试，因此 MultiCam、OLED、前摄、闪光灯、外盘及最终精度均是待验证事项。

推荐最先实现 Sensor Capture & Replay Harness，使真实观测可复用、算法可独立迭代，后续拆分 architecture、experiments、schemas、decisions 等仓库文档。

---

## 07. 讨论记录归档

### User（原文）

> 可以把我们的对话也放在一个单独的文件里吗？

本文件应与 SPEC.md 一同保存，以保留设计决策背后的讨论脉络。它不是原始聊天数据的逐字导出；如需正式逐字存档，应另行保留原始会话导出。
