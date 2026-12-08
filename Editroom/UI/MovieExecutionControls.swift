import SwiftUI

struct MovieExecutionButton: View {
    @State private var showing = false
    @AppStorage(MovieExecutionSettings.cursorKey) private var cursor = MovieCursorStyle.arrow.rawValue
    @AppStorage(MovieExecutionSettings.limitKey) private var workers = MovieExecutionSettings.defaultLimit
    @AppStorage(MovieExecutionSettings.speedKey) private var speed = MovieExecutionSettings.defaultSpeed
    @AppStorage(MovieExecutionSettings.followKey) private var follows = true

    let isExecuting: Bool

    var body: some View {
        Button {
            showing.toggle()
        } label: {
            Image(systemName: "slider.horizontal.3")
                .font(.system(size: 13, weight: .semibold))
                .frame(width: 31, height: 26)
                .background(Theme.field, in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(MovieLanguage.text("剪辑执行设置", "Execution settings"))
        .accessibilityLabel(MovieLanguage.text("剪辑执行设置", "Execution settings"))
        .accessibilityIdentifier("movieExecutionSettings")
        .background(MagicAnchor(key: "movieExecutionSettings"))
        .popover(isPresented: $showing, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 14) {
                Text(MovieLanguage.text("剪辑执行", "Edit execution")).font(.system(size: 14, weight: .semibold))
                Picker(MovieLanguage.text("光标样式", "Cursor style"), selection: $cursor) {
                    ForEach(MovieCursorStyle.allCases, id: \.rawValue) { option in
                        Text(option.title).tag(option.rawValue)
                    }
                }
                .accessibilityIdentifier("movieCursorStyle")
                Stepper(value: $workers, in: MovieExecutionSettings.limits) {
                    HStack {
                        Text(MovieLanguage.text("并行光标", "Concurrent cursors"))
                        Spacer()
                        Text("\(workers)").monospacedDigit()
                    }
                }
                .accessibilityIdentifier("movieCursorCount")
                VStack(alignment: .leading, spacing: 6) {
                    Text(MovieLanguage.text("执行速度", "Speed"))
                    Picker(MovieLanguage.text("执行速度", "Speed"), selection: $speed) {
                        ForEach(MovieExecutionSettings.speeds, id: \.self) { value in
                            Text(value == 1.5 ? "1.5x" : "\(Int(value))x").tag(value)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier("movieExecutionSpeed")
                }
                Divider()
                Toggle(MovieLanguage.text("跟随光标操作位置", "Follow cursor activity"), isOn: $follows)
                    .accessibilityIdentifier("movieExecutionFollow")
                if isExecuting {
                    Text(MovieLanguage.text("光标样式、数量和速度在下次执行时生效。", "Cursor style, count, and speed apply to the next run."))
                        .font(.system(size: 10)).foregroundStyle(Theme.textDim)
                }
            }
            .padding(16)
            .frame(width: 286)
        }
    }
}
