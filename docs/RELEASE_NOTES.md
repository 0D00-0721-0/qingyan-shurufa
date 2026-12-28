**清言 0.6.8 预览版仅支持 Apple Silicon（M 系列）Mac，最低系统版本升至 macOS 26。** 请在下方 Assets 下载 `QingType-0.6.8-arm64.dmg`。

仍在使用 macOS 14 或 15 的用户请保留 [0.6.7 预览版](https://github.com/0D00-0721-0/qingyan-shurufa/releases/tag/v0.6.7-preview.1)，即使旧版提示有更新，也请勿安装本版。

## 本版更新

- **候选翻页**。长句挤占一行时，下一页从当前最后一个可见候选之后开始，避免跳过中间的词。展开候选失败后可以重试。
- **候选窗定位与内存**。修复多显示器上零宽光标的屏幕判断，唤醒后重新获取光标位置。连续输入时复用候选控件，减少反复创建窗口内容带来的内存增长。
- **个人词库**。搜索、筛选、排序和导出改在后台执行。连续输入关键词时减少重复搜索，切换合并策略时取消旧计算。导入按块读取，支持最高 128 MiB、10 万条记录，单条记录按 UTF-8 计算最多 1 MiB。
- **配置读取**。切换应用时直接使用内存中的候选设置。重新加载时检查字号、候选数和布局，读取失败时保留上次有效设置。手动修改 `settings.json` 后需重新部署或重启输入服务。

## 安装与更新

打开 DMG，将「清言.app」拖入「应用程序」。打开清言，在「开始使用」中选择安装或更新输入法，再从系统输入菜单选择清言。已有用户也可在「维护与更新」中检查更新。基础输入支持离线使用，雾凇拼音和万象模型可按需选装。

本预览版使用临时签名，尚未完成 Apple Developer ID 签名和公证。macOS 可能阻止首次打开。发布页附有 SHA-256 校验文件和源码包。

## 验证范围

已在 Apple Silicon、macOS 27.3.1 上进行本地回归测试和安装包内的离线引擎测试。macOS 26 实机、跨应用连续输入、多显示器、休眠唤醒及真实弱网下的跨次续传仍需进一步验证。

[安装说明](https://github.com/0D00-0721-0/qingyan-shurufa/blob/v0.6.8-preview.1/docs/INSTALLATION.md) · [兼容性记录](https://github.com/0D00-0721-0/qingyan-shurufa/blob/v0.6.8-preview.1/docs/COMPATIBILITY.md) · [第三方许可](https://github.com/0D00-0721-0/qingyan-shurufa/blob/v0.6.8-preview.1/THIRD_PARTY.md)
