#if REVIEW_PANEL
import Foundation

/// Keep names the source of a copy; delete names the side losing a live item.
enum RChoice: String, Codable, CaseIterable {
    case keepLocal, keepCloud, deleteLocal, deleteCloud
}

enum RKind: String, Codable, CaseIterable {
    case addition, overwrite, conflict, deletion, unknown, unchanged
}

struct RDiff: Identifiable, Equatable {
    let id: String
    let local: RItem?
    let base: RItem?
    let cloud: RItem?
    let kind: RKind
    let automatic: RChoice?
    let choices: [RChoice]
    let reason: String

    var title: String { [local,cloud,base].compactMap { $0?.title }.first { !$0.isEmpty } ?? id }
    var category: String { [local,cloud,base].compactMap { $0 }.first { !$0.deleted }?.category ?? "其他" }
}

enum RPlan {
    /// A stable, read-only preview. Only isolated new IDs can have a suggested action.
    static func rows(_ pair: RPair) -> [RDiff] {
        Set(pair.local.records.keys).union(pair.cloud.records.keys).union(pair.base.keys)
            .union(pair.pending).sorted().map { row($0, pair) }
    }

    private static func same(_ a: RItem, _ b: RItem) -> Bool {
        var copy = a
        copy.version = b.version
        return copy == b
    }

    private static func row(_ id: String, _ pair: RPair) -> RDiff {
        let local = pair.local.records[id], cloud = pair.cloud.records[id], base = pair.base[id]
        var choices: [RChoice] = []
        func diff(_ kind: RKind, _ reason: String, auto: RChoice? = nil) -> RDiff {
            RDiff(id: id, local: local, base: base, cloud: cloud, kind: kind,
                  automatic: auto, choices: choices, reason: reason)
        }
        guard !id.isEmpty, !pair.identity.isEmpty, !id.contains("|"), [local,cloud,base].compactMap({$0}).allSatisfy({$0.id==id && !$0.version.isEmpty}) else{return diff(.unknown,"身份或版本不明，暂不能处理。")}
        if pair.pending.contains(id) { return diff(.unknown, "此项仍在待处理队列中，暂不能写入。") }
        if let local, let cloud, same(local, cloud) { return diff(.unchanged, "两端内容一致。") }
        if local == nil && cloud == nil { return diff(.unknown, "两端均未找到此项，不能推断已删除。") }

        func referenced(in side: RSide) -> Bool {
            side.records.values.contains { !$0.deleted && $0.links.contains(id) }
        }
        func canCopy(_ item: RItem?, to target: RSide) -> Bool {
            guard let item, !item.deleted, item.id == id else { return false }
            if id.hasPrefix("category:"), !pair.local.complete || !pair.cloud.complete || referenced(in: target) || referenced(in: pair.local) || referenced(in: pair.cloud) { return false }
            if item.links.contains(where: { pair.cloud.records[$0]?.deleted != false || pair.local.records[$0]?.deleted != false }) { return false }
            return item.links.allSatisfy {
                $0 != id && !pair.pending.contains($0) && target.records[$0]?.deleted == false
            }
        }
        if canCopy(local, to: pair.cloud) { choices.append(.keepLocal) }
        if canCopy(cloud, to: pair.local) { choices.append(.keepCloud) }
        // Absence alone is never a deletion instruction. Only offer an explicit
        // removal for a previously shared ID or an actual opposing tombstone.
        if local?.deleted == false, cloud?.deleted == true,
           pair.local.complete, !referenced(in: pair.local) { choices.append(.deleteLocal) }
        if cloud?.deleted == false, local?.deleted == true,
           pair.cloud.complete, !referenced(in: pair.cloud) { choices.append(.deleteCloud) }

        if local?.deleted == true || cloud?.deleted == true {
            if choices.isEmpty {return diff(.unknown,"删除或关联关系尚未核实，不能写入。")}
            guard let local, let cloud else { return diff(.unknown, "仅有删除标记，另一端缺失，不传播删除。") }
            if local.deleted && cloud.deleted { return diff(.deletion, "两端均已删除，不恢复内容。") }
            let live = local.deleted ? cloud : local
            if let base, !same(live, base) { return diff(.conflict, "一端删除，另一端修改或恢复了内容。") }
            return diff(.deletion, "一端有删除标记，请确认是否保留内容。")
        }
        if let local, let cloud {
            guard let base else { return diff(.unknown, "没有共同基准，无法判断修改来源。") }
            if same(local, base) || same(cloud, base) { return diff(.overwrite, "仅一端修改，请确认覆盖方向。") }
            return diff(.conflict, "两端均已修改，内容不同。")
        }

        if base != nil || pair.local.history.contains(id) || pair.cloud.history.contains(id) || !pair.local.complete || !pair.cloud.complete { choices.removeAll() }
        guard let item = local ?? cloud, base == nil, pair.local.complete, pair.cloud.complete,
              !pair.local.history.contains(id), !pair.cloud.history.contains(id) else {
            return diff(.unknown, "有历史记录或快照不完整，缺失不代表删除。")
        }
        guard item.links.isEmpty, !referenced(in: pair.local), !referenced(in: pair.cloud),
              choices.count == 1 else { return diff(.unknown, "存在关联或缺少依赖，不能自动添加。") }
        func name(_ value: String) -> String {
            value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
        let title = name(item.title)
        if title.isEmpty || [pair.local, pair.cloud].contains(where: { side in
            side.records.values.contains { $0.id != id && name($0.title) == title }
        }) { return diff(.unknown, "名称为空或与其他记录同名，请核对。") }
        return diff(.addition, "另一端无此项及历史记录，可安全添加。", auto: choices.first)
    }

    enum PlanError: Error { case invalidChoice }

    /// Revalidate one action and return a new snapshot. Never drain the queue,
    /// cascade to related records, or advance the baseline of an unreviewed ID.
    static func applying(_ choice: RChoice, id: String, to pair: RPair, version: String) throws -> RPair {
        let preview = row(id, pair)
        guard preview.choices.contains(choice) else { throw PlanError.invalidChoice }
        let toLocal = choice == .keepCloud || choice == .deleteLocal
        let deleting = choice == .deleteLocal || choice == .deleteCloud
        var target = toLocal ? pair.local : pair.cloud
        let source = toLocal ? preview.cloud : preview.local
        guard var item = source ?? target.records[id], item.id == id else { throw PlanError.invalidChoice }
        item.version = version
        item.deleted = deleting
        target.records[id] = item
        target.history.insert(id)
        target.revision += 1
        var result = pair
        if toLocal { result.local = target } else { result.cloud = target }
        result.base[id] = item
        return result
    }
}
#endif
