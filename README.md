# SR行车记录仪（iOS 原生，侧载自用）

手机架在中控台上用的 SR 实时感知 + 行车记录仪。横屏车机中控风格：左侧 SR 俯视图，右侧后置摄像头实景，底部控制栏。

## 功能

- **SR 实时感知（无模拟数据）**：YOLOv8 CoreML 模型（底部「模型」菜单可切换 n/s/m 对比：n 最快、s 更准、m 最准最慢，即时生效并记忆选择；SR 区显示当前模型、推理耗时与检出数）在手机本地实时识别汽车 / 货车 / 公交 / 摩托 / 自行车 / 行人 / 交通灯，摄像头画面画检测框（类别 + 置信度 + 估算距离），目标按方位/远近映射到左侧 SR 俯视图（车道参考线、10–50m 距离圈），本车道近距离目标变黄/红提醒。
  - 这是单摄像头视觉感知，距离为估算值，**不能替代驾驶判断**，请勿依赖它做行车决策。
- **行车记录**：循环分段录制（1/2/3 分钟可选，保留最近 6 段未锁定，超出自动覆盖最旧的）、紧急锁定当前片段、时间 + GPS 车速 + 坐标水印烧录进视频、片段列表回放 / 保存到相册 / 分享。
- **LiDAR 深度测距（Pro 机型）**：底部「LiDAR」开关。开启后用 ARKit `sceneDepth` 深度图对每个检测框中心区域采样中位数，6 米内目标显示 **LiDAR 实测**距离，SR 俯视图按实测距离映射；更远目标超出 LiDAR 可靠范围，自动回退单目估算，界面逐目标标注「LiDAR实测 / 估算」。不支持 LiDAR 的设备开关置灰，自动单目估算。
- **多摄像头（广角 + 超广角）**：底部「多摄」开关。支持 `AVCaptureMultiCamSession` 的设备同时开两颗后置摄像头，主摄画面做检测 + 录制，第二路画中画预览，点画中画切换主摄；切到超广角时 SR 感知视野更宽（约 107°），距离/方位估算按超广角视场角计算。不支持多摄的设备开关置灰，单摄运行。
- **GPS 车速**：真实定位速度，无定位显示 `--`。SR 地面/车道线按真实车速滚动、自车轻微浮动，静止时停住（无定位不滚动）。
- **前车过近提示音**（2.1 新增）：本车道前车距离过近立即蜂鸣提醒（LiDAR 实测距离优先），按车速时距 + TTC 近似分黄/红两级：黄级单鸣（冷却 2.5 秒）、红级双鸣（冷却 0.9 秒），SR 同步黄框/红闪 + 横幅显示距离。底部「提示音」开关默认开并记忆；车速 <5 km/h 或无定位不鸣（极近 <3m 只短鸣一次防堵车吵闹）。辅助提醒，不能替代驾驶判断。
- **屏幕常亮**；切后台/锁屏自动停录保存，回前台弹窗提示中断并可一键重录。
- 录制不含音频（避免占用麦克风权限）。
- 模型加载失败时界面明确提示，行车记录功能不受影响。

## 模式取舍（LiDAR / 多摄 / 单摄互斥）

同一颗后置广角摄像头不能被多方同时占用：ARKit 开启后会独占广角，无法与 `AVCaptureSession` 并存。因此三种模式互斥切换，录制管线共用：

- **单摄 / 多摄模式**：`AVCaptureSession`（多摄时为 `AVCaptureMultiCamSession`）供帧。
- **LiDAR 模式**：停掉 `AVCaptureSession`，改由 `ARSession` 的 `capturedImage` 供帧（中心裁 16:9、缩放到 1280x720 后喂检测 + 录制），`sceneDepth` 深度图只用于测距。预览显示处理后的帧，保证检测框对齐。
- 切换模式时正在录制的片段先落盘保存，随后在新模式下自动开新片段（循环分段 / 水印 / 紧急锁定不变）。
- LiDAR 有效距离约 5–6 米，行车场景多数目标更远，实测主要覆盖近距离目标（跟车、并线车辆等）；这也是界面逐目标标注距离来源的原因。
- 多摄模式下第二路只做预览，不单独录制；录制始终跟随主摄。

## 模型

YOLOv8n/s/m 三个 CoreML 模型（zip 约 6/21/48MB）**不提交进仓库**，由 GitHub Actions 构建时从公开地址下载并放入工程，IPA 体积相应增大：

- 地址：https://huggingface.co/hugging-mac/yolov8-coreml/resolve/main/yolov8{n,s,m}.mlpackage.zip
  （Ultralytics YOLOv8 的 CoreML 转换版，640 输入、原始输出，app 内自行解码 + NMS，三模型共用解码逻辑）
- 下载失败时 workflow 会报错并说明，不会产出缺模型的包蒙混过关。

YOLOv8 遵循 Ultralytics 的 AGPL-3.0 许可，本工程仅供个人自用。

## 出包（GitHub Actions）

1. 把本工程推到自己的 GitHub 仓库 `main` 分支（或在 Actions 页手动 Run workflow）。
2. workflow（macos-15）自动：下载模型 → XcodeGen 生成工程 → 无签名构建 → 打包 `SRDashcam-unsigned.ipa`。
3. 在运行页 Artifacts 下载 `SRDashcam-unsigned-ipa`，解压得到 IPA。

## 安装（AltStore，自己 Apple ID 签名）

1. 电脑装 AltServer（altstore.io），手机装 AltStore，按官网指引完成配对。
2. 把 IPA 传到手机，在 AltStore 的 My Apps 里点 `+` 选择 IPA，用自己的 Apple ID 签名安装。
3. 免费 Apple ID 签名 **7 天过期**，AltStore 在同一 Wi-Fi 下会自动续签；免费账号最多同时装 3 个侧载 app。
4. 备选：Sideloadly（电脑连接手机签名安装），同样 7 天续签。
5. 首次打开允许摄像头、定位权限；横屏架在中控台上使用。

## 本地 Mac 构建

```bash
brew install xcodegen
# 先把 yolov8n.mlpackage 放到 SRDashcam/ 目录下
xcodegen generate
open SRDashcam.xcodeproj
```

在 Xcode 里选自己的 Personal Team 签名后真机运行（模拟器没有摄像头，感知/录制需真机验证）。

## 工程结构

- `SRDashcam/ContentView.swift` — 中控主界面（SR + 实景 + 控制栏）
- `SRDashcam/SRView.swift` — SR 俯视图绘制
- `SRDashcam/CameraManager.swift` — 摄像头会话（单摄/多摄/LiDAR 模式切换）、循环分段录制、水印烧录、片段管理、距离融合
- `SRDashcam/LiDARManager.swift` — ARKit sceneDepth 深度采样、capturedImage 帧转换
- `SRDashcam/Detector.swift` — YOLOv8 n/s/m 切换加载、原始输出解码、NMS、距离/方位估算
- `SRDashcam/LocationManager.swift` — GPS 车速与水印文本
- `SRDashcam/CollisionAlert.swift` — 前车过近分级预警（时距 + TTC）与蜂鸣合成
- `SRDashcam/ClipsView.swift` — 片段列表、回放、存相册、分享
- `project.yml` — XcodeGen 配置（iOS 16+，横屏，权限说明中文）
