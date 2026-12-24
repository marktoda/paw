import SwiftUI

/// Settings › AutoFill › Suggest one-time codes: whether paw keeps which
/// passwords have a one-time code, learned when one is opened or filled on
/// this iPhone, so a code field lists them and iOS suggests them (core
/// `OneTimeCodeEntries`, design 2.10). It is a fact learned from decrypted
/// text kept outside a sealed copy, so it is off until turned on (design
/// 5.6 rule 6). Off deletes the list and its suggestions; a code still
/// fills through search. The core keeps the switch beside the list, so the
/// AutoFill extension honours it too.
struct OneTimeCodeSettingsSection: View {
    let suggestions: AutoFillSuggestions

    var body: some View {
        Section {
            Toggle(isOn: Binding(
                get: { suggestions.codesEnabled },
                set: { suggestions.setCodesEnabled($0) })
            ) {
                Text("Suggest one-time codes")
                    .foregroundStyle(PawColor.label)
            }
            .accessibilityIdentifier("settings-one-time-codes")
            if let problem = suggestions.codesProblem {
                ErrorRow(kind: .error, problem: "Code suggestions weren't changed", nextStep: problem)
            }
        } footer: {
            Text("Keeps a list of which passwords have a code.")
                .font(PawFont.footnote)
                .foregroundStyle(PawColor.labelSecondary)
        }
    }
}
