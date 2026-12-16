import SwiftUI

struct LibraryBackupView: View {
    var openImporter = false
    var body: some View {
        BackupFilesSection(openImporter: openImporter)
            .navigationTitle(tr("备份与恢复", "Backup & Restore"))
    }
}
