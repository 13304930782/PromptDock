#if DEBUG && PD_ROUND
import CloudKit
import Foundation

enum SingleWire {
    static let zone = CKRecordZone.ID(zoneName: Lab.zone, ownerName: CKCurrentUserDefaultName)
    static func id(_ change: PromptChange) -> CKRecord.ID { CKRecord.ID(recordName: change.name, zoneID: zone) }
    static func record(_ item: SingleStore.Entry) throws -> CKRecord {
        let id = id(item.change)
        let record: CKRecord
        if let data = item.fields {
            let decoder = try NSKeyedUnarchiver(forReadingFrom: data)
            defer { decoder.finishDecoding() }
            guard let restored = CKRecord(coder: decoder), restored.recordID == id,
                  restored.recordType == Lab.type, restored.recordChangeTag != nil else { throw Lab.Failure.scope }
            record = restored
        } else {
            record = CKRecord(recordType: Lab.type, recordID: id)
        }
        record["payload"] = try JSONEncoder().encode(item.change)
        return record
    }
    static func decode(_ record: CKRecord) throws -> PromptChange {
        guard record.recordID.zoneID == zone, record.recordType == Lab.type,
              let payload = record["payload"] as? Data else { throw Lab.Failure.scope }
        let change = try JSONDecoder().decode(PromptChange.self, from: payload)
        guard change.name == record.recordID.recordName, change.revision > 0,
              !CategoryNameIdentity.trimmed(change.value.title).isEmpty,
              !CategoryNameIdentity.trimmed(change.value.content).isEmpty else { throw Lab.Failure.scope }
        return change
    }
    static func fields(_ record: CKRecord) throws -> Data {
        guard record.recordChangeTag != nil else { throw Lab.Failure.receipt }
        let coder = NSKeyedArchiver(requiringSecureCoding: true)
        record.encodeSystemFields(with: coder)
        coder.finishEncoding()
        return coder.encodedData
    }
}

enum Diagnostic {
    static func describe(_ error: Error, item: CKRecord.ID? = nil) -> String {
        func summary(_ value: NSError) -> String {
            var line = "\(value.domain) \(value.code)"
            if let delay = value.userInfo[CKErrorRetryAfterKey] as? NSNumber {
                line += " · 可重试间隔 \(delay.stringValue) 秒"
            }
            return line
        }
        let native = error as NSError
        var line = summary(native)
        if let item, let partial = native.userInfo[CKPartialErrorsByItemIDKey] as? [CKRecord.ID: NSError],
           let detail = partial[item] { line += " · 单条：" + summary(detail) }
        return line
    }
}
#endif
