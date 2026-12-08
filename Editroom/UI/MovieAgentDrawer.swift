import SwiftUI

struct MovieAgentDrawer: View {
    @ObservedObject var agent: MovieAgent
    let close: () -> Void
    @State private var key = ""

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            ScrollViewReader { scroll in
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if agent.messages.isEmpty {
                            VStack(alignment: .leading, spacing: 7) {
                                Text("从当前时间线开始").font(.system(size: 17, weight: .semibold))
                                Text("描述要保留的镜头、节奏、字幕或输出规格。小队会在编辑器里展示实际操作。")
                                    .font(.system(size: 12)).foregroundStyle(Theme.textDim)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .padding(.vertical, 8)
                        }
                        ForEach(agent.messages) { message in
                            VStack(alignment: .leading, spacing: 5) {
                                Text(message.isUser ? "你" : "Agent")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(message.isUser ? Color.accentColor : Theme.textFaint)
                                Text(message.text)
                                    .font(.system(size: 12))
                                    .lineSpacing(3)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .padding(11)
                            .background(message.isUser ? Theme.ink.opacity(0.07) : Theme.field, in: RoundedRectangle(cornerRadius: 8))
                        }
                        if !agent.actions.isEmpty { actionList }
                        if let permission = agent.permission {
                            VStack(alignment: .leading, spacing: 8) {
                                Text(permission.title).font(.system(size: 12, weight: .medium))
                                HStack {
                                    ForEach(permission.choices) { choice in
                                        Button(choice.label) { agent.answer(choice.id) }
                                    }
                                }
                            }.padding(10).background(Theme.field, in: RoundedRectangle(cornerRadius: 8))
                        }
                        Color.clear.frame(height: 1).id("latest")
                    }
                    .padding(15)
                }
                .onChange(of: agent.messages.last?.text) { _, _ in scroll.scrollTo("latest", anchor: .bottom) }
                .onChange(of: agent.actions.count) { _, _ in scroll.scrollTo("latest", anchor: .bottom) }
                .onChange(of: agent.permission != nil) { _, _ in scroll.scrollTo("latest", anchor: .bottom) }
            }
            Divider()
            composer
        }
        .foregroundStyle(Theme.text)
        .background(Theme.panel)
        .accessibilityIdentifier("movieAgentDrawer")
        .background(MagicAnchor(key: "agentDrawer"))
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "cursorarrow.rays")
                .font(.system(size: 16, weight: .medium)).foregroundStyle(Theme.accent)
                .frame(width: 34, height: 34)
                .background(Theme.accent.opacity(0.13), in: RoundedRectangle(cornerRadius: 9))
            VStack(alignment: .leading, spacing: 3) {
                Text("剪辑 Agent").font(.system(size: 13, weight: .semibold))
                Text(agent.busy ? (agent.stopping ? "正在停止" : "正在工作") : (agent.connected ? "DSH 已连接" : "DeepSeek Harness"))
                    .font(.system(size: 10)).foregroundStyle(Theme.textFaint)
            }
            Spacer()
            Menu {
                if !agent.modelOptions.isEmpty {
                    ForEach(agent.modelOptions) { option in
                        Button {
                            agent.selectModel(option.id)
                        } label: {
                            if agent.selectedModel == option.id { Label(option.label, systemImage: "checkmark") }
                            else { Text(option.label) }
                        }.disabled(agent.busy)
                    }
                    Divider()
                }
                Button("配置 DeepSeek API Key", action: agent.configureKey).disabled(agent.busy)
                Button("开启新对话", action: agent.resetConversation).disabled(agent.busy)
            } label: { Image(systemName: "ellipsis.circle") }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .frame(width: 24)
            .help("会话与模型")
            Button(action: close) { Image(systemName: "sidebar.right") }
                .buttonStyle(.plain).help("收起 Agent")
                .accessibilityLabel("收起 Agent")
                .accessibilityIdentifier("movieAgentClose")
        }
        .padding(13)
    }

    private var actionList: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("本轮操作").font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.textDim)
            ForEach(agent.actions) { action in
                HStack(spacing: 7) {
                    if let result = action.result {
                        Image(systemName: result ? "checkmark.circle" : "exclamationmark.circle")
                            .foregroundStyle(result ? Theme.accent : .orange)
                            .frame(width: 13)
                    } else {
                        ProgressView().controlSize(.mini).frame(width: 13)
                    }
                    Text(action.label).font(.system(size: 11)).foregroundStyle(Theme.textDim)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 9) {
            if let problem = agent.problem {
                Text(problem).font(.system(size: 11)).foregroundStyle(.orange)
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            if agent.needsKey {
                HStack {
                    SecureField("DeepSeek API Key", text: $key)
                    Button("存入钥匙串") {
                        agent.saveKey(key)
                        key = ""
                    }.disabled(key.isEmpty)
                }
            }
            TextField("例如：把选中的素材剪成 15 秒竖屏片段", text: $agent.prompt, axis: .vertical)
                .font(.system(size: 12))
                .lineLimit(2...5)
                .textFieldStyle(.plain)
                .padding(10)
                .background(Theme.field, in: RoundedRectangle(cornerRadius: 8))
                .accessibilityIdentifier("movieAgentPrompt")
            HStack {
                if agent.busy && agent.permission == nil {
                    ProgressView().controlSize(.mini)
                    Text(agent.stopping ? "停止中…" : "正在执行").font(.system(size: 11)).foregroundStyle(Theme.textDim)
                }
                Spacer()
                if agent.busy {
                    Button("停止", systemImage: "stop.fill", action: agent.stop)
                        .disabled(agent.stopping).controlSize(.small)
                } else {
                    Button("发送", systemImage: "arrow.up", action: agent.send)
                        .buttonStyle(.borderedProminent).controlSize(.small)
                        .keyboardShortcut(.return, modifiers: [.command])
                        .disabled(agent.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .padding(13)
    }
}
