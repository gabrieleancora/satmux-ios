import Combine
import Foundation
import NetworkExtension
import SwiftUI

@main
@MainActor
struct SatmuxApp: App {
    var body: some Scene {
        WindowGroup {
            RelayView()
        }
    }
}

@MainActor
private struct RelayView: View {
    @StateObject private var model = VPNController()
    @State private var confirmReset = false

    var body: some View {
        NavigationStack {
            Form {
                Section("VPN") {
                    LabeledContent("Status", value: model.status.state.title)
                    if model.status.state == .connected || model.status.state == .reconnecting {
                        LabeledContent("Ready carriers", value: String(model.status.readyCarriers))
                        if let rtt = model.status.roundTripMilliseconds {
                            LabeledContent("Relay RTT", value: String(format: "%.0f ms", rtt))
                        }
                        LabeledContent("Sent", value: bytes(model.status.uploadedBytes))
                        LabeledContent("Received", value: bytes(model.status.downloadedBytes))
                    }
                    if let message = model.errorText {
                        Text(message)
                            .foregroundStyle(.red)
                            .accessibilityIdentifier("vpn-error")
                    }
                    if model.isBusy {
                        ProgressView()
                    } else if model.canDisconnect {
                        Button("Disconnect") { model.disconnect() }
                    } else if model.canRetryLoad {
                        Button("Reload VPN profile") { Task { await model.load() } }
                    } else {
                        Button("Connect") { Task { await model.connect() } }
                            .disabled(!model.canEdit)
                    }
                }

                Section("Relay") {
                    TextField("Hostname or IP address", text: $model.profile.endpoint)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    TextField("Port", text: $model.portText)
                        .keyboardType(.numberPad)
                    SecureField(model.hasStoredKey ? "Replace saved pre-shared key" : "Pre-shared key (hex)", text: $model.psk)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
                .disabled(!model.canEdit)

                Section("Advanced") {
                    TextField("Bootstrap IP (optional)", text: $model.profile.bootstrapIP)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    TextField("Certificate name (optional)", text: $model.profile.tlsName)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    Stepper("Carriers: \(model.profile.carrierCount)", value: $model.profile.carrierCount, in: 1...12)
                    Toggle("Wi-Fi only", isOn: $model.profile.wifiOnly)
                    #if DEBUG
                    Toggle("Lab relay without TLS", isOn: $model.profile.developmentPlaintext)
                    if model.profile.developmentPlaintext {
                        Text("Use plaintext transport only on a controlled test network.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    #endif
                }
                .disabled(!model.canEdit)

                Section {
                    ShareLink(item: model.diagnostics) {
                        Label("Export redacted diagnostics", systemImage: "square.and.arrow.up")
                    }
                    Button("Remove VPN and saved key", role: .destructive) {
                        confirmReset = true
                    }
                    .disabled(!model.canEdit)
                } footer: {
                    Text("Device-development build. Satmux carries TCP only. UDP services, including QUIC, may fail, and iOS exempts some system traffic. The tunnel requests Cloudflare DNS over TLS. Sign in to captive Wi-Fi before connecting.")
                }
            }
            .navigationTitle("Satmux")
            .confirmationDialog("Remove the Satmux VPN and saved relay key?",
                                isPresented: $confirmReset, titleVisibility: .visible) {
                Button("Remove VPN and saved key", role: .destructive) {
                    Task { await model.reset() }
                }
            }
            .task { await model.load() }
            .task {
                while !Task.isCancelled {
                    model.refresh()
                    try? await Task.sleep(for: .seconds(1))
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .NEVPNStatusDidChange)
                .receive(on: RunLoop.main)) { _ in
                model.refresh()
            }
        }
    }

    private func bytes(_ value: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: value), countStyle: .binary)
    }
}
