# Aves AI

**二次元美图人物分类工具：提供相互独立的 Android 手机版与 Windows 电脑版，原图不上传，在本地识别人物并整理图库。**

[![Latest release](https://img.shields.io/github/v/release/M-Sheng/aves-ai?display_name=tag&sort=semver&label=release)](https://github.com/M-Sheng/aves-ai/releases/latest)
![Android](https://img.shields.io/badge/platform-Android-3ddc84?logo=android&logoColor=white)
![Windows](https://img.shields.io/badge/platform-Windows-0078d4?logo=windows&logoColor=white)
![Model](https://img.shields.io/badge/model-WD14%20ConvNeXt%20v3%20INT8-ff69b4)
![License](https://img.shields.io/badge/license-MIT%20%2B%20BSD--3--Clause-blue)

[下载最新 APK](https://github.com/M-Sheng/aves-ai/releases/latest) · [问题反馈](https://github.com/M-Sheng/aves-ai/issues) · [查看源码](https://github.com/M-Sheng/aves-ai)

<p align="center">
  <img src="docs/evidence/bilibili-cover.png" alt="Aves AI 手机本地动漫角色打标" width="100%" />
</p>

## 项目说明

本项目是在最初的开源项目 [wd14_albumcat](https://github.com/Shuul0707/wd14_albumcat) 基础上进行的 Android 移动端重构与持续优化，并非原样搬运旧项目。

旧方案主要依靠电脑或局域网服务配合打标；当前版本把模型下载、手机本机批量推理、角色筛选、标签中英文切换和标签管理整合进 App，围绕“手机相册里已经有几千张二次元图片”这一实际场景重新设计。此页面的功能说明、性能参数与界面截图均按当前仓库版本重新整理。

## 电脑独立版：Aves AI Desktop

仓库同时提供一个完全独立的 Windows 电脑版 [desktop/](desktop/README.md)。它不复用 Android 代码或手机端数据库，也不需要 ADB、局域网配对或原 `wd14_albumcat` 电脑端脚本：

- 独立本机界面、SQLite 图库与缩略图缓存，只监听 `127.0.0.1`
- 自带 256px ConvNeXt 本机模型与 10,861 个标签，支持中文角色名、按角色筛选和手动标签维护
- 内置 Python 运行时与 106 MB 模型的 Windows 便携包（解压即用，无需安装 Python）：
  [下载 AvesAIDesktop-1.0.1-win64.zip](https://github.com/M-Sheng/aves-ai/releases/download/desktop-v1.0.1/AvesAIDesktop-1.0.1-win64.zip)

电脑版与手机版独立构建、独立保存数据，也使用独立的 Release 标签发布。详细使用方法见 [desktop/README.md](desktop/README.md)。

## 当前版本能做什么

- **手机本机打标**：使用 WD14 ConvNeXt v3 QUInt8 模型，输入 256×256，ONNX Runtime 直接在手机 CPU 上推理，使用 4 个推理线程并关闭空闲自旋，降低持续发热。
- **原图不上传**：只读取本机缩略图；照片原文件不会被上传，也不会被改写，标签保存在 Aves 自己的数据库中。
- **首次下载，之后离线**：手机模型约 106 MB，首次使用时联网下载一次；安装完成后即使断网也能继续打标、筛选和编辑标签。
- **批量处理与即时停止**：默认同时读取 8 张缩略图，可选 1 / 2 / 4 / 8 / 16 张；点击“停止”后不再取新图，当前图片处理完就结束，已经完成的标签全部保留。
- **多人图角色上限可调**：每张图片最多识别的角色数可在 1–20 之间自行设置，默认 3 个，适合角色较多的多人图。
- **后台继续分类**：开始识别后交给 Android WorkManager 前台工作线程和独立后台引擎执行，切到其他应用、回到桌面或锁屏后仍会继续保存结果；通知栏实时显示进度和停止按钮，返回打标签页面会自动接回当前任务。
- **大图库批量迁移**：批量移动、重命名数百张图片时使用单事务写回，并跳过本应用自身操作产生的重复 MediaStore 回调，避免返回主界面时重复刷新造成卡顿或闪退。
- **角色标签中英文切换**：`角色|古明地觉`、`角色|芙兰朵露` 等角色名可按中文显示，切换只影响界面，内部仍保留英文规范名，搜索和筛选不会失效。
- **按角色筛选图库**：把数千张图片按 `角色|...` 标签聚合，点进某个角色即可查看全部对应图片。
- **标签可手动维护**：支持手动添加标签、单张图片改名或删除标签、永久禁用某个标签，以及清空当前图片或全部 AI 标签；输入中文前缀时会自动匹配图库已有标签并给出候选项，点击即可填入；清理操作带确认，不改动照片文件。
- **角色来源筛选**：可以只识别东方Project、原神、VOCALOID 等指定来源大分类中的角色，也可以永久禁用不需要的标签。
- **正式版不含本地训练**：已移除不可用的本地原型学习、自训练和联网角色检索入口；新角色通过内置扩展模型直接识别，避免占用内存与反复发热。

## 真实界面

以下均来自当前版本的手机界面，使用最新未遮挡图库截图展示真实分类与筛选效果。

<table>
  <tr>
    <td align="center" width="33%">
      <a href="docs/evidence/tag-library.jpg"><img src="docs/evidence/tag-library.jpg" alt="标签库按角色聚合" width="100%" /></a><br />
      <sub>整体展示：最新标签库页面（角色自动聚合与数量统计）</sub>
    </td>
    <td align="center" width="33%">
      <a href="docs/evidence/character-filter.jpg"><img src="docs/evidence/character-filter.jpg" alt="按角色筛选媒体集" width="100%" /></a><br />
      <sub>按“角色|古明地觉”筛选出的真实合集</sub>
    </td>
    <td align="center" width="34%">
      <a href="docs/evidence/character-tags.jpg"><img src="docs/evidence/character-tags.jpg" alt="角色标签卡片" width="100%" /></a><br />
      <sub>角色标签卡片：每个角色一眼可见</sub>
    </td>
  </tr>
  <tr>
    <td align="center" width="50%">
      <a href="docs/evidence/ai-tagging.jpg"><img src="docs/evidence/ai-tagging.jpg" alt="手机本地 AI 打标设置" width="100%" /></a><br />
      <sub>本机识别设置：角色中文、只标角色、缩略图并发与停止</sub>
    </td>
    <td align="center" width="50%">
      <a href="docs/evidence/manage-tags.jpg"><img src="docs/evidence/manage-tags.jpg" alt="手动添加、改名和删除标签" width="100%" /></a><br />
      <sub>手动补标签、单张改名/删除、清空 AI 标签</sub>
    </td>
  </tr>
</table>

## 模型与速度

| 项目 | 当前实现 |
| --- | --- |
| 标签模型 | WD14 ConvNeXt v3 QUInt8 |
| 输入尺寸 | 256×256（旧方案 ViT 为 448×448） |
| 标签数量 | 10,870 个：2,760 角色 / 8,106 通用 / 4 分级 |
| 手机推理 | ONNX Runtime，手机 CPU，4 线程（关闭空闲自旋） |
| 模型大小 | 约 106 MB，首次联网下载一次，之后离线 |
| 批量大小 | 1 / 2 / 4 / 8 / 16，默认 8 |
| 每图角色上限 | 1–20 个，默认 3 个，可在 AI 打标签页面调整 |
| 本地基准 | 旧 448px ViT 约 873 ms/张 → 新 256px ConvNeXt INT8 约 95 ms/张，约 9× 提速（本机 4 线程基准） |

> 实际速度会随手机 CPU、图片缓存状态、是否已有标签以及所选批量大小变化。上表基准用于对比本次模型与推理链路优化前后的差异。

## 下载与使用

1. 打开 [Releases 最新版本](https://github.com/M-Sheng/aves-ai/releases/latest)，下载 `aves-ai-1.20.1-arm64-release.apk`。
2. 安装后进入 **AI 打标签** 页面，首次使用会下载约 106 MB 的手机模型；下载完成后即可断网使用。
3. 选择“只标角色”和“跳过已经有标签的图片”，按需要调整“每张图片最多识别几个角色”和“同时取几张缩略图”，然后点击 **开始本地打标签**。
4. 在 **标签** 页面点击 `角色|...` 即可查看对应角色合集；需要单张修改时回到 **AI 打标签** 页面，在“编辑单张图片标签”中改名、删除或手动补充。

当前 APK 为 AOT release 优化构建（约 69 MB），应用名 `Aves`，包名仍为 `com.albumcat.photolab.debug`，支持 `arm64-v8a`；它与原版 Aves 使用不同包名，可以共存，也可以直接覆盖安装此前的正式版并保留本地数据库、设置和标签。

## 数据与隐私

- 打标过程只在本机 CPU 上完成，不上传原图或缩略图。
- 标签写入 Aves 本地数据库，不修改照片文件本身。
- 只有首次下载模型需要访问网络；之后可以完全离线使用。
- 标签清理前会弹出确认，单张编辑只影响当前选中的图片。

## 仓库结构

| 目录 | 说明 |
| --- | --- |
| `aves/` | Android 版 Aves fork，包含手机端模型下载、原生推理、批处理与标签界面 |
| `src/`、`tools/`、`plugins/` | 原有 Python 侧工具与配套脚本，保留供模型准备、规则测试与兼容使用 |
| `docs/` | 当前功能文档与真实界面截图 |
| `tests/` | 自动测试 |

## 开源许可与来源

- 根目录 [MIT License](LICENSE) 覆盖本项目相关代码，并保留原作者 `Shuul0707` 的版权声明。
- `aves/` 是 [Aves](https://github.com/deckerst/aves) 的 fork，继续遵循 [BSD 3-Clause License](aves/LICENSE) 和 [FORK.md](aves/FORK.md)。
- 更完整的许可范围见 [NOTICE.md](NOTICE.md)。
- WD14 模型权重不保存在本仓库，使用前请遵循其 [Hugging Face 模型页](https://huggingface.co/SmilingWolf/wd-convnext-tagger-v3) 的许可与使用条款。

欢迎提交 Issue 或 Pull Request，一起把这套手机本地的二次元图库整理工具做得更快、更好用。
