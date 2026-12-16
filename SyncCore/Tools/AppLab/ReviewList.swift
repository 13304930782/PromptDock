#if REVIEW_PANEL
import SwiftUI

private extension RKind {
    var presentation: (name: String, symbol: String, tint: Color) {
        switch self {
        case .addition: ("可自动新增", "plus.circle.fill", .green)
        case .overwrite: ("一边有修改", "arrow.triangle.2.circlepath", .blue)
        case .conflict: ("两边都已修改", "exclamationmark.triangle.fill", .orange)
        case .deletion: ("涉及删除", "trash.fill", .red)
        case .unknown: ("需要核对", "questionmark.circle.fill", .secondary)
        case .unchanged: ("无变化", "equal.circle", .secondary)
        }
    }
}

private extension RDiff {
    var selectableForReview: Bool { automatic == nil && !choices.isEmpty }
}

@MainActor
struct ReviewList: View {
    @ObservedObject var model: ReviewModel
    @State private var showDirections=false

    var body: some View {
        #if os(macOS)
        HSplitView {
            VStack(alignment: .leading, spacing: 0) {
                Text("仅预览，尚未更改资料。").foregroundStyle(.secondary).padding([.top, .horizontal])
                overview
            }
            .frame(minWidth: 340, idealWidth: 390, maxWidth: 390)
            detail(model.focus).frame(minWidth: 480, maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(idealWidth: 1080, idealHeight: 740)
        .navigationTitle("差异预览")
        #else
        NavigationStack {
            overview
                .navigationTitle("差异预览")
                .navigationBarTitleDisplayMode(.inline)
                .navigationDestination(item: $model.focus) { id in
                    detail(id).navigationTitle("对比版本").navigationBarTitleDisplayMode(.inline)
                }
        }
        #endif
    }

    private var overview: some View {
        let rows = model.displayRows
        let groups = Dictionary(grouping: rows, by: \.kind)
        let eligible = rows.filter(\.selectableForReview)
        let selected = model.checkedVisible
        return VStack(spacing: 0) {
            HStack {
                Picker("分类", selection: $model.category) {
                    Text("全部分类").tag("全部分类")
                    ForEach(model.categories.filter { $0 != "全部分类" }, id: \.self) { Text($0).tag($0) }
                }
                .pickerStyle(.menu).accessibilityIdentifier("category")
                .labelsHidden()
                Spacer()
                Menu("批量选择") {
                    if !selected.isEmpty {Button("清除勾选"){model.checked=[]}}
                    ForEach(eligible.filter { row in eligible.first(where:{model.compatible($0,row)})?.id == row.id }) { row in
                        let members=eligible.filter{model.compatible(row,$0)}
                        Button(row.kind.presentation.name+" · \(members.count) 项 · "+row.title+"等"){model.checked=Set(members.map(\.id))}
                    }
                }.fixedSize()
                .disabled(eligible.isEmpty)
            }
            .padding(.horizontal).padding(.vertical, 10)
            Divider()
            List {
                ForEach(model.sectionOrder, id: \.self) { kind in
                    if let items = groups[kind] {
                        Section {
                            ForEach(items) { row in
                                entry(row)
                                #if os(macOS)
                                    .background(RoundedRectangle(cornerRadius: 7).fill(model.focus == row.id ? Color.accentColor.opacity(0.16) : Color.clear))
                                    .accessibilityAddTraits(model.focus == row.id ? .isSelected : [])
                                #endif
                            }
                        } header: {
                            kindLabel(kind, count: items.count)
                        }
                    }
                }
            }
            #if os(macOS)
            .listStyle(.inset).id(model.category)
            #else
            .listStyle(.insetGrouped)
            #endif
            .overlay {
                if rows.isEmpty { ContentUnavailableView("此分类没有差异", systemImage: "checkmark.circle") }
            }
            Divider()
            VStack(spacing: 12) {
                if !selected.isEmpty {
                    HStack {
                        Text("已勾选 \(selected.count) 项").foregroundStyle(.secondary)
                        Spacer()
                        if model.common.isEmpty {
                            Text("请逐项选择方向").font(.callout)
                        } else {
                            #if REVIEW_LIVE
                            Button("批量选择方向"){showDirections=true}.accessibilityIdentifier("directions")
                            #else
                            Menu("批量选择方向") {
                                ForEach(model.common, id: \.self) { choice in
                                    Button(batchLabel(choice)) {
                                        model.choose(choice, ids: model.checkedVisible.map(\.id))
                                    }
                                }
                            }
                            .fixedSize()
                            #endif
                        }
                    }
                    ScrollView {Text(selected.map(\.title).joined(separator:"、")).font(.caption)}.frame(maxHeight:44)
                    Divider()
                }
                if model.vault?.completed.isEmpty == false {Button("核对上次操作与副本"){model.previous()}}
                HStack {
                    Button("取消预览") { model.cancelPreview() }.accessibilityIdentifier("cancelPreview")
                    Spacer()
                    Button("查看执行清单（\(model.count)）") { model.summary() }
                        .buttonStyle(.borderedProminent)
                        .disabled(model.count == 0).accessibilityIdentifier("summary")
                }
            }
            .padding()
        }
        .sheet(isPresented:$showDirections) {
            VStack(alignment:.leading,spacing:16){
                Text("批量选择 · \(model.checkedVisible.count) 项").font(.title2.bold())
                ScrollView {VStack(alignment:.leading){ForEach(model.checkedVisible){r in Text(r.title+" · "+r.category).padding(5)}}}
                ForEach(model.common,id:\.self){c in Button(batchLabel(c)) {model.choose(c,ids:model.checkedVisible.map(\.id));showDirections=false}.accessibilityIdentifier(c.rawValue).buttonStyle(.bordered)}
                Button("取消"){showDirections=false}
            }.padding(22).frame(minWidth:300,minHeight:310)
        }
    }

    private func kindLabel(_ kind: RKind, count: Int? = nil) -> some View {
        let style = kind.presentation
        return HStack(spacing: 6) {
            Image(systemName: style.symbol).foregroundStyle(style.tint)
            Text(style.name)
            if let count { Text("\(count)").monospacedDigit().foregroundStyle(.secondary) }
        }
        .font(.subheadline.weight(.semibold))
    }

    private func entry(_ row: RDiff) -> some View {
        HStack(spacing: 6) {
            if row.selectableForReview {
                checkbox(row)
            } else {
                Image(systemName: row.automatic != nil ? "sparkles" : "minus.circle")
                    .foregroundStyle(.secondary).frame(width: checkWidth).accessibilityHidden(true)
            }
            Button {
                model.focus = row.id
            } label: {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(row.title).font(.headline).lineLimit(2)
                        Text(row.category).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        status(row).font(.callout).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 2)
                    Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.tertiary)
                }
                .padding(.vertical, 5).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    private var checkWidth: CGFloat {
        #if os(macOS)
        26
        #else
        44
        #endif
    }

    private func checkbox(_ row: RDiff, showTitle: Bool = false) -> some View {
        let checked = model.checked.contains(row.id)
        return Button {
            model.toggle(row.id)
        } label: {
            HStack(spacing: 2) {
                Image(systemName: checked ? "checkmark.square.fill" : "square")
                    .font(.title3).foregroundStyle(checked ? Color.accentColor : Color.secondary)
                    .frame(width: checkWidth, height: checkWidth)
                if showTitle { Text("勾选此项").font(.headline) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier((showTitle ? "detail.check." : "check.")+row.title)
        .accessibilityLabel("勾选：\(row.title)")
        .accessibilityValue(checked ? "已勾选" : "未勾选")
    }

    @ViewBuilder private func status(_ row: RDiff) -> some View {
        if let automatic = row.automatic {
            Text(model.excluded.contains(row.id) ? "暂不处理" : "自动新增 · \(actionLabel(automatic, row))").foregroundStyle(Color.accentColor)
        } else if !row.selectableForReview {
            Text(row.kind == .unchanged ? "无需处理" : "暂不能处理").foregroundStyle(.secondary)
        } else if let choice = model.choices[row.id] {
            Text("计划：\(actionLabel(choice, row))").foregroundStyle(Color.accentColor)
        } else {
            Text(model.checked.contains(row.id) ? "待选择方向" : "未加入计划").foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private func detail(_ id: String?) -> some View {
        if let id, let row = model.visible.first(where: { $0.id == id }) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    kindLabel(row.kind)
                    Text(row.title).font(.title2.bold())
                    if !row.reason.isEmpty { Text(row.reason).foregroundStyle(.secondary) }
                    status(row).font(.subheadline.weight(.medium))
                    source(thisDevice, symbol: deviceSymbol, item: row.local)
                    source("上次同步", symbol: "clock.arrow.circlepath", item: row.base)
                    source("模拟云端", symbol: "cloud", item: row.cloud)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if row.selectableForReview { decisions(row) }
                if row.automatic != nil { Button(model.excluded.contains(id) ? "纳入自动新增" : "暂不处理") { model.exclude(id) }.padding() }
            }
            .id(id)
        } else {
            ContentUnavailableView("选择一项差异", systemImage: "rectangle.split.3x1", description: Text("对比本机、上次同步和模拟云端的版本"))
        }
    }

    private var deviceSymbol: String {
        #if os(macOS)
        "desktopcomputer"
        #else
        "iphone"
        #endif
    }

    private func source(_ name: String, symbol: String, item: RItem?) -> some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 6) {
                if let item {
                    if item.deleted { Label("已删除", systemImage: "trash").foregroundStyle(.red) }
                    if !item.title.isEmpty { Text(item.title).font(.headline) }
                    Text("分类：\(item.category)　版本：\(item.version.prefix(8))").font(.callout).foregroundStyle(.secondary)
                    if !item.deleted {
                        let changed = model.visible.first(where:{$0.id==item.id})?.base?.text != item.text && name != "上次同步"
                        Text(item.text.isEmpty ? "（空白）" : item.text).lineSpacing(3).fontWeight(changed ? .medium : .regular).background(changed ? Color.accentColor.opacity(0.11) : Color.clear)
                        if let fields=try? JSONSerialization.jsonObject(with:item.payload) as? [String:Any],let fav=fields["isFavorite"] as? Bool {Text(fav ? "已收藏":"未收藏").font(.caption)}
                    }
                    if !item.links.isEmpty { Text("关联：" + item.links.joined(separator:"、")) }
                } else {
                    Text(name == "上次同步" ? "没有上次同步记录" : "未找到").foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
            .padding(.top, 4)
        } label: {
            Label(name, systemImage: symbol).font(.subheadline.bold())
        }
    }

    private func decisions(_ row: RDiff) -> some View {
        VStack(spacing: 8) {
            HStack {
                checkbox(row, showTitle: true)
                Spacer()
                Button("跳过此项") { model.skip(row.id) }
            }
            if model.checked.contains(row.id) {
                ForEach(row.choices, id: \.self) { choice in
                    Button {
                        model.choose(choice, ids: [row.id])
                    } label: {
                        HStack {
                            Text(actionLabel(choice, row)).fixedSize(horizontal: false, vertical: true)
                            Spacer()
                            if model.choices[row.id] == choice { Image(systemName: "checkmark") }
                        }
                    }
                    .buttonStyle(.bordered)
                    .tint(choice == .deleteLocal || choice == .deleteCloud ? Color.red : Color.accentColor)
                }
            } else {
                Text("勾选后选择处理方向，才会加入计划。")
                    .font(.footnote).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal).padding(.vertical, 10)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
    }
}
#endif
