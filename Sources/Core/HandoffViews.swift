import SwiftUI

/// Pairing UI for `Handoff`, shared by the iOS and tvOS apps: the code this
/// device shows while another pairs with it, and the prompt for the code
/// another device shows. Apply it to the topmost presented view (`active`
/// false on views covered by a full-screen presentation).
struct HandoffPrompts: ViewModifier {
    @ObservedObject var handoff = Handoff.shared
    var active = true
    @State private var code = ""

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .top) {
                if active, let shown = handoff.shownCode {
                    PairingCodeBanner(shown: shown)
                        .padding(.top, 24)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .animation(.easeInOut(duration: 0.25), value: handoff.shownCode)
            .alert("Pair with \(handoff.codeRequestPeer ?? "device")", isPresented: Binding(
                get: { active && handoff.codeRequestPeer != nil },
                // SwiftUI clears this before running a button's action, so the
                // buttons answer (Menu on tvOS runs Cancel), not the setter.
                set: { _ in }
            )) {
                TextField("Code", text: $code)
                    #if os(iOS)
                    .keyboardType(.numberPad)
                    #endif
                Button("Pair") {
                    let entered = code
                    code = ""
                    handoff.submitCode(entered)
                }
                Button("Cancel", role: .cancel) {
                    code = ""
                    handoff.submitCode(nil)
                }
            } message: {
                Text("Enter the 4-digit code shown on \(handoff.codeRequestPeer ?? "the other device").")
            }
    }
}

/// "iPhone wants to pair: 1234".
private struct PairingCodeBanner: View {
    let shown: Handoff.ShownCode

    var body: some View {
        VStack(spacing: 6) {
            Text("\(shown.name) wants to pair")
                .font(.headline)
            Text(shown.code)
                .font(.system(size: isTV ? 96 : 44, weight: .bold, design: .monospaced))
                .kerning(isTV ? 16 : 8)
            Text("Enter this code on \(shown.name).")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, isTV ? 60 : 28)
        .padding(.vertical, isTV ? 36 : 18)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 24))
        .shadow(radius: 20)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("pairing-code")
    }

    private var isTV: Bool { UIDevice.current.userInterfaceIdiom == .tv }
}

/// Settings: Streamlink on other devices nearby, to pair with (or forget),
/// and paired devices that aren't around right now.
struct PairedDevicesSection: View {
    @ObservedObject var handoff = Handoff.shared
    @AppStorage(Handoff.autoKey) private var auto = false
    private let isTV = UIDevice.current.userInterfaceIdiom == .tv

    var body: some View {
        Section {
            ForEach(handoff.peers) { peer in
                HStack(spacing: 12) {
                    Image(systemName: peer.symbol).foregroundStyle(.tint).frame(width: 28)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(peer.name).foregroundStyle(.primary)
                        Text(handoff.isPaired(peer) ? "Paired" : "Not paired")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    if handoff.busyPeer == peer.name {
                        ProgressView()
                    } else if handoff.isPaired(peer) {
                        Button("Forget", role: .destructive) { handoff.forget(peer.id) }
                    } else {
                        Button("Pair") { Task { await handoff.pair(with: peer) } }
                    }
                }
                .buttonStyle(.borderless)
                .disabled(handoff.busyPeer != nil)
            }
            // Paired, but not on the network now (e.g. the app isn't open).
            ForEach(offlinePaired, id: \.id) { item in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.name).foregroundStyle(.primary)
                        Text("Paired · not found nearby").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    Button("Forget", role: .destructive) { handoff.forget(item.id) }
                }
                .buttonStyle(.borderless)
            }
            if handoff.peers.isEmpty, offlinePaired.isEmpty {
                Text(isTV ? "Open Streamlink on your iPhone on the same Wi-Fi to see it here."
                          : "Open Streamlink on your Apple TV on the same Wi-Fi to see it here.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Toggle(isTV ? "Take streams from paired phones while open" : "Play on a paired TV when its app is open",
                   isOn: $auto)
        } header: {
            Text("Devices")
        } footer: {
            Text("Paired devices on your network can start and stop streams here. "
                 + "Automatic handoff needs the setting on both the phone and the TV.")
        }
    }

    private var offlinePaired: [(id: String, name: String)] {
        let nearby = Set(handoff.peers.map(\.id))
        return handoff.paired.filter { !nearby.contains($0.key) }
            .map { (id: $0.key, name: $0.value.name) }
            .sorted { $0.name < $1.name }
    }
}
