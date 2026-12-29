# 在 macOS 上打包 Limbri

需要 Apple Silicon Mac、macOS 15 或更新版本和 Xcode 命令行工具。以下命令在项目根目录运行。

## 生成 DMG

```sh
./scripts/package-macos-dmg.sh
```

[脚本](../scripts/package-macos-dmg.sh)会从源码构建应用，生成只读压缩镜像，校验后打印 SHA-256 和文件路径。默认保存到 `target/blood/Limbri-<版本>-macOS-arm64.dmg`。可以用第一个参数指定输出目录。重复打包会替换同版本的镜像。

双击打开 DMG，把 `Limbri.app` 拖到旁边的「应用程序」文件夹，推出镜像后从「应用程序」启动。使用者无需安装 Blood SDK。

应用使用临时签名，尚未使用 Developer ID 签名或经过 Apple 公证。从网上下载后，macOS 可能阻止启动。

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
