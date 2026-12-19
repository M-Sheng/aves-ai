# Aves AI Desktop（电脑独立版）

面向 Windows 电脑的二次元美图人物分类工具。它把图库索引、角色识别、按角色筛选和标签维护全部放在电脑本机完成，**不依赖 Android 手机、ADB、局域网服务或原来的 `wd14_albumcat` 电脑端脚本**。

界面只在 `127.0.0.1` 上启动，不会向局域网开放端口。首次启动会打开本机页面；图片原文件只会被读取，不会被上传、移动或改写。

## 功能

- 选择电脑里的任意文件夹，递归扫描 JPG / PNG / WebP / BMP / GIF / TIFF / AVIF 美图
- 使用与手机端同款的 **WD14 ConvNeXt v3 QUInt8、256×256** 模型，本机 CPU 推理，最多 8 线程
- 自动识别人物并归类，展示 10,861 个标签中的角色 / 作品 / 分级 / 普通标签
- 按角色筛选图库、按中文或英文角色名搜索、按已分类 / 未分类筛选
- 手动补充标签；单张图片标签改名、删除；清空单张或整库 AI 分类，手动标签保留
- 角色和标签支持中文 / English 显示切换，内部保留英文规范名，搜索和筛选不失效
- 批量识别支持 1 / 2 / 4 / 8 / 16 张一批，随时停止；当前批次完成后立即结束并保留已完成结果
- 分类记录存入独立的 SQLite 数据库，不使用手机端数据库，也不修改原图

## 直接运行（电脑独立版）

Windows 便携包（约 144 MB，已内置模型和运行环境）：[下载 AvesAIDesktop-1.0.0-win64.zip](https://github.com/M-Sheng/aves-ai/releases/download/desktop-v1.0.0/AvesAIDesktop-1.0.0-win64.zip)

发布包（解压即用）包含：

```text
AvesAIDesktop/
├─ AvesAIDesktop.exe          # 双击启动，自动打开本机界面
├─ models/                    # 已内置 106 MB ConvNeXt 模型与标签表
├─ _internal/                 # Python / ONNX Runtime 运行时
└─ 使用说明.txt
```

双击 `AvesAIDesktop.exe`，浏览器会打开本机页面。无需安装 Python，也无需联网下载模型。页面右上角“退出”会停止本机服务；图库和分类结果会自动保存。

## 从源码运行

环境要求：Windows 10/11、Python 3.11+。

```powershell
cd desktop
python -m venv .venv
.\.venv\Scripts\python.exe -m pip install -r requirements.txt
.\.venv\Scripts\python.exe -m aves_desktop
```

仓库根目录已有 `.venv` 时，也可以直接运行 `desktop\run.cmd`。

常用参数：

```powershell
python -m aves_desktop --data-dir D:\AvesData --port 8765 --no-browser
python -m aves_desktop --model-dir D:\models\wd14 --provider cpu
```

- `--data-dir`：自定义数据库、缩略图缓存和模型下载目录
- `--model-dir`：指定包含 `wd_convnext_v3_q8_256.onnx` 和 `wd_convnext_v3_tags.csv` 的模型目录
- `--port`：本机页面端口，默认 `8765`；被占用时会自动换空闲端口
- `--no-browser`：只启动本机服务，不自动打开浏览器
- `--provider`：`cpu`（默认）、`dml` 或 `cuda`（需要安装对应 ONNX Runtime）

源码模式如果 `desktop/models/` 没有模型，可在页面右上角“设置 → 本机模型”点击下载；下载到用户数据目录 `%LOCALAPPDATA%\AvesAIDesktop\models` 后即可离线使用。

## 数据与隐私

- 页面与 API 只监听 `127.0.0.1`，每次启动生成一次性本机会话令牌
- 缩略图和预览缓存都在本机数据目录，原图只读
- SQLite 默认位置：`%LOCALAPPDATA%\AvesAIDesktop\library.db`
- 日志：`%LOCALAPPDATA%\AvesAIDesktop\logs\aves-desktop.log`
- 清除浏览器数据不会删除图库记录；移除图库也只删除 Aves AI 的索引和分类记录，不删除图片文件

## 模型与性能

| 项目 | 当前实现 |
| --- | --- |
| 模型 | WD14 ConvNeXt v3 QUInt8，256×256 输入 |
| 标签 | 10,861 个：2,751 角色 / 8,106 通用 / 4 分级 |
| 推理 | ONNX Runtime，本机 CPU，默认使用最多 8 线程 |
| 批量 | 1 / 2 / 4 / 8 / 16，默认 8 |
| 本机基准 | 4 线程基准约 94 ms/张；实际速度取决于 CPU、图片尺寸和缓存状态 |
| 首次模型 | 约 106 MB；便携包已内置，源码模式可一键下载 |

## 目录结构

```text
desktop/
├─ aves_desktop/          # 独立电脑版源码
│  ├─ app.py              # 仅本机 HTTP 服务与 API
│  ├─ tagger.py           # 256px ConvNeXt 推理与标签解析
│  ├─ model_manager.py    # 模型定位、下载与 256px 补丁
│  ├─ store.py            # 独立 SQLite 图库与标签编辑
│  ├─ image_cache.py      # 按需生成缩略图 / 预览
│  ├─ job.py              # 批量识别任务、进度、预计时间与停止
│  └─ data/               # 无外部 CDN 的本地界面与翻译表
├─ models/                # 本地模型（不提交到 Git）
├─ tests/                 # 单元测试与真实模型集成测试
└─ tools/                 # 翻译表与 Windows 打包脚本
```

## 测试

```powershell
cd desktop
..\.venv\Scripts\python.exe -m pytest tests -q
```

模型存在时测试会验证 10,861 维输出、HTTP API、批量识别、手动标签与清空 AI 标签流程。
