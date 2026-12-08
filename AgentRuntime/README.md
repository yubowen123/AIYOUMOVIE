# AIYOUMOVIE 的 DeepSeek Harness

- 官方版本 `dsh-v0.2.3-alpha.3`，对应源码提交 `841f76d3c51966375ebed9b25512ebce4ac02079`。[官方发布](https://github.com/deepseek-ai/deepseek-harness/releases/tag/dsh-v0.2.3-alpha.3)
- 通过官方发布的 `@deepseek-ai/dsh` npm 包集成。包版本和依赖完整性由 `package-lock.json` 固定，Mac arm64 与 Windows x64 的 Node.js `26.13.1` 均通过各自官方压缩包的 SHA-256 校验。[Node.js 版本文件](https://nodejs.org/dist/v26.13.1/SHASUMS256.txt)
- `movie.patch.yml` 将官方 ACP profile 配置为剪辑助手。DSH 保留模型选择、工具循环、会话持久化、停止、工具事件和待办能力。它通过编辑器传入的 HTTP MCP 会话访问工程，剪辑逻辑由 AIYOUMOVIE 执行。
- 轻量安装包只提供配置和安装入口。首次在 Agent 抽屉点击下载时，应用将官方 Node.js 存在临时目录，使用其 npm 按锁文件安装，然后验证版本和模型客户端，把组件写入本机用户目录。后续可直接启动这个组件。所需的模型服务网络取决于用户选择的供应商。
- `./AgentRuntime/prepare.sh` 准备供开发探针使用的 `AgentRuntime/staged/`。这一步需要 Apple Silicon Mac、npm 和网络。
- `python3 AgentRuntime/probe.py` 在本机临时目录内验证实际 DSH 的 ACP 初始化、会话创建、模型工具调用、工具结果回传和会话关闭。测试以回环 HTTP 模拟模型和编辑器，使用专用测试凭证。

## 应用内 DSH 工作台

下载的 DSH 组件提供同一版本的官方 Web 前端和服务。工作台在独立工程目录启动，注册当前工程为 DSH 工作区，使用独立的 `DSH_HOME` 管理聊天、设置和模型。Web 服务只监听本机，启动信息中的一次性地址在浏览器内换取身份 Cookie。

```sh
node node_modules/@deepseek-ai/dsh/lib/bin.js --profile web --patch movie-web.patch.yml \
  --no-open --host 127.0.0.1 --port 0
```

启动环境传入工程标题 `AIYOUMOVIE_PROJECT_TITLE`、本机剪辑地址 `AIYOUMOVIE_MCP_URL` 和该工程的连接凭据 `DSH_AIYOUMOVIE_MCP_TOKEN`。官方 MCP 管理器借助凭据解析把连接挂到当前工作台，无需改用户已有 DSH 配置。普通浏览器要通过本进程生成的启动地址才能访问工作台。

官方工作台支持用 `/` 选择 Skills 与命令，用 `@` 引用文件或会话。工程 Skills 目录为 `.agents/skills/<skill-name>/SKILL.md`，技能文件的 YAML 前置信息包含 `name` 和 `description`。导入后重新加载工作台会刷新浏览器已经缓存的技能目录。

首次打开工作台时，应用尝试下载自动切点、字幕制作、音频整理和成片质检四个默认 Skills。应用校验固定 GitHub 提交中的文件及 MIT 许可，保存原文，并生成用于调用当前项目剪辑工具的说明。下一次打开工作台会重试失败的下载。已验证的缓存可用于离线创建工程工作台。 [默认 Skills 的 GitHub 来源](https://github.com/zaddy99999/video-editing-skills/tree/e2b8e1c3d1685de0a4f3d00efbf758988244c492)

运行 `python3 -B AgentRuntime/probe-web.py` 可验证官方 Web 资源、启动令牌交换、绑定工程、编辑器 MCP 发现。在安装了 Python Playwright 和 Chromium 的环境，加上 `--frontend` 会同时操作官方 UI 和回环模型，验证命令菜单、Skills 和剪辑工具调用回填。
