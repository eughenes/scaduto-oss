// Copyright 2026 Eugenio Vacca
// SPDX-License-Identifier: Apache-2.0
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     https://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.
//
// Developed with assistance from OpenAI Codex.

import SwiftUI

@main
struct Scaduto_App: App {
    #if os(iOS)
        @UIApplicationDelegateAdaptor(ScadutoAppDelegate.self) private var appDelegate
    #else
        @NSApplicationDelegateAdaptor(FamilyMacAppDelegate.self) private var appDelegate
    #endif
    @StateObject private var invitations = FamilyInvitationCenter.shared
    @StateObject private var store = ProductStore.forApplication()
    @StateObject private var preferences = CloudPreferences.forApplication()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            AppEntryView().environmentObject(store).environmentObject(preferences)
                #if os(macOS)
                    // Native automatic forms center label/value columns and can
                    // overflow a split detail pane. Use scrolling grouped forms.
                    .formStyle(.grouped)
                    .frame(minWidth: 760, minHeight: 560)
                #endif
                .sheet(isPresented: Binding(
                    get: { (invitations.presentInRoot && invitations.invitation != nil) || store.pendingFamilyJoin != nil },
                    set: { if !$0 { invitations.presentInRoot = false; store.dismissPendingFamilyReview() } }
                )) {
                    if invitations.presentInRoot, let invitation = invitations.invitation {
                        FamilyInvitationView(invitation: invitation).environmentObject(store)
                    } else if let plan = store.pendingFamilyJoin {
                        FamilyJoinReview(plan: plan).environmentObject(store)
                    }
                }
                .alert(L10n.text("Family invitation"), isPresented: Binding(
                    get: { invitations.message != nil }, set: { if !$0 { invitations.message = nil } }
                )) { Button(L10n.text("OK")) { invitations.message = nil } }
                message: { Text(invitations.message ?? "") }
                .onChange(of: store.isInventoryReadOnly) { _, readOnly in
                    InventoryNotificationHandler.shared.configure(allowsInventoryChanges: !readOnly)
                }
                .onChange(of: store.storageConnection, initial: true) { _, connection in
                    invitations.updateActiveArchive(connection)
                }
                .onOpenURL { url in if !url.isFileURL { Task { await invitations.receive(url) } } }
                .onAppear {
                    preferences.bind(to: store)
                    store.setApplicationActive(scenePhase == .active)
                    store.startConnectivityMonitoring()
                    store.configureNotificationHandling()
                }
                .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged).receive(on: RunLoop.main)) { _ in
                    store.refreshReminders()
                }
                .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange).receive(on: RunLoop.main)) { _ in
                    store.refreshReminders()
                }
                .onOpenURL { url in if url.isFileURL && !store.usesManagedStorageOnly { store.receivedFamilyFolder = url } }
                .task(id: scenePhase) {
                    guard scenePhase == .active else { return }
                    await store.runForegroundSyncLoop()
                }
                .task(id: scenePhase) {
                    guard scenePhase == .active else { return }
                    invitations.restorePendingInvitation()
                    while !Task.isCancelled {
                        preferences.retryInitialArchiveIfNeeded()
                        await store.refreshCloudFolderStatus(force: false)
                        guard !Task.isCancelled else { return }
                        await store.discoverFamilyArchives()
                        do { try await Task.sleep(for: .seconds(30)) } catch { return }
                    }
                }
                .onChange(of: scenePhase) { _, phase in
                    store.setApplicationActive(phase == .active)
                    if phase == .active {
                        preferences.becameActive()
                        store.refreshReminders()
                    }
                }
        }
    }
}

private struct AppEntryView: View {
    @AppStorage("hasSeenWelcome") private var hasSeenWelcome = false
    @State private var previewWelcome = ProcessInfo.processInfo.arguments.contains("--show-welcome")

    var body: some View {
        if !hasSeenWelcome || previewWelcome {
            BrandWelcomeView {
                hasSeenWelcome = true
                previewWelcome = false
            }
        } else {
            ContentView()
        }
    }
}

private struct BrandWelcomeView: View {
    let onContinue: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            GeometryReader { geometry in
                let compactLandscape = geometry.size.width > geometry.size.height && geometry.size.height < 500
                ScrollView {
                    Group {
                        if compactLandscape {
                            HStack(spacing: 32) {
                                brandImage(size: min(geometry.size.height * 0.7, 170))
                                welcomeText(alignment: .leading)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .frame(maxWidth: 900)
                        } else {
                            VStack(spacing: 26) {
                                Spacer(minLength: 0)
                                brandImage(size: min(geometry.size.width * 0.64, geometry.size.height * 0.45, 260))
                                welcomeText(alignment: .center)
                                    .frame(maxWidth: 400)
                                Spacer(minLength: 0)
                            }
                        }
                    }
                    .padding(.horizontal, 28)
                    .padding(.vertical, 24)
                    .frame(maxWidth: .infinity)
                    .frame(minHeight: geometry.size.height)
                }
                .accessibilityIdentifier("welcome.content")
                // Keep scrolled text inside its viewport, above the separate action area.
                .clipped()
            }
            Group {
                Button(action: onContinue) {
                    HStack(spacing: 12) {
                        Text(L10n.text("Get started"))
                        Image(systemName: "arrow.right").accessibilityHidden(true)
                    }
                    .font(.headline)
                    .foregroundStyle(Color("BrandBackground"))
                    .frame(maxWidth: .infinity, minHeight: 56)
                    .background(Color("BrandIvory"), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("welcome.start")
                .frame(maxWidth: 400)
                .padding(.horizontal, 28)
                .padding(.vertical, 20)
            }
            .frame(maxWidth: .infinity)
            .background(Color("BrandBackground"))
        }
        .foregroundStyle(Color("BrandIvory"))
        .background(Color("BrandBackground").ignoresSafeArea())
    }

    private func brandImage(size: CGFloat) -> some View {
        Image("BrandIcon")
            .resizable()
            .scaledToFit()
            .frame(width: size)
            .clipShape(RoundedRectangle(cornerRadius: min(size * 0.2, 48), style: .continuous))
            .shadow(color: .black.opacity(0.16), radius: 24, x: 0, y: 16)
            .accessibilityHidden(true)
    }

    private func welcomeText(alignment: TextAlignment) -> some View {
        VStack(alignment: alignment == .leading ? .leading : .center, spacing: 14) {
            Text("Scaduto!")
                .font(.system(.largeTitle, design: .rounded, weight: .bold))
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("welcome.title")
            Text(L10n.text("Everything, at the right time"))
                .font(.title3.weight(.medium))
                .accessibilityIdentifier("welcome.tagline")
            Text(L10n.text("Food, medicines and sensors. All your expiry dates in one place."))
                .font(.body)
                .opacity(0.82)
                .accessibilityIdentifier("welcome.description")
        }
        .multilineTextAlignment(alignment)
        .fixedSize(horizontal: false, vertical: true)
    }

}
