import SwiftUI

/// The guide's last page: the status-panel choices users otherwise have to
/// hunt for in Settings.
///
/// It deliberately writes through the same store setter the Settings panes
/// use (`setPopupSection`) instead of keeping a draft and applying it on Done.
/// A tick here is a real setting, so leaving the guide with Done and leaving it
/// any other way produce the same result.
///
/// ZTAT-PATCH: The menu-bar preset card is omitted in ztat — the embedded host
/// never constructs MenuBarInstancesRuntime, so a tick would write an enabled
/// preset no runtime consumes (guide keeps panel sections and the single icon).
struct IconGuideSetupView: View {
    @ObservedObject var settings: SettingsStore
    /// Only used to ask for Bluetooth authorization the same way the panel
    /// page does: ticking Bluetooth with no authorization shows an empty
    /// section.
    var statusStore: SystemStatusStore? = nil
    @EnvironmentObject private var localization: Localization

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(localization.string(.guideSetupTitle))
                .font(.title3.weight(.semibold))

            Text(localization.string(.guideSetupDescription))
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            // ZTAT-PATCH: Only the panel card is offered; no menu-bar preset rows.
            setupCard(
                title: .guideSetupPanelTitle,
                subtitle: .guideSetupPanelDescription,
                items: panelItems
            )
        }
    }

    // MARK: - Cards

    /// Tall enough for about seven rows; longer catalogs scroll inside the
    /// card instead of growing the page. 206pt is the measured value that makes
    /// this page's body as tall as the anatomy page in English and Chinese, so
    /// the third page no longer ends about 26pt short of the first two. A
    /// taller value would make this page the tallest one and resize the guide
    /// window when the user reaches it.
    private static let listHeight: CGFloat = 206

    private func setupCard(
        title: LocalizationKey,
        subtitle: LocalizationKey,
        items: [IconGuideSetupItem]
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(localization.string(title))
                    .font(.subheadline.weight(.semibold))
                Text(localization.string(subtitle))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.bottom, 2)

            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 7) {
                    ForEach(items) { item in
                        setupRow(item)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(.trailing, 2)
            }
            .scrollIndicators(.visible)
            // A fixed height on both cards keeps the two columns even and the
            // page height stable across languages and item counts.
            .frame(height: Self.listHeight)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(Color.secondary.opacity(0.08))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(Color.secondary.opacity(0.12), lineWidth: 1)
        )
    }

    /// The whole row toggles, not just the checkbox: a first-run guide should
    /// be forgiving to click. The checkbox still draws the state, but hit
    /// testing belongs to the row's button so a text or preview click cannot
    /// fight the checkbox.
    private func setupRow(_ item: IconGuideSetupItem) -> some View {
        Button {
            item.isOn.wrappedValue.toggle()
        } label: {
            HStack(spacing: 6) {
                Toggle("", isOn: item.isOn)
                    .toggleStyle(.checkbox)
                    .labelsHidden()
                    .allowsHitTesting(false)

                HStack(spacing: 6) {
                    if let symbol = item.symbol {
                        Image(systemName: symbol)
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .frame(width: 16, alignment: .center)
                            .accessibilityHidden(true)
                    }
                    Text(item.title)
                        .font(.callout)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(item.title)
    }

    // MARK: - Items

    private var panelItems: [IconGuideSetupItem] {
        IconGuideSetupActions.orderedPanelSections(settings: settings).map { section in
            IconGuideSetupItem(
                id: "panel.\(section.rawValue)",
                title: localization.string(section.titleKey),
                symbol: section.systemImage,
                isOn: Binding(
                    get: { settings.enabledPopupSections.contains(section) },
                    set: { enabled in
                        let needsAuthorization = IconGuideSetupActions.setPopupSection(
                            section,
                            enabled: enabled,
                            settings: settings
                        )
                        guard needsAuthorization else { return }
                        statusStore?.requestBluetoothAuthorization()
                    }
                )
            )
        }
    }
}

/// The guide's writes, kept out of the view so they can be tested without
/// driving a checkbox. Both calls go through the same store APIs the Settings
/// panes use.
@MainActor
enum IconGuideSetupActions {
    /// The panel's own order, so the guide lists modules exactly as the
    /// Settings panel page does (including any reordering the user has done).
    static func orderedPanelSections(settings: SettingsStore) -> [PopupSection] {
        settings.popupSectionOrder
    }

    /// Returns whether the caller should ask for Bluetooth access, matching the
    /// panel page: only when the section is being turned on.
    @discardableResult
    static func setPopupSection(
        _ section: PopupSection,
        enabled: Bool,
        settings: SettingsStore
    ) -> Bool {
        let wasEnabled = settings.enabledPopupSections.contains(section)
        settings.setPopupSection(section, enabled: enabled)
        return section == .bluetooth && enabled && !wasEnabled
    }
}

private struct IconGuideSetupItem: Identifiable {
    let id: String
    let title: String
    var symbol: String? = nil
    let isOn: Binding<Bool>
}
