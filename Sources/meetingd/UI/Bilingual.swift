import SwiftUI

/// TR | EN | TR+EN for cards and Defter entries.
/// One app-wide choice; the English comes from `Translations` (filled by the sweep, not live).
enum TextLang: String, CaseIterable { case tr, en, both }

struct LangSwitch: View {
    @AppStorage("textLang") private var lang = TextLang.tr.rawValue
    var body: some View {
        if Team.personal { picker } else { EmptyView() }
    }
    private var picker: some View {
        Picker("Language", selection: $lang) { Text("TR").tag("tr"); Text("EN").tag("en"); Text("TR+EN").tag("both") }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
            .help("Cards and notebook entries: Turkish, English, or both")
    }
}

/// The Turkish text as the caller draws it (highlight, strike…), plus or instead of its English.
struct LangText<TR: View>: View {
    let text: String
    var enFont: Font = .callout
    @ViewBuilder let tr: () -> TR
    @AppStorage("textLang") private var lang = TextLang.tr.rawValue

    var body: some View {
        if !Team.personal { tr() } else { translated }
    }
    @ViewBuilder private var translated: some View {
        let en = Translations.en(text)
        switch TextLang(rawValue: lang) ?? .tr {
        case .tr: tr()
        case .en:
            if let en { Text(en).font(enFont) } else {
                VStack(alignment: .leading, spacing: 2) { tr(); Text("translation pending").font(.caption2).foregroundStyle(.orange) }
            }
        case .both:
            VStack(alignment: .leading, spacing: 3) {
                tr()
                if let en { Text(en).font(enFont).italic().foregroundStyle(.secondary) }
                else { Text("EN translation pending").font(.caption2).foregroundStyle(.orange) }
            }
        }
    }
}
