import SwiftUI

#if !OFFLINE_APP
struct LibraryBackupView: View {
    var openImporter = false
    var body: some View {
        BackupFilesSection(openImporter: openImporter)
            .navigationTitle(tr("备份与恢复", "Backup & Restore"))
    }
}
#endif
