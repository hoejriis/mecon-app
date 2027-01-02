import SwiftUI

/// The text of the app's license: the repository's `LICENSE`, which `project.yml` copies into the app.
struct MeconLicenseView: View {
  @Environment(\.appTheme) private var theme

  /// The license split at its blank lines, so that only the paragraphs on screen are laid out. The
  /// file's own line breaks and indents are for 72 columns; the words are unchanged.
  static func paragraphs(in bundle: Bundle = .main) -> [String] {
    guard let url = bundle.url(forResource: "LICENSE", withExtension: nil),
          let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
    return text.components(separatedBy: "\n\n")
      .map { $0.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
      .filter { !$0.isEmpty }
  }

  var body: some View {
    let paragraphs = Self.paragraphs()
    ScrollView {
      LazyVStack(alignment: .leading, spacing: 12) {
        ForEach(paragraphs.indices, id: \.self) { index in
          Text(verbatim: paragraphs[index])
        }
      }
      .font(.footnote)
      .textSelection(.enabled)
      .padding()
    }
    .meconIdentifier(.aboutLicenseText)
    .themedCanvas(theme)
    .navigationTitle(L10n.Settings.About.license)
    .navigationBarTitleDisplayMode(.inline)
  }
}

#Preview {
  NavigationStack {
    MeconLicenseView()
  }
}
