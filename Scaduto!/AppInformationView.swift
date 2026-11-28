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

struct AppInformationView: View {
    @Environment(\.dismiss) private var dismiss
    private var language: String { Bundle.main.preferredLocalizations.first ?? "en" }
    private var policy: String {
        guard let url = Bundle.main.url(forResource: "Privacy-" + language, withExtension: "md")
            ?? Bundle.main.url(forResource: "Privacy-en", withExtension: "md"),
            let text = try? String(contentsOf: url, encoding: .utf8)
        else { return L10n.text("Privacy information") }
        return text
    }
    var body: some View {
        NavigationStack {
            List {
                Section("Scaduto!") {
                    LabeledContent(
                        L10n.text("Version"),
                        value: (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.9") + " ("
                            + (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1") + ")")
                    Text(L10n.text("Developed with assistance from OpenAI Codex."))
                }
                Section(L10n.text("Privacy information")) {
                    Text(.init(policy)).font(.body).textSelection(.enabled)
                }
                Section(L10n.text("Licences and sources")) {
                    Text(
                        L10n.text(
                            "Scaduto! source code is distributed under Apache License 2.0. External services’ data and images retain their own licences."
                        ))
                    Link("Apache License 2.0", destination: URL(string: "https://www.apache.org/licenses/LICENSE-2.0")!)
                    Link("Open Food Facts", destination: URL(string: "https://world.openfoodfacts.org/terms-of-use")!)
                }
            }
            .navigationTitle(L10n.text("About"))
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button(L10n.text("Done")) { dismiss() } } }
        }
    }
}
