import SwiftUI

struct LastFMSettingsView: View {
    @Environment(LastFMScrobbler.self) private var lastFM
    @Environment(\.openURL) private var openURL
    @State private var apiKey = ""
    @State private var sharedSecret = ""
    @State private var message: String?
    @State private var isAuthorizing = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                VStack(alignment: .leading, spacing: 8) {
                    Label("Last.fm", systemImage: "waveform")
                        .font(.title2.weight(.semibold))
                    Text("Scrobble the music you listen to in amp and share your listening activity with Last.fm.")
                        .foregroundStyle(.secondary)
                }

                GroupBox {
                    VStack(alignment: .leading, spacing: 12) {
                        if lastFM.isConnected {
                            Label("Connected as \(lastFM.username ?? "Last.fm user")", systemImage: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                            Button("Disconnect Last.fm", role: .destructive) {
                                lastFM.disconnect()
                                message = "Last.fm disconnected."
                            }
                        } else {
                            Label("Not connected", systemImage: "circle.dashed")
                                .foregroundStyle(.secondary)
                            Text("Add your own API credentials, then authorize amp in your Last.fm account.")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }

                GroupBox("Scrobbling") {
                    VStack(alignment: .leading, spacing: 10) {
                        Toggle("Enable scrobbling", isOn: Binding(
                            get: { lastFM.scrobblingEnabled },
                            set: { lastFM.setScrobblingEnabled($0) }
                        ))
                        .disabled(!lastFM.isConnected)
                        Text("When enabled, amp sends now-playing updates and scrobbles tracks you listen to. You can turn this off at any time.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }

                GroupBox("Your API credentials") {
                    VStack(alignment: .leading, spacing: 12) {
                        TextField("API key", text: $apiKey)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                            .textContentType(.oneTimeCode)
                        SecureField("Shared secret", text: $sharedSecret)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                        Button("Save credentials") {
                            do {
                                try lastFM.saveCredentials(apiKey: apiKey, sharedSecret: sharedSecret)
                                apiKey = ""
                                sharedSecret = ""
                                message = "Credentials saved securely on this device."
                            } catch { message = error.localizedDescription }
                        }
                        .buttonStyle(.borderedProminent)
                        Text("Create your own API application at last.fm/api/account/create. Last.fm currently requires Pro to create a new API key, but scrobbling and authorization remain available without an active Pro subscription after the key is created. These are API app credentials, not your Last.fm login. They are stored in iOS Keychain and are not included in amp's source code.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textFieldStyle(.roundedBorder)
                }

                GroupBox("Account authorization") {
                    VStack(alignment: .leading, spacing: 12) {
                        Button {
                            Task {
                                do {
                                    let url = try await lastFM.beginAuthorization()
                                    openURL(url)
                                    isAuthorizing = true
                                    message = "Approve amp on Last.fm, return here, then tap I've authorized amp."
                                } catch { message = error.localizedDescription }
                            }
                        } label: {
                            Label("Authorize with Last.fm", systemImage: "arrow.up.right.square")
                        }
                        .disabled(!lastFM.hasCredentials || lastFM.isWorking)

                        Button("I've authorized amp") {
                            Task {
                                do {
                                    try await lastFM.completeAuthorization()
                                    isAuthorizing = false
                                    message = "Connected to Last.fm."
                                } catch { message = error.localizedDescription }
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(!isAuthorizing || lastFM.isWorking)

                        if lastFM.pendingScrobbleCount > 0 {
                            Text("\(lastFM.pendingScrobbleCount) scrobble(s) waiting to sync.")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }

                if let message { Text(message).font(.footnote).foregroundStyle(.secondary) }
                if let error = lastFM.lastError {
                    Text(error).font(.footnote).foregroundStyle(.red)
                }

                if lastFM.hasCredentials {
                    Button("Remove saved credentials", role: .destructive) {
                        lastFM.clearCredentials()
                        message = "Saved credentials and Last.fm session removed."
                    }
                }
            }
            .padding(20)
        }
        .navigationTitle("Last.fm")
        .navigationBarTitleDisplayMode(.inline)
        .task { await lastFM.refreshConnectionStatus() }
    }
}
