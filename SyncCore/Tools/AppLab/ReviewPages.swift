#if REVIEW_PANEL
import SwiftUI

@MainActor
struct ReviewPages: View {
    @ObservedObject var model: ReviewModel

    var body: some View {
        switch model.page {
        case .summary: summary
        case .restore: restore
        case .progress: progress
        case .failure: failure
        case .result: result
        default: EmptyView()
        }
    }

    private func page<Rows: View, Actions: View>(_ title: String, @ViewBuilder rows: () -> Rows,
                                                @ViewBuilder actions: () -> Actions) -> some View {
        VStack(spacing: 0) {
            Text(title).font(.title2.bold()).accessibilityAddTraits(.isHeader)
                .frame(maxWidth: .infinity, alignment: .leading).padding()
            List { rows() }
            #if os(macOS)
            .listStyle(.inset)
            #else
            .listStyle(.insetGrouped)
            #endif
            Divider()
            HStack(spacing: 12) { actions() }.padding().background(.bar)
        }
    }

    private func item(_ line: RLine) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(line.title).font(.headline).foregroundStyle(line.deleting ? Color.red : Color.primary)
            Text(line.action).font(.callout).foregroundStyle(line.deleting ? Color.red : Color.primary)
        }
        .fixedSize(horizontal: false, vertical: true).padding(.vertical, 4)
    }

    private func check(_ line: RLine, in selection: Binding<Set<String>>, approval: Bool = false) -> some View {
        let selected = selection.wrappedValue.contains(line.id)
        return Button {
            if selected { selection.wrappedValue.remove(line.id) }
            else { selection.wrappedValue.insert(line.id) }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: selected ? "checkmark.square.fill" : "square")
                    .font(.title2).foregroundStyle(approval ? Color.red : Color.accentColor)
                VStack(alignment: .leading) {
                    item(line)
                    if approval { Text("我确认删除此项").font(.subheadline.bold()).foregroundStyle(.red) }
                }
                Spacer(minLength: 0)
            }
            .frame(minHeight: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier((approval ? "approve." : "restore.") + line.title)
        .accessibilityValue(selected ? "已勾选" : "未勾选")
    }

    private enum Operation: String, CaseIterable {
        case replace = "替换", recover = "恢复", delete = "删除", add = "自动新增"
    }

    private var groupedLines: [Operation: [RLine]] {
        let rows = Dictionary(uniqueKeysWithValues: model.rows.map { ($0.id, $0) })
        return Dictionary(grouping: model.lines) { line -> Operation in
            if line.deleting { return .delete }
            if line.id.contains("|") { return .recover }
            guard let row = rows[line.id] else { return .replace }
            if row.automatic != nil { return .add }
            return row.local?.deleted == true || row.cloud?.deleted == true ? .recover : .replace
        }
    }

    @ViewBuilder private var skippedSection: some View {
        let skipped = model.skipped
        if !skipped.isEmpty {
            Section("暂不处理 · \(skipped.count) 项（未纳入计划）") {
                ForEach(skipped) { row in
                    Text("\(row.title) · \(row.category)").foregroundStyle(.secondary)
                }
            }
        }
    }

    private var summary: some View {
        let restoring = model.original != nil || model.lines.contains { $0.id.contains("|") }
        let groups = groupedLines
        let deletions = model.deletes.count
        let count = model.lines.count
        return page(restoring ? "确认还原" : "本次执行清单") {
            Section {
                if !restoring {
                    Text("\(model.category) · 暂不处理 \(model.skipped.count) 项 · 筛选外 \(model.rows.count - model.visible.count) 项")
                }
                Text("共 \(count) 项，其中删除 \(deletions) 项").font(.headline)
                Label("执行前会先备份并核验两边的资料。", systemImage: "checkmark.shield")
                    .font(.callout).foregroundStyle(.secondary)
            }
            ForEach(Operation.allCases, id: \.self) { operation in
                if let lines = groups[operation] {
                    Section("\(operation.rawValue) · \(lines.count) 项") {
                        if operation == .delete {
                            Text("请逐项确认删除 · \(model.approved.count)/\(deletions)").font(.headline)
                            ForEach(lines) { check($0, in: $model.approved, approval: true) }
                        } else {
                            ForEach(lines) { item($0) }
                        }
                    }
                }
            }
            if !restoring { skippedSection }
        } actions: {
            Button("返回") { model.back() }
                .foregroundStyle(.primary).accessibilityIdentifier("back")
            Button("取消", role: .cancel) {
                if restoring { model.close() } else { model.cancelPreview() }
            }.foregroundStyle(.primary).accessibilityIdentifier("cancel")
            Spacer()
            Button(deletions > 0 ? (restoring ? "还原并删除":"合并并删除")+" \(deletions) 项" : "确认执行（\(count)）", role: deletions > 0 ? .destructive : nil) { model.execute() }
                .buttonStyle(.borderedProminent).tint(deletions > 0 ? Color.red : Color.accentColor)
                .disabled(!model.allowed).accessibilityIdentifier("execute")
        }
    }

    private var restore: some View {
        page("还原预览") {
            if model.lines.isEmpty {
                Label("没有需要还原的项目", systemImage: "checkmark.circle")
            } else {
                Section("选择要还原的项目，未选中的资料保持不变。") {
                    ForEach(model.lines) { check($0, in: $model.restoring) }
                }
            }
        } actions: {
            Button("取消还原", role: .cancel) { model.close() }
                .foregroundStyle(.primary).accessibilityIdentifier("cancel")
            Spacer()
            Button("查看还原清单（\(model.restoring.count)）") { model.restoreSummary() }
                .buttonStyle(.borderedProminent).disabled(model.restoring.isEmpty).accessibilityIdentifier("restoreNext")
        }
    }

    private var progress: some View {
        let count = model.done.count + model.left.count
        return page(model.stopping ? "正在停止" : "正在执行") {
            Section("完整副本") {
                ForEach([thisDevice, "模拟云端"], id: \.self) { side in
                    Label { Text("\(side) · 已核验，可还原").foregroundStyle(.primary) } icon: {
                        Image(systemName: "checkmark.shield.fill").foregroundStyle(.green)
                    }
                }
            }
            ProgressView(value: Double(model.done.count), total: Double(max(1, count))) {
                Text("已完成 \(model.done.count) / \(count) 项").monospacedDigit()
            }.padding(.vertical)
            if let next=model.lines.first(where:{$0.id == model.left.first}) { Section("下一项"){item(next)} }
            Text("停止后，已完成的更改会保留。其余项目不会继续执行。")
                .font(.callout).foregroundStyle(.secondary)
        } actions: {
            Spacer()
            Button(model.original == nil ? "停止合并":"停止还原", role: .destructive) { model.stopping = true }
                .buttonStyle(.bordered).disabled(model.stopping).accessibilityIdentifier("stop")
        }
    }

    @ViewBuilder private var restoreAction: some View {
        #if REVIEW_LIVE
        if model.canResumeRestore {
            Button("重新确认还原") { model.resumeRestore() }
                .foregroundStyle(.primary).accessibilityIdentifier("resumeRestore")
        } else {
            restorePreviewButton
        }
        #else
        restorePreviewButton
        #endif
    }

    private var restorePreviewButton: some View {
        Button("还原预览") { model.restorePreview() }
            .foregroundStyle(.primary).disabled(model.done.isEmpty)
            .accessibilityIdentifier("restorePreview")
    }

    private var result: some View {
        let lines = Dictionary(uniqueKeysWithValues: model.lines.map { ($0.id, $0) })
        return page(model.left.isEmpty ? "执行结果":"核对上次操作") {
            Section {
                Label { Text("已完成 \(model.done.count)").foregroundStyle(.primary) } icon: {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                }.font(.headline)
                ForEach(model.done, id: \.self) { id in
                    if let line = lines[id] { item(line) } else { Text(id) }
                }
            }
            Label("结果待核实 0", systemImage: "checkmark.seal").foregroundStyle(.secondary)
            Section {
                Label("尚未执行 \(model.left.count)", systemImage: "clock").font(.headline)
                ForEach(model.left, id: \.self) { id in
                    if let line = lines[id] { item(line) } else { Text(id) }
                }
            }
            if !model.lines.contains(where: { $0.id.contains("|") }) { skippedSection }
        } actions: {
            Button("关闭") { model.close() }
                .foregroundStyle(.primary).accessibilityIdentifier("close")
            Spacer()
            restoreAction
            Button("重新比较") { model.reviewAgain() }.buttonStyle(.borderedProminent)
                .accessibilityIdentifier("again")
        }
    }

    private var failure: some View {
        page(model.uncertain ? "结果待核实" : "操作已停止") {
            Label { Text(model.notice).foregroundStyle(.primary) } icon: {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            }
            if model.uncertain { Text("重新核实只会检查操作记录，不会重复执行。") }
        } actions: {
            Button("关闭") { model.close() }
                .foregroundStyle(.primary).accessibilityIdentifier("close")
            Spacer()
            if model.uncertain {
                Button("重新核实") {
                    do { try model.reconcile() } catch { model.fail(error) }
                }.buttonStyle(.borderedProminent).accessibilityIdentifier("reconcile")
            }
        }
    }
}
#endif
