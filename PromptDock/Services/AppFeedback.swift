// Public ingestion only. Never include management credentials or library data.
import Darwin
import SwiftUI
import ImageIO
import UniformTypeIdentifiers
#if os(iOS)
#if !OFFLINE_APP
import PhotosUI
#endif
import UIKit
#endif

enum FeedbackConfig {
    static let endpoint = URL(string: "https://apps.air.build/v1/ingest/feedback")!
    static let appKey = "ak_production_c6rqAprYKJdSNCHtcQjmop9MmFqz_UmZxBEafklDcmg"
    static let teamID = "DRTX2F64JT"
    static let maximumImages = 4
    static let maximumCharacters = 4000

    static func startCrashReports() {
        AirCrashReports.start(apiKey: appKey, endpoint: "https://apps.air.build/v1/ingest/crashes", teamID: teamID)
    }
}

enum FeedbackClient {
    enum Failure: Error { case invalidDraft, rejected }

    static func valid(message: String, imageCount: Int) -> Bool {
        (imageCount > 0 || !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) &&
            message.count <= FeedbackConfig.maximumCharacters &&
            (0...FeedbackConfig.maximumImages).contains(imageCount)
    }

    @MainActor
    static func payload(message: String, images: [Data]) throws -> Data {
        guard valid(message: message, imageCount: images.count),
              images.allSatisfy({ !$0.isEmpty && $0.count <= 8 * 1024 * 1024 })
        else { throw Failure.invalidDraft }
        #if os(iOS)
        let os = "\(UIDevice.current.systemName) \(UIDevice.current.systemVersion)"
        #else
        let os = "macOS \(ProcessInfo.processInfo.operatingSystemVersionString)"
        #endif
        let info = Bundle.main.infoDictionary ?? [:]
        let body: [String: Any] = [
            "message": message,
            "appVersion": info["CFBundleShortVersionString"] as? String ?? "",
            "appBuild": info["CFBundleVersion"] as? String ?? "",
            "deviceModel": deviceModel,
            "osVersion": os,
            "locale": Locale.current.identifier,
            "images": images.map { ["mediaType": "image/jpeg", "data": $0.base64EncodedString()] },
        ]
        return try JSONSerialization.data(withJSONObject: body)
    }

    @MainActor
    static func send(message: String, images: [Data]) async throws {
        #if OFFLINE_APP
        LabRecord.write("FAIL forbidden.AppFeedback")
        fatalError("Unexpected external access")
        #endif
        let bytes = try payload(message: message, images: images)
        var request = URLRequest(url: FeedbackConfig.endpoint)
        request.httpMethod = "POST"
        request.setValue("Bearer \(FeedbackConfig.appKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = bytes
        request.timeoutInterval = 60
        // The proof signs these exact bytes; none is fine (stored unverified).
        let proof = await AirDeviceProof.headers(
            for: bytes, endpoint: FeedbackConfig.endpoint, appKey: FeedbackConfig.appKey, teamID: FeedbackConfig.teamID
        )
        for (name, value) in proof {
            request.setValue(value, forHTTPHeaderField: name)
        }

        let (_, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw Failure.rejected }
        if !proof.isEmpty {
            await AirDeviceProof.handle(status: http.value(forHTTPHeaderField: "X-Attest-Status"))
        }
        guard (200 ..< 300).contains(http.statusCode) else { throw Failure.rejected }
    }

    /// The hardware identifier (`iPhone17,2`), which is what a bug report needs;
    /// `UIDevice.model` only says "iPhone".
    private static var deviceModel: String {
        #if os(macOS)
        var length = 0
        if sysctlbyname("hw.model", nil, &length, nil, 0) == 0, length > 0 {
            var model = [CChar](repeating: 0, count: length)
            if sysctlbyname("hw.model", &model, &length, nil, 0) == 0 { return String(cString: model) }
        }
        #endif
        var system = utsname()
        uname(&system)
        return withUnsafeBytes(of: &system.machine) { buffer in
            String(decoding: buffer.prefix { $0 != 0 }, as: UTF8.self)
        }
    }
}

// Re-encode pixels only, never the original file or its location metadata.
private struct FeedbackImage: Identifiable {
    let id = UUID()
    let preview: CGImage
    let jpeg: Data

    init?(_ data: Data) {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 2048
        ]
        let output = NSMutableData()
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              let destination = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        guard CGImageDestinationFinalize(destination), output.length <= 8 * 1024 * 1024 else { return nil }
        preview = image
        jpeg = output as Data
    }
}

struct FeedbackSection: View {
    @AppStorage(AppLanguage.storageKey) private var language = AppLanguage.system
    @State private var showing = false

    var body: some View {
        Section {
            Button { showing = true } label: {
                Label(language.text(english: "Send Feedback", chinese: "发送反馈"), systemImage: "bubble.left.and.text.bubble.right")
            }
            .accessibilityIdentifier("settings.feedback")
            .sheet(isPresented: $showing) { FeedbackView(language: language) }
        } footer: {
            Text(language.text(english: "Crash diagnostics are sent automatically. Prompts and backups aren’t attached.",
                               chinese: "自动发送崩溃诊断，不附带提示词或备份。"))
        }
    }
}

private struct FeedbackView: View {
    let language: AppLanguage
    @Environment(\.dismiss) private var dismiss
    @State private var message = ""
    @State private var images = [FeedbackImage]()
    @State private var sending = false
    @State private var sent = false
    @State private var confirmDiscard = false
    @State private var loading = false
    @State private var failure: String?
    #if !OFFLINE_APP
    #if os(iOS)
    @State private var items = [PhotosPickerItem]()
    #else
    @State private var picking = false
    #endif
    #endif

    private func text(_ chinese: String, _ english: String) -> String {
        language.text(english: english, chinese: chinese)
    }

    private var remaining: Int { FeedbackConfig.maximumImages - images.count }
    private var canSend: Bool {
        !loading && !sending && !sent && FeedbackClient.valid(message: message, imageCount: images.count)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    let question = text("遇到了什么问题？有什么建议？", "What happened, or what would you suggest?")
                    #if os(macOS)
                    VStack(alignment: .leading, spacing: 8) {
                        Text(question).accessibilityHidden(true)
                        TextField("", text: $message, axis: .vertical)
                            .labelsHidden()
                            .textFieldStyle(.plain)
                            .multilineTextAlignment(.leading)
                            .lineLimit(5...12)
                            .accessibilityLabel(question)
                            .accessibilityIdentifier("feedback.message")
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    #else
                    TextField(question, text: $message, axis: .vertical)
                        .lineLimit(5...12)
                        .accessibilityIdentifier("feedback.message")
                    #endif
                } footer: {
                    let count = Text("\(message.count)/\(FeedbackConfig.maximumCharacters)")
                    if message.count > FeedbackConfig.maximumCharacters {
                        Label {
                            Text(text("已超出字数限制", "Character limit exceeded")) + Text(" ") + count
                        } icon: {
                            Image(systemName: "exclamationmark.triangle.fill")
                        }
                        .foregroundStyle(.primary)
                    } else {
                        count.foregroundStyle(.secondary)
                    }
                }
                #if !OFFLINE_APP
                Section {
                    if !images.isEmpty {
                        ScrollView(.horizontal) {
                            HStack {
                                ForEach(Array(images.enumerated()), id: \.element.id) { index, image in
                                    Image(decorative: image.preview, scale: 1)
                                        .resizable().scaledToFill().frame(width: 72, height: 72)
                                        .clipShape(RoundedRectangle(cornerRadius: 8))
                                        .overlay(alignment: .topTrailing) {
                                            Button { images.removeAll { $0.id == image.id } } label: {
                                                Image(systemName: "xmark.circle.fill").font(.title3)
                                                    .symbolRenderingMode(.palette).foregroundStyle(.white, .black.opacity(0.7))
                                                    .frame(width: 44, height: 44)
                                                    .contentShape(Rectangle())
                                            }
                                            .buttonStyle(.plain)
                                            .accessibilityLabel(text("移除第 \(index + 1) 张图片", "Remove image \(index + 1)"))
                                        }
                                }
                            }
                        }
                    }
                    if loading { ProgressView() }
                    else if remaining > 0 { picker }
                } footer: {
                    Text(text("反馈会附带 PromptDock 版本、设备型号、系统版本及语言和地区设置。请勿填写密码，发送前请遮住图片中的隐私信息。",
                              "Includes the PromptDock version, device model, OS version, language and region. Don’t enter passwords. Hide private details in images before sending."))
                }
                #endif
            }
            .formStyle(.grouped)
            .disabled(sending || sent)
            .safeAreaInset(edge: .top, spacing: 0) {
                if let failure {
                    Label(failure, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal)
                        .padding(.vertical, 8)
                        .background(.regularMaterial)
                        .accessibilityIdentifier("feedback.error")
                        .onAppear { AccessibilityNotification.Announcement(failure).post() }
                }
            }
            .navigationTitle(text("发送反馈", "Send Feedback"))
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            .scrollDismissesKeyboard(.interactively)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(text("取消", "Cancel")) { cancel() }
                        .keyboardShortcut(.cancelAction)
                        .disabled(sending)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if sending { ProgressView() }
                    else { Button(text("发送", "Send")) { send() }.disabled(!canSend) }
                }
            }
            .confirmationDialog(text("放弃这条反馈？", "Discard this feedback?"), isPresented: $confirmDiscard, titleVisibility: .visible) {
                Button(text("放弃草稿", "Discard Draft"), role: .destructive) { dismiss() }
                Button(text("继续编辑", "Keep Editing"), role: .cancel) {}
            }
            .alert(text("反馈已发送，谢谢！", "Feedback sent. Thank you!"), isPresented: $sent) {
                Button(text("完成", "Done")) { dismiss() }
            }
        }
        #if os(macOS)
        .frame(width: 520, height: 430)
        #endif
        #if os(iOS)
        .background(FeedbackDismissGuard(blocked: sending || hasDraft, onAttempt: cancel))
        #else
        .interactiveDismissDisabled(sending || hasDraft)
        #endif
    }

    private var hasDraft: Bool { !message.isEmpty || !images.isEmpty || loading }

    private func cancel() {
        guard !sending else { return }
        if hasDraft { confirmDiscard = true } else { dismiss() }
    }

    #if !OFFLINE_APP
    @ViewBuilder
    private var picker: some View {
        let label = Label(text("添加图片（最多 4 张）", "Add Images (up to 4)"), systemImage: "photo.on.rectangle")
        #if os(iOS)
        PhotosPicker(selection: $items, maxSelectionCount: remaining, matching: .images) { label }
            .onChange(of: items) { _, selection in
                guard !selection.isEmpty else { return }
                items = []
                load(selection) { try await $0.loadTransferable(type: Data.self) }
            }
        #else
        Button { picking = true } label: { label }
            .fileImporter(isPresented: $picking, allowedContentTypes: [.image], allowsMultipleSelection: true) { result in
                guard case let .success(urls) = result else { failure = imageError; return }
                load(urls) { url in
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    return try Data(contentsOf: url, options: .mappedIfSafe)
                }
            }
        #endif
    }

    private var imageError: String { text("无法添加图片，请重新选择。", "Couldn’t add an image. Choose another.") }

    private func load<Item>(_ selection: [Item], read: @escaping (Item) async throws -> Data?) {
        guard selection.count <= remaining else {
            failure = text("最多添加 4 张图片。", "Choose up to 4 images in total.")
            return
        }
        loading = true
        failure = nil
        Task {
            defer { loading = false }
            for item in selection {
                guard let data = try? await read(item),
                      let image = await Task.detached(priority: .userInitiated, operation: { FeedbackImage(data) }).value
                else { failure = imageError; continue }
                images.append(image)
            }
        }
    }
    #endif

    private func send() {
        guard canSend else { return }
        sending = true
        failure = nil
        Task {
            defer { sending = false }
            do {
                try await FeedbackClient.send(message: message, images: images.map(\.jpeg))
                sent = true
            } catch {
                failure = text("发送失败，内容已保留，请重试。", "Couldn’t send. Your draft is still here. Please retry.")
            }
        }
    }
}

#if os(iOS)
// SwiftUI's interactiveDismissDisabled can't notify us of a swipe. Intercept
// only while guarding a draft, leaving normal sheet dismissal to SwiftUI.
private struct FeedbackDismissGuard: UIViewControllerRepresentable {
    let blocked: Bool
    let onAttempt: () -> Void

    func makeUIViewController(context: Context) -> Controller { Controller() }

    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.onAttempt = blocked ? onAttempt : nil
        controller.updateGuard()
    }

    static func dismantleUIViewController(_ controller: Controller, coordinator: ()) {
        controller.onAttempt = nil
        controller.updateGuard()
    }

    final class Controller: UIViewController, UIAdaptivePresentationControllerDelegate {
        var onAttempt: (() -> Void)?
        private weak var sheet: UIPresentationController?
        private weak var original: UIAdaptivePresentationControllerDelegate?

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            updateGuard()
        }

        func updateGuard() {
            if onAttempt == nil {
                if sheet?.delegate === self { sheet?.delegate = original }
                return
            }
            var host: UIViewController = self
            while let parent = host.parent { host = parent }
            guard let presentation = host.presentationController, presentation.delegate !== self else { return }
            sheet = presentation
            original = presentation.delegate
            presentation.delegate = self
        }

        func presentationControllerShouldDismiss(_ presentationController: UIPresentationController) -> Bool { false }
        func presentationControllerDidAttemptToDismiss(_ presentationController: UIPresentationController) { onAttempt?() }
    }
}
#endif
