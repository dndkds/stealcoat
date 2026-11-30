import SwiftUI
import UniformTypeIdentifiers
import IconCore

@MainActor
final class Studio: ObservableObject {
    @Published var rows: [Assignment] = []
    @Published var query = ""
    @Published var assignedOnly = false
    @Published var selection: String?
    @Published var objectTargets: [CustomizationTarget] = []
    @Published var selectedObjectPath: String?
    @Published var selectedObjectImage: URL?
    @Published var selectedAssetByTarget: [String: String] = [:]
    @Published var appearance = DesktopAppearanceStore().current()
    @Published var profiles: [CustomizationProfile] = []
    @Published var profileName = "Моя тема"
    @Published var listFilter = "Все"
    @Published private(set) var status = ""
    @Published private(set) var results: [String: String] = [:]
    @Published private(set) var busy = false
    @Published private(set) var systemIconsNeedRefresh = false

    let store = IconStore()
    let systemApps = SystemAppPresentationStore()
    private let shortcuts = DockShortcut()
    let library = IconAssetLibrary()
    let appearanceStore = DesktopAppearanceStore()

    var visibleRows: [Assignment] {
        rows.filter { row in
            (!assignedOnly || row.image != nil || row.requiresChoice)
                && (query.isEmpty || row.app.name.localizedCaseInsensitiveContains(query)
                    || row.app.bundleID.localizedCaseInsensitiveContains(query))
                && (listFilter == "Все"
                    || (listFilter == "С назначенной иконкой" && row.image != nil)
                    || (listFilter == "Изменяемые" && row.app.availability == .direct)
                    || (listFilter == "Системные" && row.app.availability == .system))
        }
    }

    var chosen: Assignment? { rows.first { $0.id == selection } }
    var ready: [Assignment] { rows.filter { $0.enabled && $0.image != nil && $0.app.availability == .direct } }
    var restorable: [Assignment] { rows.filter { $0.enabled && store.hasBackup(for: $0.app) } }
    var restorableSystem: [Assignment] { rows.filter { $0.enabled && systemApps.hasOverride(for: $0.app) } }
    var systemShortcuts: [Assignment] {
        rows.filter { $0.enabled && $0.image != nil && NativeIconMethod.method(for: $0.app) == .mirror }
    }

    func scan() {
        let previous = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
        rows = ApplicationCatalog.scan().map { app in
            if let old = previous[app.id], old.app.bundleID == app.bundleID { return old }
            var row = Assignment(app: app)
            let currentImage = app.availability == .system
                ? systemApps.currentImageURL(for: app) : store.currentImageURL(for: app)
            if let currentImage {
                if let target = CustomizationTarget(url: app.resolvedURL),
                   let asset = try? library.importImage(currentImage, for: target) {
                    row.image = asset.url
                    selectedAssetByTarget[target.path] = asset.id
                } else {
                    row.image = currentImage
                }
                row.enabled = true
            }
            return row
        }
        status = "Найдено приложений: \(rows.count)"
        profiles = library.profiles
    }

    func importFolder() {
        let panel = NSOpenPanel()
        panel.title = "Выбрать папку с темой"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        let favorite = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Pictures")
        if FileManager.default.fileExists(atPath: favorite.path) { panel.directoryURL = favorite }
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        do {
            rows = try Theme.importFolder(folder, apps: rows.map(\.app))
            for index in rows.indices {
                let row = rows[index]
                guard let target = CustomizationTarget(url: row.app.resolvedURL) else { continue }
                for candidate in row.candidates {
                    if let asset = try? library.importImage(candidate, for: target), candidate == row.image {
                        selectedAssetByTarget[target.path] = asset.id
                        rows[index].image = asset.url
                    }
                }
            }
            results = [:]
            assignedOnly = true
            status = "Подобрано иконок: \(rows.filter { $0.image != nil }.count). Требуют выбора: \(rows.filter(\.requiresChoice).count)."
            selection = visibleRows.first?.id
        } catch { status = error.localizedDescription }
    }

    func chooseImage(for row: Assignment) {
        let panel = NSOpenPanel()
        panel.title = "Выбрать иконку для \(row.app.name)"
        panel.allowedContentTypes = [.png, .icns]
        guard panel.runModal() == .OK, let image = panel.url else { return }
        assign(image, to: row)
    }

    func assign(_ image: URL, to row: Assignment) {
        guard let index = rows.firstIndex(where: { $0.id == row.id }), Theme.isImage(image) else {
            status = "Выбери читаемое изображение PNG или ICNS."
            return
        }
        rows[index].image = image
        rows[index].enabled = true
        if let target = CustomizationTarget(url: row.app.resolvedURL),
           let asset = try? library.importImage(image, for: target) {
            selectedAssetByTarget[target.path] = asset.id
            rows[index].image = asset.url
        }
        results[row.id] = nil
    }

    func addObject() {
        let panel = NSOpenPanel()
        panel.title = "Добавить файл, папку или диск"
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url, let target = CustomizationTarget(url: url) else { return }
        if !objectTargets.contains(where: { $0.path == target.path }) { objectTargets.append(target) }
        selectedObjectPath = target.path
        selectedObjectImage = library.assets(for: target).first.flatMap { $0.url }
    }

    func selectObject(path: String?) {
        selectedObjectPath = path
        guard let target = objectTargets.first(where: { $0.path == path }) else {
            selectedObjectImage = nil
            return
        }
        let variants = library.assets(for: target)
        selectedObjectImage = variants.first(where: { $0.id == selectedAssetByTarget[target.path] })?.url ?? variants.first?.url
    }

    func chooseObjectIcon() {
        let panel = NSOpenPanel()
        panel.title = "Выбрать вариант значка"
        panel.allowedContentTypes = [.png, .icns]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        assignObjectIcon(url)
    }

    func assignObjectIcon(_ url: URL) {
        guard let target = selectedObject else { return }
        guard Theme.isImage(url) else { status = "Выбери читаемое изображение PNG или ICNS."; return }
        do {
            let asset = try library.importImage(url, for: target)
            selectedAssetByTarget[target.path] = asset.id
            selectedObjectImage = asset.url
            status = "Иконка добавлена в библиотеку."
        } catch { status = error.localizedDescription }
    }

    var selectedObject: CustomizationTarget? { objectTargets.first { $0.path == selectedObjectPath } }

    func applyObjectIcon() {
        guard let target = selectedObject, let image = selectedObjectImage else { return }
        do {
            try store.apply(image, to: target.url)
            status = "Иконка применена: \(target.name)"
        } catch { status = error.localizedDescription }
    }

    func restoreObjectIcon() {
        guard let target = selectedObject else { return }
        do {
            try store.restore(itemURL: target.url)
            status = "Исходная иконка восстановлена: \(target.name)"
        } catch { status = error.localizedDescription }
    }

    func selectAsset(_ asset: IconAsset, for row: Assignment) {
        guard let index = rows.firstIndex(where: { $0.id == row.id }),
              let target = CustomizationTarget(url: row.app.resolvedURL) else { return }
        rows[index].image = asset.url
        rows[index].enabled = true
        selectedAssetByTarget[target.path] = asset.id
    }

    func selectObjectAsset(_ asset: IconAsset) {
        guard let target = selectedObject else { return }
        selectedObjectImage = asset.url
        selectedAssetByTarget[target.path] = asset.id
    }

    func saveProfile() {
        guard !profileName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { status = "Введи название профиля."; return }
        do {
            var assignment = selectedAssetByTarget
            var bundleIDs: [String: String] = [:]
            for row in rows where row.image != nil {
                guard let target = CustomizationTarget(url: row.app.resolvedURL),
                      let asset = try? library.importImage(row.image!, for: target) else { continue }
                assignment[target.path] = asset.id
                bundleIDs[target.path] = row.app.bundleID
            }
            if let target = selectedObject, let image = selectedObjectImage,
               let asset = try? library.importImage(image, for: target) {
                assignment[target.path] = asset.id
                if let bundleID = target.bundleID { bundleIDs[target.path] = bundleID }
            }
            var profile = library.profile(matching: profileName)
                ?? CustomizationProfile(name: profileName)
            profile.iconsByTarget = assignment
            profile.bundleIDsByTarget = bundleIDs
            profile.appearance = appearance
            profile.lastAppliedTargets = nil
            profile.lastAppliedAppearance = false
            try library.save(profile)
            profiles = library.profiles
            status = "Профиль сохранён."
        } catch { status = error.localizedDescription }
    }

    func applyProfile(_ profile: CustomizationProfile) {
        let report = CustomizationManager(library: library, icons: store, appearance: appearanceStore).apply(profile)
        if report.icons.contains(where: { $0.success && $0.path.hasPrefix("/System/") }) {
            systemIconsNeedRefresh = true
        }
        appearance = appearanceStore.current()
        profiles = library.profiles
        status = "Профиль: успешно \(report.succeeded), ошибок \(report.failed)."
    }

    func restoreProfile(_ profile: CustomizationProfile) {
        let report = CustomizationManager(library: library, icons: store, appearance: appearanceStore).restore(profile)
        if report.icons.contains(where: { $0.success && $0.path.hasPrefix("/System/") }) {
            systemIconsNeedRefresh = true
        }
        appearance = appearanceStore.current()
        profiles = library.profiles
        status = "Откат профиля: успешно \(report.succeeded), ошибок \(report.failed)."
    }

    func deleteProfile(_ profile: CustomizationProfile) {
        do { try library.deleteProfile(profile); profiles = library.profiles }
        catch { status = error.localizedDescription }
    }

    func applyAppearance() {
        do { try appearanceStore.apply(appearance); status = "Настройки оформления сохранены. Dock можно перезапустить отдельной кнопкой для применения." }
        catch { status = error.localizedDescription }
    }

    func restoreAppearance() {
        do { try appearanceStore.restoreLast(); appearance = appearanceStore.current(); status = "Предыдущие настройки оформления восстановлены." }
        catch { status = error.localizedDescription }
    }

    func applyDockNow() {
        do { try appearanceStore.applyDockChangesNow(); status = "Dock перезапущен и перечитал настройки." }
        catch { status = error.localizedDescription }
    }

    func toggle(_ id: String, value: Bool) {
        if let index = rows.firstIndex(where: { $0.id == id }) { rows[index].enabled = value }
    }

    func apply() {
        let work = ready
        summarize("Применено") { store.applyBatch(work) }
    }

    func applySystemIcons(_ work: [Assignment]) {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        var completed = 0
        for row in work {
            do {
                guard let sourceImage = row.image else { throw IconError.invalidImage }
                let target = CustomizationTarget(url: row.app.resolvedURL)
                let image = target.flatMap { selectedAssetByTarget[$0.path] }
                    .flatMap { library.asset(id: $0)?.url } ?? sourceImage
                _ = try systemApps.apply(image, to: row.app)
                results[row.id] = "Значок обновлён в Dock и Launchpad."
                completed += 1
            } catch { results[row.id] = error.localizedDescription }
        }
        systemIconsNeedRefresh = completed > 0
        status = "Системные значки: применено \(completed) из \(work.count). Перезапусти Dock/Launchpad отдельной кнопкой для отображения."
    }

    func restoreSystemIcons(_ work: [Assignment]) {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        var completed = 0
        for row in work {
            do {
                try systemApps.restore(row.app)
                results[row.id] = "Исходный значок восстановлен."
                completed += 1
            } catch { results[row.id] = error.localizedDescription }
        }
        systemIconsNeedRefresh = completed > 0
        status = "Системные значки: восстановлено \(completed) из \(work.count). Перезапусти Dock/Launchpad отдельной кнопкой для отображения."
    }

    func restoreSelected() {
        restore(restorable)
        restoreSystemIcons(restorableSystem)
    }

    func refreshSystemIcons() {
        do {
            try systemApps.refreshDockAndLaunchpad()
            systemIconsNeedRefresh = false
            status = "Dock и Launchpad перечитали значки."
        } catch { status = error.localizedDescription }
    }

    func restore(_ rows: [Assignment]) {
        summarize("Восстановлено") { store.restoreBatch(rows.map(\.app)) }
    }

    private func summarize(_ verb: String, work: () -> [BatchOutcome]) {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        let outcomes = work()
        var completed = 0
        for outcome in outcomes {
            switch outcome.result {
            case .success:
                completed += 1
                results[outcome.id] = verb
            case .failure(let error): results[outcome.id] = error.localizedDescription
            }
        }
        status = "\(verb): \(completed) из \(outcomes.count). Подробности в карточках приложений."
    }

    func existingShortcut(for row: Assignment) -> URL? {
        shortcuts.existing(for: row.app)
    }

    func showShortcut(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func makeShortcuts(_ rows: [Assignment]) {
        guard let executable = Bundle.main.url(forResource: "IconStudioShortcut", withExtension: nil) else {
            status = "Открой собранное приложение из папки проекта."
            return
        }
        var created: [URL] = []
        summarize("Ярлык создан") {
            rows.map { row in
                let result = Result {
                    guard let image = row.image else { throw IconError.invalidImage }
                    created.append(try shortcuts.create(for: row.app, image: image, executable: executable))
                }
                return BatchOutcome(app: row.app, result: result)
            }
        }
        if created.count == 1 {
            NSWorkspace.shared.activateFileViewerSelecting(created)
        } else if !created.isEmpty {
            NSWorkspace.shared.activateFileViewerSelecting([shortcuts.directory])
        }
    }
}

struct StudioView: View {
    @StateObject private var studio = Studio()
    @State private var section = "apps"
    @StateObject private var snapshots = SnapshotScreenModel()

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            Picker("Раздел", selection: $section) {
                Text("Приложения").tag("apps")
                Text("Файлы и папки").tag("objects")
                Text("Оформление").tag("appearance")
                Text("Профили").tag("profiles")
                Text("Системный снимок").tag("snapshot")
            }.pickerStyle(.segmented).padding(.horizontal, 20).padding(.vertical, 10)
            Group {
                switch section {
                case "objects": objectsView
                case "appearance": appearanceView
                case "profiles": profilesView
                case "snapshot": SnapshotView(model: snapshots, profiles: studio.profiles)
                default: applicationsView
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            footer
        }
        .frame(minWidth: 860, minHeight: 600)
        .onAppear {
            if studio.rows.isEmpty { studio.scan() }
            if snapshots.report == nil { snapshots.refresh() }
        }
        .onReceive(snapshots.$report) { report in
            guard report != nil else { return }
            studio.library.reload()
            studio.profiles = studio.library.profiles
        }
        .onChange(of: studio.selectedObjectPath) { path in studio.selectObject(path: path) }
    }

    private var applicationsView: some View {
        HSplitView {
            sidebar.frame(minWidth: 325, idealWidth: 400)
            if let row = studio.chosen {
                detail(row).frame(minWidth: 400, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Выбери приложение").font(.title2.bold())
                    Text("Импортируй тему или назначь несколько вариантов значка для приложения.")
                        .foregroundStyle(.secondary)
                }.padding(30).frame(minWidth: 400, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
    }

    private var objectsView: some View {
        HSplitView {
            VStack(alignment: .leading, spacing: 10) {
                Button("Добавить файл, папку или диск") { studio.addObject() }
                    .buttonStyle(.borderedProminent).padding(.horizontal, 12).padding(.top, 12)
                List(selection: $studio.selectedObjectPath) {
                    ForEach(studio.objectTargets) { target in
                        HStack {
                            Image(systemName: symbol(for: target.kind))
                            VStack(alignment: .leading) {
                                Text(target.name).lineLimit(1)
                                Text(target.kind.title).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if !target.canSetIconDirectly { Image(systemName: "lock.fill").foregroundStyle(.secondary) }
                        }.tag(target.path)
                    }
                }.listStyle(.sidebar)
            }.frame(minWidth: 280, idealWidth: 340)
            objectDetail.frame(minWidth: 450, maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var objectDetail: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if let target = studio.selectedObject {
                    Text(target.name).font(.largeTitle.bold())
                    Text(target.path).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                    HStack(spacing: 18) {
                        preview("Сейчас", image: NSWorkspace.shared.icon(forFile: target.path))
                        preview("Новая", image: studio.selectedObjectImage.flatMap { NSImage(contentsOf: $0) })
                    }.onDrop(of: [UTType.fileURL], isTargeted: nil) { providers in
                        acceptImageDrop(providers) { studio.assignObjectIcon($0) }
                    }
                    let variants = studio.library.assets(for: target)
                    if !variants.isEmpty {
                        Text("Сохранённые варианты").font(.headline)
                        ForEach(variants) { asset in
                            Button(asset.filename) { studio.selectObjectAsset(asset) }
                        }
                    }
                    HStack {
                        Button("Добавить вариант PNG или ICNS") { studio.chooseObjectIcon() }
                        Button("Применить") { studio.applyObjectIcon() }
                            .buttonStyle(.borderedProminent)
                            .disabled(studio.selectedObjectImage == nil || !target.canSetIconDirectly)
                        if studio.store.hasBackup(for: target.url) {
                            Button("Восстановить") { studio.restoreObjectIcon() }
                        }
                    }
                    if !target.canSetIconDirectly {
                        Label("Прямая запись недоступна для этого системного объекта.", systemImage: "lock.fill")
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Text("Выбери файл, папку или диск").font(.title2.bold())
                    Text("Значки пользовательских файлов и папок записываются через Finder и могут быть восстановлены из резервной копии.")
                        .foregroundStyle(.secondary)
                }
            }.padding(24).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var appearanceView: some View {
        Form {
            Section("Внешний вид") {
                Picker("Режим интерфейса", selection: $studio.appearance.mode) {
                    Text("Не менять").tag(DesktopAppearanceMode.unchanged)
                    Text("Автоматически").tag(DesktopAppearanceMode.automatic)
                    Text("Светлый").tag(DesktopAppearanceMode.light)
                    Text("Тёмный").tag(DesktopAppearanceMode.dark)
                }
                Picker("Цвет акцента", selection: Binding(
                    get: { studio.appearance.accentColor ?? -2 },
                    set: { studio.appearance.accentColor = $0 == -2 ? nil : $0 }
                )) {
                    Text("Не менять").tag(-2)
                    Text("Многоцветный").tag(-1)
                    Text("Красный").tag(0)
                    Text("Оранжевый").tag(1)
                    Text("Жёлтый").tag(2)
                    Text("Зелёный").tag(3)
                    Text("Синий").tag(4)
                    Text("Фиолетовый").tag(5)
                    Text("Розовый").tag(6)
                }
                HStack {
                    Text("Обои рабочего стола")
                    Spacer()
                    Text(studio.appearance.wallpaperPath.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "Не выбраны")
                        .foregroundStyle(.secondary).lineLimit(1)
                    Button("Выбрать…") { chooseWallpaper() }
                    if studio.appearance.wallpaperPath != nil { Button("Очистить") { studio.appearance.wallpaperPath = nil } }
                }
                HStack {
                    Text("Системный звук предупреждения")
                    Spacer()
                    Text(studio.appearance.alertSoundName ?? "Не менять").foregroundStyle(.secondary)
                    Button("Выбрать…") { chooseAlertSound() }
                    if studio.appearance.alertSoundName != nil { Button("Очистить") { studio.appearance.alertSoundName = nil } }
                }
                Picker("Положение Dock", selection: $studio.appearance.dockPosition) {
                    ForEach(DockPosition.allCases) { position in Text(position.title).tag(position) }
                }
                Stepper("Размер Dock: \(studio.appearance.dockTileSize ?? 48)", value: Binding(
                    get: { studio.appearance.dockTileSize ?? 48 }, set: { studio.appearance.dockTileSize = $0 }
                ), in: 16...128)
                Toggle("Увеличивать значки при наведении", isOn: Binding(
                    get: { studio.appearance.dockMagnification ?? false }, set: { studio.appearance.dockMagnification = $0 }
                ))
                Stepper("Размер увеличения: \(studio.appearance.dockMagnificationSize ?? 64)", value: Binding(
                    get: { studio.appearance.dockMagnificationSize ?? 64 }, set: { studio.appearance.dockMagnificationSize = $0 }
                ), in: 16...128)
                Picker("Шрифт подписей Dock/Launchpad", selection: Binding(
                    get: { studio.appearance.dockLabelStyle ?? .unchanged },
                    set: { studio.appearance.dockLabelStyle = $0 == .unchanged ? nil : $0 }
                )) {
                    ForEach(DockLabelStyle.allCases) { style in Text(style.title).tag(style) }
                }
                Text("Преобразуются латинские буквы и цифры; кириллица и остальные символы сохраняются.")
                    .font(.caption).foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Text("Размер указателя")
                        Spacer()
                        Text(String(format: "%.1f", studio.appearance.pointerSize ?? 1.0))
                            .monospacedDigit().foregroundStyle(.secondary)
                    }
                    Slider(value: Binding(
                        get: { studio.appearance.pointerSize ?? 1.0 },
                        set: { studio.appearance.pointerSize = $0 }
                    ), in: 1.0...4.0, step: 0.1)
                }
                Text("Размер указателя задаётся в настройках Универсального доступа macOS.")
                    .font(.caption).foregroundStyle(.secondary)
                ColorPicker("Заливка курсора", selection: pointerColorBinding(fill: true), supportsOpacity: false)
                ColorPicker("Обводка курсора", selection: pointerColorBinding(fill: false), supportsOpacity: false)
                HStack {
                    Text(studio.appearance.pointerColorsEnabled == true ? "Пользовательские цвета" : "Цвета по умолчанию")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Сбросить цвета") {
                        studio.appearance.pointerColorsEnabled = false
                        studio.appearance.pointerFillColorHex = nil
                        studio.appearance.pointerOutlineColorHex = nil
                    }
                }
                Text("Цвет заливки и обводки применяется через настройки Универсального доступа Ventura.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Применение") {
                Text("Оформление можно сохранить в профиль. Настройки Dock сначала записываются, а его перезапуск доступен отдельной кнопкой.")
                    .foregroundStyle(.secondary)
                HStack {
                    Button("Сохранить настройки") { studio.applyAppearance() }.buttonStyle(.borderedProminent)
                    Button("Применить настройки Dock сейчас") { studio.applyDockNow() }
                    Button("Восстановить предыдущие") { studio.restoreAppearance() }
                }
            }
            Section("Расширенные элементы") {
                Label("Форма курсора и значки Корзины/системных интерфейсов пока не редактируются.", systemImage: "info.circle")
                    .foregroundStyle(.secondary)
            }
        }.padding(20)
    }

    private var profilesView: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                TextField("Название профиля", text: $studio.profileName).textFieldStyle(.roundedBorder)
                Button("Сохранить текущий профиль") { studio.saveProfile() }.buttonStyle(.borderedProminent)
            }
            Text("Профиль запоминает выбранные варианты значков и настройки оформления. Изменения системных ресурсов, которые не проходят проверку доступности, не применяются.")
                .foregroundStyle(.secondary)
            List {
                ForEach(studio.profiles) { profile in
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(profile.name).fontWeight(.medium)
                            Text("\(profile.iconsByTarget.count) значков · изменён \(profile.modifiedAt.formatted(date: .abbreviated, time: .shortened))")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if profile.iconsByTarget.keys.contains(where: {
                            InstalledApp(url: URL(fileURLWithPath: $0)).flatMap(NativeTarget.init(app:)) != nil
                        }) {
                            Button("Проверить системные") {
                                prepareSnapshot { try $0.plan(profile: profile.id.uuidString) }
                            }.disabled(snapshots.busy)
                        }
                        Button("Применить") { studio.applyProfile(profile) }
                        Button("Откатить") { studio.restoreProfile(profile) }
                        Button(role: .destructive) { studio.deleteProfile(profile) } label: { Image(systemName: "trash") }
                    }.padding(.vertical, 5)
                }
            }
        }.padding(20)
    }

    private var header: some View {
        HStack(spacing: 14) {
            Image(systemName: "square.grid.2x2.fill").font(.system(size: 23, weight: .semibold))
                .foregroundStyle(.indigo)
            VStack(alignment: .leading, spacing: 3) {
                Text("Stealcoat").font(.title2.bold())
                Text("Оформление macOS").foregroundStyle(.secondary)
            }
            Spacer()
            Button("Обновить список") { studio.scan() }
            Button("Импорт темы") { studio.importFolder() }
                .buttonStyle(.borderedProminent)
        }.padding(.horizontal, 24).padding(.vertical, 16)
    }

    private func chooseWallpaper() {
        let panel = NSOpenPanel()
        panel.title = "Выбрать обои"
        panel.allowedContentTypes = [.image]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        studio.appearance.wallpaperPath = url.path
    }

    private func chooseAlertSound() {
        let panel = NSOpenPanel()
        panel.title = "Выбрать системный звук"
        panel.allowedContentTypes = [.audio]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        studio.appearance.alertSoundName = url.deletingPathExtension().lastPathComponent
    }

    private func pointerColorBinding(fill: Bool) -> Binding<Color> {
        Binding {
            Color(hex: (fill ? studio.appearance.pointerFillColorHex : studio.appearance.pointerOutlineColorHex)
                ?? (fill ? "#000000" : "#FFFFFF"))
        } set: { color in
            guard let source = color.cgColor,
                  let converted = source.converted(to: CGColorSpace(name: CGColorSpace.sRGB)!,
                                                   intent: .relativeColorimetric, options: nil),
                  let components = converted.components, components.count >= 3 else { return }
            let hex = String(format: "#%02X%02X%02X",
                             Int((min(1, max(0, components[0])) * 255).rounded()),
                             Int((min(1, max(0, components[1])) * 255).rounded()),
                             Int((min(1, max(0, components[2])) * 255).rounded()))
            if fill { studio.appearance.pointerFillColorHex = hex }
            else { studio.appearance.pointerOutlineColorHex = hex }
            studio.appearance.pointerColorsEnabled = true
        }
    }

    private func acceptImageDrop(_ providers: [NSItemProvider], action: @escaping (URL) -> Void) -> Bool {
        guard let provider = providers.first else { return false }
        provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
            let url: URL?
            if let value = item as? URL { url = value }
            else if let data = item as? Data { url = URL(dataRepresentation: data, relativeTo: nil) }
            else { url = nil }
            guard let url else { return }
            DispatchQueue.main.async { action(url) }
        }
        return true
    }

    private func symbol(for kind: CustomizationTargetKind) -> String {
        switch kind {
        case .application: return "app"
        case .folder: return "folder"
        case .volume: return "externaldrive"
        case .file: return "doc"
        case .system: return "lock"
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            TextField("Поиск по названию или ID", text: $studio.query)
                .textFieldStyle(.roundedBorder).padding(.horizontal, 10).padding(.top, 10)
            Picker("Фильтр", selection: $studio.listFilter) {
                Text("Все").tag("Все")
                Text("С назначенной иконкой").tag("С назначенной иконкой")
                Text("Изменяемые").tag("Изменяемые")
                Text("Системные").tag("Системные")
            }.pickerStyle(.menu).padding(.horizontal, 10).padding(.top, 8)
            Toggle("Только приложения с иконками", isOn: $studio.assignedOnly)
                .padding(.horizontal, 11).padding(.vertical, 9)
            List(selection: $studio.selection) {
                ForEach(studio.visibleRows) { row in
                    HStack(alignment: .center, spacing: 8) {
                        Toggle("", isOn: Binding(get: { row.enabled }, set: { studio.toggle(row.id, value: $0) }))
                            .labelsHidden()
                            .disabled(row.image == nil && !studio.store.hasBackup(for: row.app)
                                      && !studio.systemApps.hasOverride(for: row.app))
                            .accessibilityLabel("Выбрать \(row.app.name)")
                        VStack(alignment: .leading, spacing: 3) {
                            Text(row.app.name).fontWeight(.medium).lineLimit(1)
                            Text(row.requiresChoice ? "Выбери вариант" : NativeIconMethod.method(for: row.app).title)
                                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer()
                        if row.image != nil {
                            Image(systemName: "photo").foregroundStyle(.secondary)
                                .accessibilityLabel("Иконка выбрана")
                        }
                    }.padding(.vertical, 3).tag(row.id)
                }
            }.listStyle(.sidebar)
        }
    }

    private func detail(_ row: Assignment) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(row.app.name).font(.largeTitle.bold())
                    Text(NativeIconMethod.method(for: row.app).title).foregroundStyle(.secondary)
                    Text(row.app.bundleID).font(.caption.monospaced()).foregroundStyle(.secondary)
                }
                HStack(alignment: .top, spacing: 14) {
                    let currentPath = studio.systemApps.hasOverride(for: row.app)
                        ? studio.systemApps.mirrorURL(for: row.app).path : row.app.url.path
                    let current = NSWorkspace.shared.icon(forFile: currentPath)
                    let record = snapshots.report?.icons.first { $0.id == row.app.id }
                    let native = record?.state == .applied
                        ? record?.assetID.flatMap { studio.library.asset(id: $0) }?.url : nil
                    preview("Сейчас", image: native.flatMap { AppIconImageRenderer.image(at: $0) } ?? current)
                    preview("Новая", image: row.image.flatMap { AppIconImageRenderer.image(at: $0) })
                }.onDrop(of: [UTType.fileURL], isTargeted: nil) { providers in
                    acceptImageDrop(providers) { studio.assign($0, to: row) }
                }
                if let target = CustomizationTarget(url: row.app.resolvedURL) {
                    let variants = studio.library.assets(for: target)
                    if !variants.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Библиотека вариантов").font(.headline)
                            ForEach(variants) { asset in
                                Button {
                                    studio.selectAsset(asset, for: row)
                                } label: {
                                    HStack(spacing: 10) {
                                        if let image = NSImage(contentsOf: asset.url) {
                                            Image(nsImage: image).resizable().scaledToFit().frame(width: 30, height: 30)
                                        }
                                        Text(asset.filename)
                                        Spacer()
                                        if studio.selectedAssetByTarget[target.path] == asset.id { Image(systemName: "checkmark.circle.fill") }
                                    }
                                }.buttonStyle(.plain)
                            }
                        }
                    }
                }
                if row.requiresChoice {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Нужно подтвердить совпадение").font(.headline)
                        ForEach(row.candidates, id: \.self) { image in
                            Button(image.lastPathComponent) { studio.assign(image, to: row) }
                                .help(image.path)
                        }
                    }
                }
                HStack {
                    Button("Выбрать PNG или ICNS") { studio.chooseImage(for: row) }
                    if studio.store.hasBackup(for: row.app) {
                        Button("Восстановить") { studio.restore([row]) }
                    }
                }
                if let target = NativeTarget(app: row.app) {
                    let installed = snapshots.report?.icons.first { $0.id == target.id }
                    VStack(alignment: .leading, spacing: 8) {
                        if target.isFinder {
                            Text("Плитка Finder в Dock").font(.headline)
                            HStack(spacing: 14) {
                                preview("Сейчас", image: NSImage(contentsOf: NativeTarget.finderDockImage))
                                preview("Новая", image: row.image.flatMap { AppIconImageRenderer.image(at: $0) })
                            }
                        }
                        Text(target.isFinder
                             ? "Снимок включает оригинальную иконку Finder и его плитку в Dock. Требуется перезагрузка."
                             : "Смена значка оригинального приложения требует перезагрузки.")
                            .foregroundStyle(.secondary)
                        HStack {
                            Button("Проверить изменения") {
                                if let image = row.image { prepareSnapshot { try $0.plan(images: [target: image]) } }
                            }.disabled(row.image == nil || snapshots.busy)
                            if installed?.canRestore == true {
                                Button("Восстановить исходную иконку") {
                                    prepareSnapshot { try $0.planRestore(paths: [target.id]) }
                                }.disabled(snapshots.busy)
                            }
                        }
                    }
                }
                if NativeIconMethod.method(for: row.app) == .mirror || studio.systemApps.hasOverride(for: row.app) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Значок в Dock и Launchpad меняется через пользовательскую копию, запускающую исходный системный бинарник. Пакет в /System не переписывается.")
                            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        if studio.systemApps.hasOrphanedMirror(for: row.app) {
                            Label("Найдена незавершённая пользовательская копия. Проверь состояние Dock/Launchpad перед новым применением.",
                                  systemImage: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                        }
                        HStack {
                            if NativeIconMethod.method(for: row.app) == .mirror {
                                Button("Применить серую копию") {
                                    studio.applySystemIcons([row])
                                }.disabled(row.image == nil || studio.busy)
                            }
                            if studio.systemApps.hasOverride(for: row.app) {
                                Button("Откатить") { studio.restoreSystemIcons([row]) }
                            }
                        }
                    }
                }
                if let result = studio.results[row.id] {
                    Text(result).font(.callout).textSelection(.enabled)
                }
                Text(row.app.url.path).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }.padding(24).frame(maxWidth: .infinity, alignment: .topLeading)
        }
    }

    private func prepareSnapshot(_ work: @escaping (NativeSnapshotStore) throws -> NativeOperation) {
        section = "snapshot"
        snapshots.prepare(work)
    }

    private func preview(_ title: String, image: NSImage?) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.subheadline.weight(.medium)).foregroundStyle(.white)
            HStack(alignment: .center, spacing: 12) {
                if let image {
                    Image(nsImage: image).resizable().scaledToFit().frame(width: 66, height: 66)
                    Image(nsImage: image).resizable().scaledToFit().frame(width: 24, height: 24)
                } else {
                    Image(systemName: "photo").foregroundStyle(.gray).frame(width: 66, height: 66)
                    Color.clear.frame(width: 24, height: 24)
                }
            }.accessibilityLabel(title)
        }.padding(14).frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 14).fill(Color(red: 0.105, green: 0.113, blue: 0.135)))
    }

    private var footer: some View {
        HStack(spacing: 15) {
            VStack(alignment: .leading, spacing: 3) {
                Text(studio.status).lineLimit(2)
            }.font(.callout)
            Spacer()
            if section == "apps" && !studio.systemShortcuts.isEmpty {
                Button("Серые копии (\(studio.systemShortcuts.count))") {
                    studio.applySystemIcons(studio.systemShortcuts)
                }.disabled(studio.busy)
            }
            if section == "apps" && studio.systemIconsNeedRefresh {
                Button("Обновить Dock/Launchpad") { studio.refreshSystemIcons() }
                    .disabled(studio.busy)
            }
            if section == "apps" {
                let staged = Dictionary(uniqueKeysWithValues: studio.rows.compactMap { row -> (NativeTarget, URL)? in
                    guard row.enabled, let target = NativeTarget(app: row.app), let image = row.image else { return nil }
                    return (target, image)
                })
                if !staged.isEmpty {
                    Button("Системный снимок (\(staged.count))") {
                        prepareSnapshot { try $0.plan(images: staged) }
                    }.disabled(snapshots.busy)
                }
                Button("Откатить выбранные") { studio.restoreSelected() }
                    .disabled((studio.restorable.isEmpty && studio.restorableSystem.isEmpty) || studio.busy)
                Button("Применить (\(studio.ready.count))") { studio.apply() }
                    .buttonStyle(.borderedProminent)
                    .disabled(studio.ready.isEmpty || studio.busy)
            }
        }.padding(.horizontal, 20).padding(.vertical, 13)
    }
}

private extension CustomizationTargetKind {
    var title: String {
        switch self {
        case .application: return "Приложение"
        case .file: return "Файл"
        case .folder: return "Папка"
        case .volume: return "Диск"
        case .system: return "Защищённый системный объект"
        }
    }
}

private extension Color {
    init(hex: String) {
        let value = hex.hasPrefix("#") ? String(hex.dropFirst()) : hex
        let raw = UInt32(value, radix: 16) ?? 0
        self.init(red: Double((raw >> 16) & 0xff) / 255,
                  green: Double((raw >> 8) & 0xff) / 255,
                  blue: Double(raw & 0xff) / 255)
    }
}
