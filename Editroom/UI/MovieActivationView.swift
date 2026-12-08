import SwiftUI

struct MovieActivationView: View {
    @ObservedObject var activation: MovieActivation
    @AppStorage(MovieLanguage.storageKey) private var language = MovieLanguage.chinese
    @State private var registering = false
    @State private var account = ""
    @State private var password = ""

    private static let formWidth: CGFloat = 325
    private static let logo = Bundle.main.url(forResource: "AIYOUBrandMark", withExtension: "png")
        .flatMap { NSImage(contentsOf: $0) }
    private static let weChatQRCode = Bundle.main.url(forResource: "GlimmerWeChatQRCode", withExtension: "png")
        .flatMap { NSImage(contentsOf: $0) }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            GeometryReader { geometry in
                ScrollView {
                    card
                        .padding(.horizontal, 20)
                        .padding(.vertical, 50)
                        .frame(maxWidth: .infinity, minHeight: geometry.size.height)
                }
                .scrollBounceBehavior(.basedOnSize)
            }
            Picker(MovieLanguage.text("语言", "Language"), selection: $language) {
                ForEach(MovieLanguage.allCases, id: \.self) { option in Text(option.name).tag(option) }
            }
            .labelsHidden()
            .fixedSize()
            .padding(24)
            .accessibilityLabel(MovieLanguage.text("显示语言", "Display language"))
        }
        .foregroundStyle(.white)
        .background {
            RadialGradient(colors: [Color(hex: 0x2B181A), Color(hex: 0x0C0B0D)],
                           center: .top, startRadius: 8, endRadius: 620)
        }
        .preferredColorScheme(.dark)
        .environment(\.locale, language.locale)
        .onDisappear {
            account = ""
            password = ""
        }
        .accessibilityIdentifier("movieActivationGate")
    }

    private var card: some View {
        VStack(spacing: 17) {
            if let logo = Self.logo {
                Image(nsImage: logo)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 46, height: 46)
                    .accessibilityHidden(true)
            }
            Text("AIYOUMOVIE")
                .font(.system(size: 13, weight: .semibold, design: .monospaced))
                .tracking(2.5)
                .foregroundStyle(.white.opacity(0.64))
            Text(heading)
                .font(.system(size: 33, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            Text(description)
                .font(.system(size: 14))
                .foregroundStyle(.white.opacity(0.63))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 365)
            controls
                .padding(.top, 8)
            if let notice = activation.notice, !registering {
                Text(notice.text)
                    .font(.system(size: 12))
                    .foregroundStyle(Color(hex: 0xFFBAA8))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("movieActivationNotice")
            }
        }
        .padding(.horizontal, 34)
        .padding(.vertical, 30)
        .frame(maxWidth: 486)
        .background {
            RoundedRectangle(cornerRadius: 26)
                .fill(
                    LinearGradient(colors: [Color(hex: 0x211D20), Color(hex: 0x121113)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing)
                )
        }
        .overlay { RoundedRectangle(cornerRadius: 26).strokeBorder(.white.opacity(0.12)) }
    }

    private var heading: String {
        registering ? MovieLanguage.text("注册 AIYOU 账号", "Create an AIYOU account")
            : MovieLanguage.text("登录 AIYOUMOVIE", "Sign in to AIYOUMOVIE")
    }

    private var description: String {
        if registering {
            return MovieLanguage.text("通过微信公众号完成手机号注册。",
                                      "Register with your mobile number through WeChat.")
        }
        return MovieLanguage.text("使用已有 AIYOU 账号继续。", "Sign in with your existing AIYOU account.")
    }

    private var registrationGuide: some View {
        HStack(spacing: 14) {
            if let code = Self.weChatQRCode {
                Image(nsImage: code)
                    .resizable()
                    .interpolation(.none)
                    .scaledToFit()
                    .frame(width: 116, height: 116)
                    .accessibilityLabel(MovieLanguage.text("微信公众号「Glimmer光波」二维码",
                                                           "Glimmer光波 WeChat official account QR code"))
                    .accessibilityIdentifier("movieActivationWeChatQRCode")
            }
            VStack(alignment: .leading, spacing: 6) {
                Text(MovieLanguage.text("微信公众号注册", "Register through WeChat"))
                    .font(.system(size: 13, weight: .semibold))
                Text(MovieLanguage.text("在微信扫码或搜索公众号「Glimmer光波」，关注后发送 AIYOUMOVIE。",
                                        "Scan with WeChat or search for the official account Glimmer光波. Follow it and send AIYOUMOVIE."))
                    .foregroundStyle(.white.opacity(0.67))
                Text(MovieLanguage.text("打开公众号回复的链接，用手机号注册。",
                                        "Open the link in the reply and register with your mobile number."))
                    .foregroundStyle(.white.opacity(0.67))
                Text(MovieLanguage.text("注册成功后，返回 AIYOUMOVIE，使用同一账号登录。",
                                        "Once registered, return to AIYOUMOVIE and sign in with the same account."))
                    .foregroundStyle(.white.opacity(0.67))
            }
            .font(.system(size: 12))
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(12)
        .background(.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 13))
        .overlay { RoundedRectangle(cornerRadius: 13).strokeBorder(.white.opacity(0.09)) }
    }

    @ViewBuilder private var controls: some View {
        switch activation.phase {
        case .checking:
            busy(MovieLanguage.text("正在验证设备授权…", "Checking device authorization…"))
        case .locked:
            accountForm
                .task { activation.loadAccountConfiguration() }
        case .active:
            EmptyView()
        }
    }

    private var accountForm: some View {
        VStack(spacing: 12) {
            accountMode
            if registering {
                registrationGuide
                    .frame(maxWidth: Self.formWidth)
                primary(MovieLanguage.text("返回登录", "Back to sign in"), symbol: "arrow.left",
                        identifier: "movieActivationBackToLogin") { selectAccountMode(register: false) }
            } else {
                entry(accountLabel, text: $account, identifier: "movieActivationAccount")
                    .textContentType(.username)
                entry(MovieLanguage.text("密码", "Password"), text: $password,
                      identifier: "movieActivationPassword", secret: true)
                    .textContentType(.password)
                    .onSubmit(submitAccount)
                primary(MovieLanguage.text("登录", "Sign in"), symbol: "arrow.right", action: submitAccount)
                    .disabled(account.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || password.isEmpty)
                if !activation.loadingConfiguration && activation.accountConfiguration == nil {
                    Button(MovieLanguage.text("重新连接账号服务", "Reconnect to the account service")) {
                        activation.loadAccountConfiguration()
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.white.opacity(0.72))
                }
                if activation.hasSavedSession || activation.notice == .keychain {
                    Button(MovieLanguage.text("重新验证设备授权", "Retry device authorization")) { activation.checkSavedSession() }
                        .buttonStyle(.plain)
                        .foregroundStyle(.white.opacity(0.72))
                }
            }
        }
        .disabled(activation.busy)
        .overlay(alignment: .topTrailing) {
            if activation.busy {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel(MovieLanguage.text("正在处理…", "Working…"))
            }
        }
        .onDisappear {
            registering = false
            password = ""
        }
    }

    private var accountMode: some View {
        HStack(spacing: 4) {
            modeButton(MovieLanguage.text("登录", "Sign in"), register: false, identifier: "movieActivationLoginMode")
            modeButton(MovieLanguage.text("注册", "Register"), register: true, identifier: "movieActivationRegisterMode")
        }
        .padding(4)
        .frame(maxWidth: Self.formWidth)
        .background(Color(hex: 0x121013), in: RoundedRectangle(cornerRadius: 10))
        .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(.white.opacity(0.12)) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(MovieLanguage.text("账号操作", "Account action"))
        .accessibilityIdentifier("movieActivationAccountMode")
    }

    private func modeButton(_ title: String, register: Bool, identifier: String) -> some View {
        let selected = registering == register
        return Button {
            selectAccountMode(register: register)
        } label: {
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .padding(.vertical, 9)
                .frame(maxWidth: .infinity)
                .foregroundStyle(.white.opacity(selected ? 1 : 0.66))
                .background(selected ? Color(hex: 0x703426) : Color.clear, in: RoundedRectangle(cornerRadius: 7))
                .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(selected ? Color(hex: 0xA65D49) : .clear) }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier(identifier)
    }

    private func selectAccountMode(register: Bool) {
        guard registering != register else { return }
        password = ""
        activation.clearAccountNotice()
        registering = register
    }

    private var accountLabel: String {
        switch activation.accountConfiguration?.mode {
        case .phone: MovieLanguage.text("AIYOU 手机号", "AIYOU mobile number")
        case .email: MovieLanguage.text("AIYOU 邮箱", "AIYOU email address")
        case nil: MovieLanguage.text("AIYOU 手机号或邮箱", "AIYOU mobile number or email")
        }
    }

    private func entry(_ title: String, text: Binding<String>, identifier: String, secret: Bool = false) -> some View {
        Group {
            if secret { SecureField(title, text: text) }
            else { TextField(title, text: text) }
        }
        .textFieldStyle(.plain)
        .font(.system(size: 14))
        .padding(.horizontal, 13)
        .padding(.vertical, 11)
        .frame(maxWidth: Self.formWidth)
        .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 9))
        .overlay { RoundedRectangle(cornerRadius: 9).strokeBorder(.white.opacity(0.18)) }
        .accessibilityLabel(title)
        .accessibilityIdentifier(identifier)
    }

    private func submitAccount() {
        activation.submitAccount(account: account, password: password)
    }

    private func busy(_ title: String) -> some View {
        HStack(spacing: 9) {
            ProgressView().controlSize(.small)
            Text(title).font(.system(size: 13)).foregroundStyle(.white.opacity(0.72))
        }
    }

    private func primary(_ title: String, symbol: String, identifier: String = "movieActivationContinue",
                         action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .font(.system(size: 14, weight: .semibold))
                .padding(.vertical, 11)
                .padding(.horizontal, 16)
                .frame(maxWidth: Self.formWidth)
                .foregroundStyle(.white)
                .background(Color(hex: 0xA33620), in: RoundedRectangle(cornerRadius: 9))
                .overlay { RoundedRectangle(cornerRadius: 9).strokeBorder(.white.opacity(0.14)) }
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(identifier)
    }

}
