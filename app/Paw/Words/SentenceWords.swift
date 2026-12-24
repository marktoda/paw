import Foundation

/// "it has no decryption key" as a sentence: "It has no decryption key."
func asSentence(_ text: String) -> String {
    let capitalised = capitalised(text)
    guard !capitalised.isEmpty else { return capitalised }
    return capitalised.hasSuffix(".") ? capitalised : capitalised + "."
}

/// "a", "a and b", "a, b and c".
func listed(_ names: [String]) -> String {
    guard let last = names.last, names.count > 1 else { return names.first ?? "" }
    return names.dropLast().joined(separator: ", ") + " and " + last
}

func capitalised(_ text: String) -> String {
    text.prefix(1).uppercased() + text.dropFirst()
}
