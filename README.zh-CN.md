<p align="center">
  <img src="assets/brand/AppIcon.svg" width="96" height="96" alt="">
</p>

<h1 align="center">Limbri · 枝序</h1>

<p align="center">
  <strong>让想法自由生长。</strong><br>
  用 <a href="https://github.com/anomalyco/blood">Blood</a> 编写的原生 Mac 思维导图应用。<br>
  离线编辑，无需账号。
</p>

<p align="center">
  <a href="#快速开始">快速开始</a> ·
  <a href="#为什么用-blood">为什么用 Blood</a> ·
  <a href="docs/images/templates.png">模板预览</a> ·
  <a href="docs/guide.md">使用指南</a> ·
  <a href="README.md">English</a>
</p>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/editor-dark.png">
  <img src="docs/images/editor.png" width="100%" alt="Limbri 编辑器。左侧大纲与画布上的四条分支对应，右侧可调整选中主题的样式。">
</picture>

## 快速开始

**[下载 v0.0.6 预览版（DMG）](https://github.com/Jet-SI/limbri/releases/download/v0.0.6/Limbri-0.0.6-macOS-arm64.dmg)** · Apple Silicon · macOS 15 或更高版本

打开 DMG，将 Limbri 拖到「应用程序」，推出镜像后启动。预览版使用临时签名，未经 Apple 公证，macOS 可能阻止打开。[查看发布说明](https://github.com/Jet-SI/limbri/releases/tag/v0.0.6)

界面默认跟随系统。按 <kbd>⌘,</kbd> 打开「设置 → 常规 → 语言」，可切换简体中文和 English。切换语言不会改动已有导图。

<details>
<summary>从源码运行或打包</summary>

安装 Xcode 命令行工具，下载或克隆源码，在项目根目录运行

```sh
./scripts/blood run
```

首次运行会下载并校验 Blood 0.0.26，安装在项目内的 `target/blood-sdk/`。中断后重新运行即可续传，也可以[使用本地 SDK 压缩包](src/README.md#首次安装)。

运行 `./scripts/package-macos-dmg.sh` 可在 `target/blood/` 生成[本地安装镜像](docs/macos-packaging.md#生成-dmg)。

</details>

### 把三行文字变成一条分支

打开「文件 → 打开示例导图」，单击「灵感」下的「收集素材」。复制下面三行，按 <kbd>⌘V</kbd> 粘贴。

```text
访谈录音
现场照片
读书摘录
```

每行都会变成一个子主题。右击「收集素材」，选择「分享分支… → 导出 PNG」，就能单独发出这部分内容。

<p align="center">
  <img src="docs/images/branch.png" width="500" alt="导出的收集素材分支，包含访谈录音、现场照片和读书摘录三个子主题。">
</p>

## 用键盘写，用画布整理

**分支编辑**　多选后可整组移动或复制，也可以直接粘贴带缩进的 Markdown 大纲。按 <kbd>⌘1</kbd> 打开大纲浮层，<kbd>⌘3</kbd> 打开迷你地图，<kbd>⌘4</kbd> 聚焦分支，<kbd>⌘5</kbd> 切换左侧 AI 助手。双击标题可单独设置几个字的格式，还能在不同导图间复用配色和风格。[查看操作说明](docs/guide.md#样式与模板)

从 v0.0.3 起支持[应用内更新](docs/guide.md#应用内更新)。在「设置 → 关于」手动检查或开启自动检查（启动时及每 24 小时），在「设置 → 更新日志」离线查看版本变化。v0.0.2 及更早版本需先手动升级一次。

- **接着写**　按 <kbd>Tab</kbd> 添加子主题，按 <kbd>回车</kbd> 添加同级主题。拖动整条分支调整层级，框选多个主题一起改样式。
- **换个视角**　在 18 种布局和 8 套配色间切换。用关联线连接不同分支，用外框和概要归纳一组想法。
- **找回上下文**　一份文件可包含多张画布。按 <kbd>⌘F</kbd> 跨画布搜索标题、备注、链接和标签，按 <kbd>⇧⌘0</kbd> 看全图。
- **保留修改记录**　按 <kbd>⌘S</kbd> 保存到本地。可从「文件 → 历史版本」找回旧内容，意外退出后可恢复已确认的编辑。

## 为什么用 Blood

从主题树到编辑器界面，Limbri 都用 [Blood](https://github.com/anomalyco/blood/blob/v0.0.26/README.md) 编写。Blood 在编译时检查所有权，直接生成 Apple Silicon 机器码，运行时无需垃圾回收器。

**小巧的原生应用**　v0.0.3 的主程序约 **2.5 MB**，含更新框架、图标和模板的 `Limbri.app` 约 **6.5 MB**。打包后即可独立运行，无需另装 Blood。窗口、中文输入和剪贴板由 AppKit 提供。

**平移时不重排**　Limbri 用 Blood 算出每个主题的位置。平移和缩放时，[画布](src/ui/canvas.blood)复用[布局结果](src/editor/layout.blood)，跳过视野外的主题与连线，再交给 macOS 绘制。

**编辑逻辑可单独测试**　Blood 用 `needs { Mac }` 标出函数对[系统接口](src/macos/platform.blood)的依赖。判断分支能否移动到另一个主题下，只需要[操作主题树](src/model/tree.blood)，可以直接测试，无需打开窗口。

**文件格式有据可查**　Blood 从[文档结构](src/model/document.blood)生成 JSON 读写代码。遇到未知字段或不支持的版本时，Limbri 会停止打开文件，避免再次保存时丢失内容。

<details>
<summary>复测应用体积与画布性能</summary>

在项目根目录打包，按文件字节数求和。体积按十进制 MB 计算，包含应用资源，不含构建工具链。不同系统和签名可能略有差异。

```sh
./scripts/package-macos-app.sh
app=target/blood/Limbri.app
stat -f%z "$app/Contents/MacOS/Limbri"
find "$app" -type f -exec stat -f%z {} + | awk '{total += $1} END {print total}'
"$app/Contents/MacOS/Limbri" --bench
```

[基准测试](src/diagnostics/smoke.blood)在 13、101、1,001、5,000 和 10,000 个主题上分别测量平移、缩放、框选和全选后平移。每组预热 5 帧，采样 21 帧，报告中位数和 P95。测量范围包括 Blood 绘制命令和 AppKit 位图绘制，未覆盖窗口合成或实际输入延迟。

</details>

## 文件与隐私

| 操作 | 格式 |
| --- | --- |
| 打开与保存 | `.limbri`，版本化 JSON |
| 导入 | Markdown 大纲、OPML、导图压缩包 |
| 导出整张画布或一条分支 | PNG、PDF、SVG、Markdown 大纲 |

**导入其他导图**　支持根目录含 `content.json` 的导图压缩包。导入前可查看转换报告，确认后另存为 `.limbri`，原文件保持不变。评论、自由主题和部分样式可能丢失，暂不支持加密文件或旧版 XML。重要文档请先用副本试用。

**本地数据**　历史版本和恢复副本含未加密的导图内容，保存在本机。详见[文件与隐私](docs/guide.md#文件与隐私)。

**可选 AI**　默认关闭。配置自己的接口后，选中主题按 <kbd>⌘5</kbd> 打开 [AI 助手](docs/guide.md#ai-助手)。可以连续追问、改写标题、整理分支，或从文字建图。默认只引用选中的标题，点眼睛图标可核对发送内容。按 <kbd>⌘↩</kbd> 直接发送，采纳建议后才会修改导图。API 密钥保存在 macOS 钥匙串。

## 参与开发

[贡献指南](CONTRIBUTING.md) · [更新日志](CHANGELOG.md) · [源码导航](src/README.md) · [设计规范](DESIGN.md) · [路线图](docs/roadmap.md) · [打包说明](docs/macos-packaging.md)

```sh
./scripts/blood lint
./scripts/blood verify
python3 scripts/verify-blood-compat.py
```

窗口测试需要已登录的 macOS 图形会话。本地应用包使用临时签名，尚未公证。欢迎在 Issues 里附上 macOS 版本、复现步骤和预期结果。涉及导图时，请使用脱敏的最小样例。

## 许可

Limbri 采用 [MIT 许可证](LICENSE)。界面使用 Kubai Icons，见[图标许可](third_party/kubai-icons-LICENSE)和[第三方声明](third_party/kubai-icons-THIRD-PARTY-NOTICES.txt)。
