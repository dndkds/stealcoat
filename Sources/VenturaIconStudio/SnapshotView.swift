import AppKit
import IconCore
import SwiftUI

@MainActor
final class SnapshotScreenModel: ObservableObject {
    @Published var report: NativeSnapshotStatus?
    @Published var plan: NativeOperation?
    @Published var message: String?
    @Published var busy = false

    func refresh(verify: Bool = false) {
        run { store in
            (verify ? try store.verify() : try store.status(), nil)
        }
    }

    func prepare(_ work: @escaping (NativeSnapshotStore) throws -> NativeOperation) {
        run { store in
            let plan = try work(store)
            return (try store.status(), plan)
        }
    }

    func stage() {
        guard let id = plan?.id else { return }
        prepare { try $0.stage(id, helperURL: NativeSnapshotStore.helperURL()) }
    }

    private func run(_ work: @escaping (NativeSnapshotStore) throws -> (NativeSnapshotStatus, NativeOperation?)) {
        guard !busy else { return }
        busy = true
        message = nil
        Task {
            defer { busy = false }
            do {
                let (status, freshPlan) = try await Task.detached(priority: .userInitiated) {
                    try work(NativeSnapshotStore())
                }.value
                report = status
                plan = freshPlan ?? plan.flatMap { old in status.operations.first { $0.id == old.id } }
                    ?? status.operations.first(where: { $0.state == .staged || $0.state == .prepared })
                message = freshPlan?.detail
            } catch {
                message = error.localizedDescription
            }
        }
    }
}

struct SnapshotView: View {
    @ObservedObject var model: SnapshotScreenModel
    let profiles: [CustomizationProfile]
    @State private var selectedProfile: UUID?
    @State private var confirmStage = false
    @State private var restartHelp = false
    @State private var restoring: Set<String> = []
    @State private var rollback: UUID?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                HStack {
                    Text("Системный снимок").font(.largeTitle.bold())
                    Spacer()
                    if model.busy { ProgressView().controlSize(.small) }
                    Button("Проверить тему") { model.refresh() }.disabled(model.busy)
                    Button("Проверить результат") { model.refresh(verify: true) }.disabled(model.busy)
                }
                if let message = model.message {
                    Label(message, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange).textSelection(.enabled)
                }
                if let report = model.report {
                    bootPanel(report)
                    planningPanel(report)
                    if let plan = model.plan { review(plan, report: report) }
                    diagnostics(report)
                    if !report.operations.isEmpty { history(report.operations) }
                }
            }.padding(24).frame(maxWidth: 1050, alignment: .leading)
        }
        .onAppear { model.refresh() }
        .alert("Подтвердить изменение системного тома", isPresented: $confirmStage) {
            Button("Продолжить") { model.stage() }
            Button("Отмена", role: .cancel) {}
        } message: {
            Text(model.plan?.rollbackSnapshot == nil
                 ? "Будет создан один снимок для утверждённого списка. macOS запросит пароль администратора."
                 : "Будет выбран снимок всего системного тома. macOS запросит пароль администратора.")
        }
        .alert("Снимок подготовлен", isPresented: $restartHelp) {
            Button("Понятно") {}
        } message: {
            Text("Сохраните работу и выберите «Перезагрузить…» в меню Apple. После входа откройте Stealcoat и нажмите «Проверить результат».")
        }
    }

    private func bootPanel(_ report: NativeSnapshotStatus) -> some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 7) {
                LabeledContent("macOS", value: "\(report.boot.version) (\(report.boot.build))")
                LabeledContent("Загружен", value: report.boot.active.uuidString)
                LabeledContent("Следующая загрузка", value: report.boot.next?.uuidString ?? "Снимок не определён")
                LabeledContent("Штатный снимок", value: report.boot.stock?.uuidString ?? "Снимок не найден")
                if !report.boot.supported {
                    Text("Запись доступна на Intel с macOS Ventura 13.7.8 (22H730).")
                        .foregroundStyle(.orange)
                } else if !report.boot.canStage {
                    Text("Для записи проверьте SIP, Authenticated Root и выбранный снимок.")
                        .foregroundStyle(.orange)
                }
            }.font(.callout.monospaced()).textSelection(.enabled).padding(6)
        }.frame(maxWidth: .infinity)
    }

    private func planningPanel(_ report: NativeSnapshotStatus) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Picker("Профиль", selection: $selectedProfile) {
                    Text("Выбрать").tag(nil as UUID?)
                    ForEach(profiles) { profile in Text(profile.name).tag(Optional(profile.id)) }
                }.frame(maxWidth: 400)
                Button("Проверить изменения") {
                    if let selectedProfile { model.prepare { try $0.plan(profile: selectedProfile.uuidString) } }
                }.disabled(selectedProfile == nil || model.busy)
                Spacer()
            }
            HStack {
                Picker("Вернуться к снимку", selection: $rollback) {
                    Text("Выбрать").tag(nil as UUID?)
                    ForEach(rollbackChoices(report), id: \.self) { id in
                        Text(id == report.boot.stock ? "Штатный · \(id.uuidString)" : id.uuidString).tag(Optional(id))
                    }
                }.frame(maxWidth: 565)
                Button("Проверить откат") {
                    if let rollback { model.prepare { try $0.planRollback(to: rollback) } }
                }.disabled(rollback == nil || model.busy)
            }
        }
    }

    private func review(_ plan: NativeOperation, report: NativeSnapshotStatus) -> some View {
        GroupBox("План \(plan.id.uuidString)") {
            VStack(alignment: .leading, spacing: 8) {
                if let rollback = plan.rollbackSnapshot {
                    Text("После перезагрузки будет восстановлено состояние всего системного тома из \(rollback.uuidString).")
                } else {
                    Text("\(plan.changes.filter { !$0.unchanged }.count) к изменению · \(plan.changes.filter(\.unchanged).count) уже совпадают")
                    ForEach(plan.changes) { change in
                        HStack(alignment: .firstTextBaseline) {
                            Text(change.target.name)
                            if change.target.isFinder { Text("и плитка Finder в Dock").foregroundStyle(.secondary) }
                            Spacer()
                            Text(change.unchanged ? "Совпадает" : change.restoring ? "Восстановить" : "Заменить")
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                Text(label(plan.state)).font(.headline)
                if let uuid = plan.snapshot { Text(uuid.uuidString).font(.caption.monospaced()) }
                if let detail = plan.detail { Text(detail).foregroundStyle(.secondary) }
                HStack {
                    if [.prepared, .denied, .failed].contains(plan.state) {
                        Button(plan.rollbackSnapshot == nil ? "Создать снимок" : "Выбрать снимок для отката") {
                            confirmStage = true
                        }.buttonStyle(.borderedProminent)
                            .disabled(model.busy || !report.boot.canStage)
                    }
                    if plan.requiresRestart {
                        Button("Перезагрузиться…") { restartHelp = true }.buttonStyle(.borderedProminent)
                        Button("Проверить результат") { model.refresh(verify: true) }.disabled(model.busy)
                    }
                }
            }.padding(6).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func diagnostics(_ report: NativeSnapshotStatus) -> some View {
        GroupBox("Проверка темы") {
            VStack(alignment: .leading, spacing: 10) {
                let applied = report.icons.filter { $0.state == .applied }.count
                let resets = report.icons.filter { $0.state == .reset }.count
                let problems = report.icons.filter { $0.state == .conflict || $0.state == .unavailable }.count
                Text("Применено \(applied) · сброшено \(resets) · требуют проверки \(problems)")
                ForEach(report.adoptionSkipped + report.presentationIssues, id: \.self) {
                    Text($0).font(.caption).foregroundStyle(.orange)
                }
                HStack {
                    Button("Подготовить повторное применение") {
                        model.prepare { try $0.planRepair() }
                    }.disabled(resets == 0 || model.busy)
                    Button("Восстановить выбранные иконки") {
                        let paths = report.icons.filter { $0.canRestore && restoring.contains($0.id) }.map(\.id)
                        model.prepare { try $0.planRestore(paths: paths) }
                    }.disabled(restoring.isEmpty || model.busy)
                }
                ForEach(report.icons) { item in
                    HStack {
                        Toggle(item.target.name, isOn: Binding(
                            get: { restoring.contains(item.id) && item.canRestore },
                            set: { if $0 { restoring.insert(item.id) } else { restoring.remove(item.id) } }
                        )).disabled(!item.canRestore || model.busy)
                        Spacer()
                        Text(iconLabel(item.state)).foregroundStyle(.secondary)
                    }
                }
            }.padding(6).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func history(_ operations: [NativeOperation]) -> some View {
        GroupBox("Журнал") {
            ForEach(operations) { operation in
                Button {
                    model.plan = operation
                } label: {
                    HStack {
                        Text(operation.profile ?? operation.changes.first?.target.name ?? "Откат тома")
                        Text(operation.createdAt.formatted(date: .abbreviated, time: .shortened))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(label(operation.state))
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.buttonStyle(.plain)
            }
        }
    }

    private func rollbackChoices(_ report: NativeSnapshotStatus) -> [UUID] {
        let known = Set(report.operations.map(\.base) + report.operations.compactMap(\.snapshot) + [report.boot.stock, report.boot.previous].compactMap { $0 })
        return report.boot.snapshots.map(\.uuid).filter {
            known.contains($0) && ($0 != report.boot.active || report.boot.next != $0)
        }
    }

    private func label(_ state: NativeOperation.State) -> String {
        switch state {
        case .prepared: return "Проверено"
        case .authorizing: return "Ожидает авторизации"
        case .denied: return "Авторизация отменена"
        case .interrupted: return "Операция прервана"
        case .staged: return "Ожидает перезагрузки"
        case .applied: return "Применено"
        case .conflict: return "Расхождение при проверке"
        case .noChanges: return "Изменений нет"
        case .failed: return "Ошибка подготовки"
        }
    }

    private func iconLabel(_ state: NativeIconStatus.State) -> String {
        switch state {
        case .applied: return "Применено"
        case .original: return "Восстановлено"
        case .reset: return "Сброшено"
        case .conflict: return "Изменено извне"
        case .unavailable: return "Требуется проверка системы"
        }
    }
}
