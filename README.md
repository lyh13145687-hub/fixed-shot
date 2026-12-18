# 固定位截图

框选一次，按快捷键截下该区域当前可见的画面。可复制到剪贴板、保存为 PNG，或同时执行两项。

## 下载

下载 `FixedShot-macOS-universal.zip`，解压后双击 `固定位截图.app`。支持 macOS 14 及以上版本，适用于 Apple Silicon 和 Intel Mac。 [GitHub Releases](https://github.com/lyh13145687-hub/fixed-shot/releases/latest)

发行版采用临时签名，未经过 Apple 公证。如果 macOS 首次打开时要求确认，请参考 [Apple 的打开方式](https://support.apple.com/zh-cn/102445)。

## 使用

1. 点「框选区域」，在目标显示器上拖出矩形，按回车确认。
2. 默认快捷键为 `⌘⇧2`。点「设置快捷键」可更改。
3. 在「截图后」选择输出方式。需要保存 PNG 时，点「选择文件夹」。
4. 如果提示授权，点「选择截图屏幕」，在 macOS 选择器中选中对应显示器，确认共享。
5. 保持应用运行，切换到要截的窗口后按快捷键。也可以点「试截一张」。

系统选择器的授权在应用运行期间有效。需要持续授权时，从应用菜单打开「系统录屏设置」，允许当前这份 `.app`，再退出并重开。如果旧版录屏开关已开启但截图失败，可在系统列表移除旧条目后重新添加当前版本。

## Codex Skill

从发行页下载 `fixed-shot-skill.zip`。解压后将 `fixed-shot` 目录放到 `~/.codex/skills/`，然后在 Codex 中调用 `$fixed-shot`。Skill 包含应用压缩包，可用于安装、配置和排查截图问题。Skill 源码见 [SKILL.md](skills/fixed-shot/SKILL.md)。

## 从源码构建

在装有 Xcode 命令行工具的 Mac 上，运行 `bash build.sh` 生成应用，或运行 `bash package.sh` 在 `dist/` 生成 App 和 Skill 压缩包，以及 SHA-256 校验清单。构建会用 `icon.png` 生成应用图标。
