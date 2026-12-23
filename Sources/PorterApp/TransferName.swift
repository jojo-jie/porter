import Foundation

enum TransferName {
    // Do not assume either filesystem distinguishes names differing only by case.
    static func key(_ name: String) -> String {
        name.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
    }
}
