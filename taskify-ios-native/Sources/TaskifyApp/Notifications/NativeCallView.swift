import SwiftUI
import TaskifyCore

struct NativeCallHost: ViewModifier {
    let model: AppModel
    @Environment(\.scenePhase) private var phase
    @State private var calls = NativeCallController.shared

    func body(content: Content) -> some View {
        let active = calls.request != nil
        content
            .environment(\.activeBotCall, Binding(get: { calls.request }, set: { value in
                if let value { calls.prepare(value) } else { calls.end() }
            }))
            .accessibilityHidden(active && !calls.compact)
            .padding(.top, active && calls.compact ? 64 : 0)
            .overlay {
                if let request = calls.request {
                    ZStack {
                        if !calls.compact { Color.black.opacity(0.48).ignoresSafeArea().onTapGesture {} }
                        NativeCallView(calls: calls, request: request)
                            .padding(.horizontal, calls.compact ? 6 : 12)
                            .padding(.vertical, 4)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: calls.compact ? .top : .center)
                    }
                }
            }
            .onChange(of: "\(phase)-\(model.identityPublicKey)-\(model.isLoading)-\(model.nip17InboxRelayURLs)", initial: true) {
                calls.update(foreground: phase != .background)
            }
            .alert("Voice call", isPresented: Binding(get: { calls.failure != nil },
                                                     set: { if !$0 { calls.failure = nil } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(calls.failure ?? "") }
    }
}

private struct NativeCallView: View {
    @Bindable var calls: NativeCallController
    let request: BotCallRequest

    var body: some View {
        let compact = calls.compact
        let layout = compact ? AnyLayout(HStackLayout(spacing: 8)) : AnyLayout(VStackLayout(spacing: 20))
        layout {
            Button { calls.compact.toggle() } label: {
                HStack {
                    Image(systemName: compact ? "chevron.up" : "chevron.down")
                    VStack(alignment: compact ? .leading : .center, spacing: 4) {
                        if !compact {
                            Image(systemName: "waveform.circle.fill").font(.system(size: 56))
                                .foregroundStyle(TaskifyTheme.accent)
                        }
                        Text(request.name).font(compact ? .subheadline.bold() : .title2.bold()).lineLimit(1)
                        HStack(spacing: 4) {
                            Text(calls.status)
                            if let date = calls.connectedAt { Text(date, style: .timer).monospacedDigit() }
                        }.font(compact ? .caption : .subheadline).foregroundStyle(.secondary).lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: compact ? .leading : .center)
                }
                .frame(minHeight: 44)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(compact ? "Expand call" : "Minimize call")
            .accessibilityValue("\(request.name), \(calls.status)")
            if !compact && calls.ready {
                VStack {
                    Toggle("Relay only", isOn: $calls.relayOnly)
                    Text("Hide my IP address. This setting also applies to incoming calls.")
                        .font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
                    if !request.isPeer {
                        Divider()
                        Toggle("Save transcript in this chat", isOn: $calls.transcript)
                    }
                }.padding().background(.white.opacity(0.065), in: RoundedRectangle(cornerRadius: 16))
            }
            HStack(spacing: 8) {
                if calls.ready && !compact {
                    Button("Start call", systemImage: "phone.fill") { calls.start() }.tint(TaskifyTheme.accent)
                } else if calls.ringing {
                    Button("Answer", systemImage: "phone.fill") { calls.answerInApp() }.tint(.green)
                } else if !calls.ready {
                    Button(calls.muted ? "Unmute" : "Mute", systemImage: calls.muted ? "mic.slash.fill" : "mic.fill") {
                        calls.toggleMute()
                    }.tint(.gray)
                }
                Button(calls.ready ? "Cancel" : calls.ringing ? "Decline" : "End call", systemImage: "phone.down.fill") { calls.end() }.tint(.red)
            }
            .buttonStyle(.borderedProminent).buttonBorderShape(.capsule).controlSize(.large)
            .labelStyle(CallControlLabel(compact: compact))
        }
        .padding(.horizontal, compact ? 12 : 20).padding(.vertical, compact ? 4 : 24)
        .frame(maxWidth: 440)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: compact ? 22 : 30))
        .shadow(color: .black.opacity(0.24), radius: 10, y: 4)
    }
}

private struct CallControlLabel: LabelStyle {
    let compact: Bool
    func makeBody(configuration: Configuration) -> some View {
        if compact {
            Label(configuration).labelStyle(.iconOnly)
        } else {
            Label(configuration).labelStyle(.titleAndIcon).lineLimit(1).minimumScaleFactor(0.75)
        }
    }
}
