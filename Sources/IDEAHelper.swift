import AppKit
import Combine

/// Only offer versions tied to an installed IDE. Old JetBrains settings can outlive the app.
struct IDEAInstallation: Equatable, Identifiable {
    let settings: IDEASettings
    let running: Bool
    /// False for the settings an earlier version left behind.
    var installed = true
    var id: URL { settings.directory }
    var product: String { IDEAProduct.match(id.lastPathComponent)?.product.name ?? "IDE" }
    var version: String { IDEAProduct.match(id.lastPathComponent)?.version ?? "" }
    var inUse: Bool { running || settings.isLocked }

    private struct Product: Decodable {
        let productCode: String
        let dataDirectoryName: String
    }

    @MainActor static func installed() -> [Self] {
        #if GITPICK_TESTING
        // A disposable GitPick build must never offer to update the user's IDE.
        return []
        #else
        let workspace = NSWorkspace.shared
        let identifiers = IDEAProduct.supported.flatMap { [$0.bundleID, $0.bundleID + "-EAP"] }
        let running = workspace.runningApplications.filter {
            ($0.bundleIdentifier ?? "").lowercased().hasPrefix("com.jetbrains.")
        }
        let runningURLs = Set(running.compactMap(\.bundleURL))
        var urls = Set(identifiers.flatMap { workspace.urlsForApplications(withBundleIdentifier: $0) })
        urls.formUnion(runningURLs)
        // Launch Services may not have indexed an app, and an identifier here may be out of date.
        // product-info.json decides in resolve(), so any bundle that carries one is a candidate.
        let manager = FileManager.default
        let home = manager.homeDirectoryForCurrentUser
        for folder in [URL(fileURLWithPath: "/Applications", isDirectory: true),
                       home.appendingPathComponent("Applications", isDirectory: true)] {
            let bundles = (try? manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
            for app in bundles where app.pathExtension == "app" &&
                manager.fileExists(atPath: app.appendingPathComponent("Contents/Resources/product-info.json").path) {
                urls.insert(app)
            }
        }
        let base = home.appendingPathComponent("Library/Application Support/JetBrains", isDirectory: true)
        return resolve(Array(urls), running: runningURLs, settings: base)
        #endif
    }

    /// One entry per settings directory of every installed IDE. Earlier versions keep their own
    /// directories, and several copies of one version share one.
    static func resolve(_ apps: [URL], running: Set<URL>, settings: URL) -> [Self] {
        var inUse = [String: Bool]()
        for url in apps {
            let info = url.appendingPathComponent("Contents/Resources/product-info.json")
            guard let data = try? Data(contentsOf: info),
                  let product = try? JSONDecoder().decode(Product.self, from: data),
                  IDEAProduct.supported.contains(where: { $0.code == product.productCode }),
                  IDEASettings.isSelector(product.dataDirectoryName) else { continue }
            let name = product.dataDirectoryName
            inUse[name] = inUse[name] == true || running.contains(url)
        }
        let products = Set(inUse.keys.compactMap { IDEAProduct.match($0)?.product })
        var names = Set(inUse.keys)
        for name in (try? FileManager.default.contentsOfDirectory(atPath: settings.path)) ?? [] {
            if let match = IDEAProduct.match(name), products.contains(match.product) { names.insert(name) }
        }
        return names.map { name in
            Self(settings: IDEASettings(directory: settings.appendingPathComponent(name, isDirectory: true)),
                 running: inUse[name] == true, installed: inUse[name] != nil)
        }.sorted {
            if $0.product != $1.product { return $0.product.localizedStandardCompare($1.product) == .orderedAscending }
            return $0.version.localizedStandardCompare($1.version) == .orderedDescending
        }
    }
}

@MainActor
final class IDEAHelper: ObservableObject {
    struct Item: Identifiable, Equatable {
        let installation: IDEAInstallation
        let status: IDEASettings.Status
        let inUse: Bool
        /// An installed version that has never been started has no settings yet.
        var missing = false
        var id: URL { installation.id }
        var known: Bool { status == .enabled || status == .disabled }
    }

    /// All versions of one IDE. The user sees a single switch for them.
    struct Group: Identifiable, Equatable {
        let product: String
        let items: [Item]
        var id: String { product }
        /// The versions whose saved value can be read and changed.
        var switchable: [Item] { items.filter(\.known) }
        var enabled: Bool { !switchable.isEmpty && switchable.allSatisfy { $0.status == .enabled } }
    }

    var groups: [Group] {
        Dictionary(grouping: items, by: \.installation.product).map { Group(product: $0.key, items: $0.value) }
            .sorted { $0.product.localizedStandardCompare($1.product) == .orderedAscending }
    }

    /// What the switch shows: the saved values, with the changes that are still waiting applied.
    func isOn(_ group: Group) -> Bool {
        !group.switchable.isEmpty && group.switchable.allSatisfy { pending[$0.id] ?? ($0.status == .enabled) }
    }

    func set(_ group: Group, enabled: Bool) {
        for item in group.switchable { set(item, enabled: enabled) }
    }

    @Published private(set) var items = [Item]()
    /// Changes that wait for the IDE to exit, with the value each one will write.
    @Published private(set) var pending = [URL: Bool]()
    @Published private(set) var messages = [URL: String]()
    @Published private(set) var confirmation: String?
    private var failed = [URL: Bool]()
    private let discover: @MainActor () -> [IDEAInstallation]
    private var waiter: Task<Void, Never>?

    init(discover: @escaping @MainActor () -> [IDEAInstallation] = { IDEAInstallation.installed() }) {
        self.discover = discover
        refresh()
    }

    func refresh() {
        let latest = discover().map { found in
            Item(installation: found, status: found.settings.status(), inUse: found.inUse,
                 missing: !FileManager.default.fileExists(atPath: found.settings.directory.path))
        }.filter { $0.installation.installed || $0.known }  // Unreadable settings of an earlier version are not ours to report.
        if items != latest { items = latest }
        // A failure stays visible until the setting reaches the value that was asked for.
        for item in latest where messages[item.id] != nil && item.status == Self.status(failed[item.id] ?? true) {
            messages[item.id] = nil
            failed[item.id] = nil
        }
        for (id, target) in pending {
            // A setting changed by hand while waiting is respected, not rewritten.
            guard let entry = latest.first(where: { $0.id == id }), entry.status == Self.status(!target) else {
                pending[id] = nil
                continue
            }
            guard !entry.inUse else { continue }
            pending[id] = nil
            apply(entry, target)
        }
        if pending.isEmpty {
            waiter?.cancel()
            waiter = nil
        }
    }

    private static func status(_ enabled: Bool) -> IDEASettings.Status { enabled ? .enabled : .disabled }

    /// Asking for the value the IDE already has withdraws a change that is still waiting.
    func set(_ item: Item, enabled: Bool) {
        refresh()
        guard let current = items.first(where: { $0.id == item.id }) else { return }
        guard current.status == Self.status(!enabled) else {
            pending[item.id] = nil
            if pending.isEmpty {
                waiter?.cancel()
                waiter = nil
            }
            return
        }
        guard pending[item.id] == nil else { return }
        messages[item.id] = nil
        confirmation = nil
        if !current.inUse {
            apply(current, enabled)
        } else {
            pending[current.id] = enabled
            // Stay alive if the main window is closed. No launch agent or persistent job.
            if waiter == nil {
                waiter = Task { [weak self] in
                    while !Task.isCancelled {
                        do { try await Task.sleep(for: .seconds(2)) } catch { return }
                        guard let self, !self.pending.isEmpty else { return }
                        self.refresh()
                    }
                }
            }
        }
    }

    private func apply(_ entry: Item, _ enabled: Bool) {
        let settings = entry.installation.settings
        do {
            if enabled { try settings.enable() } else { try settings.disable() }
            messages[entry.id] = nil
            failed[entry.id] = nil
            confirmation = entry.installation.product + (enabled ? " 已开启" : " 已关闭")
                + " Use credential helper，下次启动时生效。"
        } catch {
            messages[entry.id] = error.localizedDescription
            failed[entry.id] = enabled
        }
        if let index = items.firstIndex(where: { $0.id == entry.id }) {
            items[index] = Item(installation: entry.installation, status: settings.status(), inUse: entry.installation.inUse,
                                missing: entry.missing)
        }
    }
}
