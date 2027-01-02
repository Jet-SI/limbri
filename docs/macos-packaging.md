# 在 macOS 上打包 Limbri

需要 Apple Silicon Mac、macOS 15 或更新版本和 Xcode 命令行工具。制作 DMG 还需要 Python 3.9 或更新版本及 pip。以下命令在项目根目录运行。

## 生成 DMG

```sh
./scripts/package-macos-dmg.sh
```

[脚本](../scripts/package-macos-dmg.sh)会从源码构建应用，生成只读压缩镜像，校验后打印 SHA-256 和文件路径。默认保存到 `target/blood/Limbri-<版本>-macOS-arm64.dmg`。可以用第一个参数指定输出目录。重复打包会替换同版本的镜像。

第一次打包会下载并校验[固定版本的打包工具](../scripts/dmg/requirements.txt)，缓存在 `target/dmg-tools/`。Swift 脚本只在打包时生成背景，安装和使用 Limbri 无需开发工具。

生成应用包还会下载 [Sparkle 2.11.1](https://github.com/sparkle-project/Sparkle/releases/tag/2.11.1)，校验 SHA-256 和框架签名后缓存在 `target/sparkle/`。可设置 `LIMBRI_SPARKLE_ARCHIVE` 指向本地的 `Sparkle-2.11.1.tar.xz`，Blood 工具链对应 `LIMBRI_BLOOD_ARCHIVE`。直接运行 `./scripts/blood run` 不加载更新框架。

双击打开 DMG，把左侧的 `Limbri.app` 拖到右侧的「应用程序」文件夹，推出镜像后从「应用程序」启动。

应用使用临时签名，尚未使用 Developer ID 签名或经过 Apple 公证。从网上下载后，macOS 可能阻止启动。

### 调整安装窗口

运行 `./scripts/package-macos-dmg.sh target/installer-preview` 可单独生成预览包。[窗口布局](../scripts/dmg/layout.py)设置图标位置和卷图标，[背景脚本](../scripts/dmg/background.swift)绘制 1× 和 2× 字标及曲线。两者均以内容区左上角为坐标原点。

在访达中检查 560 × 360 窗口，确认显示路径栏和状态栏时，图标名称仍然完整。扩展名沿用访达偏好，避免修改已签名应用的 FinderInfo。更换背景后，应重新挂载镜像检查实际布局。

## 自动打包

推送与应用版本一致的 `v*` 标签，或在 GitHub Actions 手动运行 **Verify Limbri**。通过检查后，从工作流的 **Limbri-macOS-arm64** 下载 DMG 和同名的 `.sha256` 文件。工作流只读仓库，发布 Release 和替换附件仍由维护者决定。

本地可以用相同的脚本校验镜像。脚本只读挂载镜像，把应用复制到临时目录，推出镜像后检查签名、运行中英文界面测试和文件兼容测试。

```sh
./scripts/verify-macos-dmg.sh target/blood/Limbri-0.0.3-macOS-arm64.dmg
```

## 发布应用内更新

从 v0.0.3 起，应用从固定地址 `https://github.com/Jet-SI/limbri/releases/download/updates/appcast.xml` 读取签名清单。清单指向版本 Release 中的完整 DMG。维护者可选择发布预览版。CI 只打包和测试，不持有发布密钥。

1. 递增 `src/package.blood` 中的版本号。内部构建号为 `主版本 × 1000000 + 次版本 × 1000 + 补丁号`，次版本与补丁号均小于 1000。同步更新 `src/ui/preferences_info.blood` 的首个版本号、日期和摘要，每行一条中英文 `tr()`。签名脚本将两种语言的摘要嵌入更新清单并重新签名，版本不符或缺少翻译时会停止。v0.0.5 及更早版本关闭了弹窗正文，需先升级到开启此选项的版本，之后的更新才能在弹窗中显示摘要。
2. 将准备上传的 DMG 放在 `target/installer/`。使用本地打包或下载工作流产物，二选一。若来自工作流，先用附带的 SHA-256 文件核对镜像。
3. 在持有发布密钥的 Mac 上运行下方命令。脚本重新校验 DMG，调用 Sparkle 签名，在镜像旁写入 `appcast.xml`。系统可能请求授权 `generate_appcast` 访问钥匙串。

```sh
./scripts/sign-macos-update.sh target/installer/Limbri-0.0.3-macOS-arm64.dmg
```

4. 将**同一份** DMG 和校验文件上传到对应的 GitHub Release（例如 `v0.0.3`）。确认下载的文件和本地哈希一致。重新打包或修改清单都需要重新签名。
5. 首次发布时，用固定标签 `updates` 创建单独的、可替换附件的预发布版，标题可用 `Limbri Update Feed`，仅上传 `target/installer/appcast.xml`。之后只替换该附件，保持版本 Release 的文件不变。清单上线前，应用仅可查询 GitHub 公开版本号。此时无法通过应用内更新安装新版本。使用下方命令确认公开下载的清单与签名原件一致。

```sh
curl -fsSL https://github.com/Jet-SI/limbri/releases/download/updates/appcast.xml \
  -o target/installer/downloaded.xml
cmp target/installer/appcast.xml target/installer/downloaded.xml
```

6. 用已安装的上一版验证更新、退出前保存和重新启动。v0.0.2 及更早版本需先手动安装一次。首次上线时可用同版检查，确认界面提示「暂无可用更新」。

**密钥保管**　仓库只保存 [Ed25519 公钥](../scripts/sparkle-ed25519.pub)。发布私钥位于维护者的 macOS 钥匙串，账户名为 `app.limbri.blood.updates`。按 [Sparkle 文档](https://sparkle-project.org/documentation/) 安全备份私钥，勿放入仓库、日志或 CI。已安装的客户端会校验清单、应用标识和安装包，签名失效时不会退回到未签名清单。丢失密钥后，现有用户需手动安装带新公钥的版本。应用更新签名与 Apple Developer ID 签名、公证分别办理。

## 只生成应用

```sh
./scripts/package-macos-app.sh
open target/blood/Limbri.app
```

脚本调用 [Blood 构建入口](../scripts/blood)，将应用、模板、图标和许可文件装入 `target/blood/Limbri.app`，检查 Info.plist 并进行本机临时签名。可以把输出目录作为脚本的第一个参数。若同名应用的标识符与 `app.limbri.blood` 不符，脚本会停止打包。

应用声明支持 `.limbri` 文档。脚本不修改系统默认打开方式，也不会安装到“应用程序”目录。此开发包未公证。

应用图标源文件为 [AppIcon.svg](../assets/brand/AppIcon.svg)。开发模式直接读取它，打包时用 macOS 自带的 `sips` 和 `iconutil` 生成 `AppIcon.icns`。更换图标后重新打包即可。

## 打开指定文档

```sh
open -a "$PWD/target/blood/Limbri.app" "/path/to/导图.limbri"
```

在开发目录也可运行 `./scripts/blood run "/path/to/导图.limbri"`。需要更改默认打开方式时，在访达中选择导图，进入“显示简介”中的“打开方式”。

## 验证打包产物

```sh
app="$PWD/target/blood/Limbri.app"
plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist"
codesign --verify --strict "$app"
LIMBRI_DATA_DIR="$(mktemp -d)" "$app/Contents/MacOS/Limbri" --smoke
python3 scripts/verify-blood-compat.py "$app/Contents/MacOS/Limbri"
```

应用版本应与 [package.blood](../src/package.blood) 中的 `version` 一致。窗口测试需要可用的 macOS 图形会话。测试输出的 `Test files` 行会显示截图和样例文件所在的隔离目录。
