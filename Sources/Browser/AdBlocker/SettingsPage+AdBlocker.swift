import AppKit
import Interface
import Networking

extension SettingsPage {
    func adBlockerGroups() -> [(String, [SettingsRow])] {
        func rows(_ section: CatalogueList.Section) -> [SettingsRow] {
            adBlocker.catalogue.filter { $0.section == section }.map(listRow)
        }
        return [
            ("Blocking", [blockingRow(), updateRow()]),
            ("Cookie and consent popups", rows(.consentPopups)),
            ("Filter lists", rows(.adsAndTrackers) + addedListRows() + [addListRow()]),
            ("My filters", [userRulesRow()]),
            ("Sites where ads are allowed", allowedSiteRows()),
        ].filter { !$0.1.isEmpty }
    }

    private func blockingRow() -> SettingsRow {
        let title = "Block ads and trackers"
        let control = Switch(label: title, isOn: adBlocker.choices.value.isEnabled)
        control.keyboardFocus = .always
        control.onChange = { [adBlocker] isOn in adBlocker.choices.update { $0.isEnabled = isOn } }
        return row(
            title,
            help:
                "Applies to pages loaded from now on. View > Block Ads on This Site turns it off for one site.",
            identifier: "setting-ad-blocker",
            control: control
        ) { [adBlocker] _ in control.isOn = adBlocker.choices.value.isEnabled }
    }

    private func updateRow() -> SettingsRow {
        let button = Button("Update Now")
        button.keyboardFocus = .always
        button.onPress = { [adBlocker] in adBlocker.updateNow() }
        let help: () -> String = { [adBlocker] in
            if adBlocker.isUpdating { return "Checking for new versions…" }
            let checks = adBlocker.statuses.values.compactMap { $0.record?.checkedAt }
            guard let last = checks.max() else { return "Lists update by themselves in the background." }
            return
                "Lists update by themselves. Last checked \(last.formatted(.relative(presentation: .named)))."
        }
        return adBlockerRow(
            "Updates",
            help: help,
            identifier: "setting-ad-blocker-update",
            control: button,
            update: { [adBlocker] in button.isEnabled = adBlocker.isOn && !adBlocker.isUpdating }
        )
    }

    private func listRow(_ list: CatalogueList) -> SettingsRow {
        let control = Switch(label: list.title, isOn: adBlocker.isUsed(list))
        control.keyboardFocus = .always
        control.onChange = { [adBlocker] in adBlocker.use(list, $0) }
        return adBlockerRow(
            list.title,
            help: { "\(list.about)." },
            identifier: "setting-filter-list-" + list.id,
            control: control,
            state: { [adBlocker] in adBlocker.isUsed(list) ? adBlocker.state(of: list.id) : nil }
        ) { [adBlocker] in control.isOn = adBlocker.isUsed(list) }
    }

    private func addedListRows() -> [SettingsRow] {
        adBlocker.choices.value.addedLists.enumerated().map { index, url in
            let id = FilterSubscription(custom: url).id
            // The list names itself once it is downloaded.
            let title = { [adBlocker] in adBlocker.statuses[id]?.record?.title ?? url.absoluteString }
            let control = Switch(label: title(), isOn: adBlocker.isUsed(url))
            control.keyboardFocus = .always
            control.onChange = { [adBlocker] in adBlocker.use(url, $0) }
            let remove = IconButton(.close, label: "Remove \(title())", size: .field, help: "Remove")
            remove.keyboardFocus = .always
            remove.onPress = { [adBlocker] in adBlocker.remove(url) }
            remove.automationIdentifier = "setting-added-list-\(index)-remove"
            return adBlockerRow(
                title(),
                help: { "\(url.host(percentEncoded: false) ?? "")." },
                identifier: "setting-added-list-\(index)",
                control: control,
                aside: remove,
                state: { [adBlocker] in adBlocker.isUsed(url) ? adBlocker.state(of: id) : nil }
            ) { [adBlocker] in
                control.isOn = adBlocker.isUsed(url)
                control.label = title()
                remove.label = "Remove \(title())"
            }
        }
    }

    private func addListRow() -> SettingsRow {
        let title = "Add a list"
        let field = TextField("", placeholder: "https://", label: title)
        field.onCommand = { [weak self, weak field] command in
            guard let self, let field else { return false }
            switch command {
            case .commit:
                let address = field.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !address.isEmpty else { return true }
                // Adding the list replaces this row, and with it the text.
                if let problem = adBlocker.add(address) { mark(field, problem) }
            case .cancel: display(nil, in: field)
            case .moveUp, .moveDown: return false
            }
            return true
        }
        field.onChange = { [weak self, weak field] _ in
            guard let self, let field else { return }
            mark(field, nil)
        }
        return row(
            title,
            help:
                "The address of a list in the format of EasyList or a hosts file. Add only lists you trust: "
                + "they decide what every page may load.",
            identifier: "setting-add-filter-list",
            control: FieldColumn(field),
            keyView: field.editor
        )
    }

    private func userRulesRow() -> SettingsRow {
        let button = Button("Edit…")
        button.keyboardFocus = .always
        button.onPress = { [weak self, weak button] in
            guard let self, let window = button?.window else { return }
            Task { [adBlocker, editFilters] in
                editFilters(await adBlocker.userRules, window) { rules in
                    guard let rules else { return }
                    Task {
                        do { try await adBlocker.setUserRules(rules) } catch { NSApp.presentError(error) }
                    }
                }
            }
        }
        return adBlockerRow(
            "Rules",
            help: { [adBlocker] in
                let rules = AdBlocker.count(adBlocker.statuses[FilterLists.userListID]?.summary?.applied ?? 0)
                return "\(rules) of your own."
            },
            identifier: "setting-my-filters",
            control: button
        )
    }

    private func allowedSiteRows() -> [SettingsRow] {
        let sites = adBlocker.choices.value.allowedSites.sorted()
        guard !sites.isEmpty else {
            let none = SettingsRow("No sites", help: "A site you turn the adblocker off for appears here.")
            none.automationIdentifier = "setting-allowed-site-none-row"
            return [none]
        }
        return sites.enumerated().map { index, site in
            let button = IconButton(
                .close,
                label: "Block ads on \(site)",
                size: .field,
                help: "Block ads again"
            )
            button.keyboardFocus = .always
            button.onPress = { [adBlocker] in adBlocker.setBlocks(true, on: site) }
            return row(
                site,
                help: "Nothing is blocked on this site.",
                identifier: "setting-allowed-site-\(index)",
                control: button
            )
        }
    }

    /// A row whose texts and status follow the state of the lists.
    private func adBlockerRow(
        _ title: @escaping @autoclosure () -> String,
        help: @escaping () -> String,
        identifier: String,
        control: NSView,
        aside: NSView? = nil,
        state: @escaping () -> AdBlocker.ListState? = { nil },
        update: @escaping () -> Void = {}
    ) -> SettingsRow {
        weak var shown: SettingsRow?
        update()
        let made = row(
            title(),
            help: help(),
            identifier: identifier,
            control: control,
            also: aside.map { [$0] } ?? []
        ) { _ in
            shown?.title = title()
            shown?.help = help()
            let state = state()
            shown?.status = state?.status
            shown?.note = state?.note
            update()
        }
        let first = state()
        made.status = first?.status
        made.note = first?.note
        made.aside = aside
        shown = made
        return made
    }
}

extension AdBlocker {
    /// What the row of a list in use shows.
    struct ListState {
        var status: SettingsRowStatus
        /// Why the list has a problem and what happens next.
        var note: String?
    }

    static func count(_ rules: Int) -> String {
        rules == 1 ? "1 rule" : "\(rules.formatted()) rules"
    }

    /// Nil while nothing is blocked, because no list is then in use.
    func state(of id: String) -> ListState? {
        guard isOn else { return nil }
        let status = statuses[id]
        let record = status?.record
        guard let record, record.isDownloaded else {
            guard let error = record?.lastError else {
                return ListState(
                    status: isUpdating
                        ? SettingsRowStatus("Downloading", mark: .busy) : SettingsRowStatus("Not downloaded")
                )
            }
            let next = record?.nextCheckAt.flatMap { date in
                date > .now ? " Trying again \(date.formatted(.relative(presentation: .named)))." : nil
            }
            return ListState(
                status: SettingsRowStatus("Not downloaded", mark: .failed),
                note: error + (next ?? "")
            )
        }
        // The rules are counted once the list is ready for use.
        guard let rules = status?.summary?.applied else {
            return ListState(status: SettingsRowStatus("Preparing", mark: .busy))
        }
        guard let error = record.lastError else {
            return ListState(status: SettingsRowStatus(Self.count(rules)))
        }
        let copy = record.checkedAt.map {
            " Using the copy from \($0.formatted(.relative(presentation: .named)))."
        }
        return ListState(
            status: SettingsRowStatus(Self.count(rules), mark: .warning),
            note: "Couldn’t update. \(error)" + (copy ?? "")
        )
    }
}
