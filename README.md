# AIYOUMOVIE

**面向短剧和竖屏内容的本机视频剪辑器，内置 DeepSeek Harness（DSH）Agent。**

把剪辑要求发给当前项目的 Agent。它先整理素材、镜头顺序、字幕和配乐，交给你审阅。点击「执行」后，多个光标会在真实时间线上拖入素材、切割片段、放置字幕和调整音频。动作进度和成片结果回到同一个对话。

[下载 Mac 安装包](https://github.com/yubowen123/AIYOUMOVIE/releases/download/v0.1.27/AIYOUMOVIE-0.1.27-macos-arm64.dmg) · [下载 Windows 安装包](https://github.com/yubowen123/AIYOUMOVIE/releases/download/v0.1.27/AIYOUMOVIE-0.1.27-windows-x64-setup.exe) · [发行说明与校验文件](https://github.com/yubowen123/AIYOUMOVIE/releases/tag/v0.1.27)

## 从一句剪辑要求到成片

1. **在当前项目里提要求。** 导入素材后打开右上角「Agent」，可搜索并选用剪辑 Skills。DSH 通过工程 MCP 读取素材、字幕和时间线。
2. **审阅计划再执行。** 镜头、字幕、配乐和导出等步骤先排入草案。展开对话里的计划卡逐项查看，确认后点击「执行」。
3. **看着时间线实际变化。** 设定 **1–16 个光标** 和 **1×、1.5×、2×、5×** 节奏。独立动作可以并行，有依赖的动作按顺序进行。执行时仍可预览、定位和缩放时间线。
4. **检查、调整和导出。** 执行卡回报进度和结果。一组已提交的剪辑可以一次撤销，工程会自动保存，也可以接着手动调整。

可以从一条短剧预告任务开始。

> 用当前素材做一条约 45 秒的竖屏预告。前三秒放最有冲突的镜头，删掉重复停顿，对白生成中文字幕，配悬疑 BGM 并压低对白段的音乐。先给我剪辑计划。

## 剪辑能力

| 能力 | 在项目里可以做什么 |
| --- | --- |
| **DSH 工作台** | 在可收起、可调宽的抽屉中切换已配置的模型，搜索或导入 Skills，管理 MCP 连接器和当前项目的对话。 |
| **多轨剪辑** | 切割、修剪、移动视频和音频，使用 LUT 调色、变速曲线、叠化、淡黑和擦除转场。 |
| **对白和声音** | 语音转写和字幕校对，搜索、试听和批量下载 BGM / 音效，保留素材来源和署名。Agent 可以查库并将音乐和音效纳入计划。 |
| **项目管理** | 项目卡片支持重命名、自定义封面或取视频首帧，已提交的修改自动保存。界面默认简体中文，可切换 English。 |

## 安装与使用

- **Mac** 支持 Apple Silicon。打开 DMG，把 AIYOUMOVIE 拖入「应用程序」。 [Mac 使用与构建](docs/AIYOUMOVIE.md)
- **Windows** 支持 Windows 10/11 x64。运行 EXE 安装程序。 [Windows 使用与构建](docs/AIYOUMOVIE-Windows.md)
- 使用 AIYOU 账号登录。首次打开 Agent 时可按需下载 DSH，然后登录 DeepSeek 或按引导配置 API Key。 [注册与登录](docs/AIYOUMOVIE-Activation.md)

## 致谢与许可

剪辑核心基于 [Editroom](https://github.com/robbietilton/Editroom)，Agent 工作台集成 [DeepSeek Harness](https://github.com/deepseek-ai/deepseek-harness)。本项目以 [MIT 许可证](LICENSE) 开源，第三方组件适用各自的许可证。
