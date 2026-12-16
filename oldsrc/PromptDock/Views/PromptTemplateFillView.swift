import AppKit
import SwiftUI

#if PROMPTDOCK_CLOUD_DIRECT
extension EnvironmentValues {
    @Entry var fillPromptField: @MainActor (Prompt, String) -> Void = { _, _ in }
}
#endif

struct PromptTemplateCopyRequest: Identifiable {
    let id = UUID()
    let promptID: UUID
    let promptTitle: String
    let template: PromptTemplate

    #if PROMPTDOCK_CLOUD_DIRECT
    private(set) var initialFieldID: String?

    init(prompt: Prompt, initialFieldID: String) {
        self.init(prompt: prompt)
        self.initialFieldID = initialFieldID
    }
    #endif

    init(prompt: Prompt) {
        promptID = prompt.id
        promptTitle = prompt.title
        template = PromptTemplate(prompt.content)
    }
}

enum PromptTemplateFillPresentation {
    case sheet
    case compact
}

struct PromptTemplateFillView: View {
    @Environment(\.locale) private var locale
    @Environment(\.colorSchemeContrast) private var contrast

    let request: PromptTemplateCopyRequest
    let presentation: PromptTemplateFillPresentation
    let usesChinese: Bool
    let copyError: LocalizedStringKey?
    let didCopy: Bool
    let usesNativePopoverSurface: Bool
    let onCancel: () -> Void
    let onCopy: (String) -> Bool

    @State private var values: [String: String]
    @State private var repeatableItems: [String: [RepeatableItem]]
    @State private var pendingFocus: TemplateFieldFocus?
    @State private var focusRevealRevision = 0
    @State private var hasAttemptedCopy = false
    @State private var sheetCopyState = SheetCopyState.idle
    @FocusState private var focusedField: TemplateFieldFocus?
    @FocusState private var isCopyFocused: Bool

    init(
        request: PromptTemplateCopyRequest,
        presentation: PromptTemplateFillPresentation,
        usesChinese: Bool,
        copyError: LocalizedStringKey? = nil,
        didCopy: Bool = false,
        usesNativePopoverSurface: Bool = false,
        onCancel: @escaping () -> Void,
        onCopy: @escaping (String) -> Bool
    ) {
        self.request = request
        self.presentation = presentation
        self.usesChinese = usesChinese
        self.copyError = copyError
        self.didCopy = didCopy
        self.usesNativePopoverSurface = usesNativePopoverSurface
        self.onCancel = onCancel
        self.onCopy = onCopy
        _values = State(
            initialValue: Dictionary(
                uniqueKeysWithValues: request.template.fields.compactMap {
                    $0.isRepeatable ? nil : ($0.name, "")
                }
            )
        )
        _repeatableItems = State(
            initialValue: Dictionary(
                uniqueKeysWithValues: request.template.fields.compactMap {
                    $0.isRepeatable ? ($0.name, [RepeatableItem()]) : nil
                }
            )
        )
    }

    private var repeatableValues: [String: [String]] {
        repeatableItems.mapValues { $0.map(\.value) }
    }

    private var missingFields: [PromptTemplateVariable] {
        request.template.unresolvedFields(
            values: values,
            repeatableValues: repeatableValues
        )
    }

    private var renderedPrompt: String {
        request.template.render(
            values: values,
            repeatableValues: repeatableValues,
            listSeparator: usesChinese ? "、" : ", "
        )
    }

    private var previewPrompt: String {
        let filledValues = values.filter { hasVisibleValue($0.value) }
        let filledLists = repeatableValues.mapValues { $0.filter(hasVisibleValue) }
            .filter { !$0.value.isEmpty }
        return request.template.render(
            values: filledValues,
            repeatableValues: filledLists,
            listSeparator: usesChinese ? "、" : ", "
        )
    }

    private func hasVisibleValue(_ value: String) -> Bool {
        !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var isComplete: Bool {
        missingFields.isEmpty
    }

    private var isShowingCopyConfirmation: Bool {
        didCopy || sheetCopyState == .copied
    }

    private var activeCopyError: LocalizedStringKey? {
        sheetCopyState == .failed ? "Couldn’t copy to the clipboard. Try again." : copyError
    }

    private var usesSystemSurface: Bool {
        presentation == .sheet || usesNativePopoverSurface
    }

    var body: some View {
        Group {
            switch presentation {
            case .sheet:
                sheetContent
            case .compact:
                compactContent
            }
        }
        .background(PromptKeyboardMonitor(handleKey: handleFillKey))
        .task { @MainActor in
            await Task.yield()
            guard !Task.isCancelled else { return }
            #if PROMPTDOCK_CLOUD_DIRECT
            // AppKit may already have assigned focus to the first field.
            if let id = request.initialFieldID,
               let field = request.template.fields.first(where: { $0.id == id }) {
                focusedField = focusTarget(for: field)
                return
            }
            #endif
            guard focusedField == nil else { return }
            focusedField = request.template.fields.first.flatMap(focusTarget)
        }
        .task(id: pendingFocus) { @MainActor in
            guard let pendingFocus else { return }
            await Task.yield()
            guard !Task.isCancelled, self.pendingFocus == pendingFocus else { return }
            focusedField = pendingFocus
            self.pendingFocus = nil
        }
        .task(id: sheetCopyState) { @MainActor in
            guard sheetCopyState == .copied else { return }
            do {
                try await Task.sleep(for: .milliseconds(850))
                guard !Task.isCancelled, sheetCopyState == .copied else { return }
                onCancel()
            } catch {
                // Removing this sheet cancels its confirmation task.
            }
        }
    }

    private var sheetContent: some View {
        VStack(spacing: 16) {
            fillHeader
            GeometryReader { viewport in
                if viewport.size.width >= 640 {
                    HStack(alignment: .top, spacing: 20) {
                        fieldsPanel(scrolls: true)
                        previewPanel(scrolls: true)
                    }
                } else {
                    stackedPanels
                }
            }
            fillFooter
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 16)
        // The library window is at least 820 points wide. Give its sheet an
        // explicit size; AppKit otherwise measures the scroll views at minimum size.
        .frame(width: 720, height: 500)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var compactContent: some View {
        VStack(spacing: 8) {
            fillHeader
            stackedPanels
            fillFooter
        }
        .accessibilityIdentifier("quick-fill")
    }

    private var stackedPanels: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 8) {
                    fieldsPanel(scrolls: false)
                    previewPanel(scrolls: false)
                }
            }
            .onChange(of: focusedField) { _, field in
                if let field { proxy.scrollTo(field) }
            }
            .onChange(of: focusRevealRevision) {
                if let focusedField { proxy.scrollTo(focusedField) }
            }
        }
    }

    private var fillHeader: some View {
        HStack(spacing: 12) {
            if presentation == .compact {
                Button(action: onCancel) {
                    Image(systemName: "chevron.left")
                        .frame(minWidth: 32, minHeight: 32)
                        .contentShape(.rect)
                }
                .buttonStyle(.borderless)
                .help("Back to Quick Search")
                .accessibilityLabel("Back to Quick Search")
                .accessibilityIdentifier("quick-fill-back")
                .disabled(isShowingCopyConfirmation)
            } else {
                Image(systemName: "curlybraces")
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(.tint)
                    .frame(width: 36, height: 36)
                    .accessibilityHidden(true)
            }

            VStack(alignment: .leading, spacing: 3) {
                Text("Fill Variables")
                    .font(presentation == .sheet ? .title2.weight(.semibold) : .headline)
                    .accessibilityAddTraits(.isHeader)
                Text(request.promptTitle)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .truncationMode(.tail)
                    .help(Text(request.promptTitle))
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .modifier(QuickSearchChrome(usesNativePopoverSurface: usesSystemSurface))
    }

    private var fillFooter: some View {
        VStack(alignment: .leading, spacing: 6) {
            if hasAttemptedCopy, !isComplete {
                validationMessage
            } else if let activeCopyError {
                Label(activeCopyError, systemImage: "exclamationmark.circle")
                    .foregroundStyle(.red)
                    .font(.callout)
                    .accessibilityIdentifier("quick-copy-error")
            }
            HStack(spacing: 10) {
                if isShowingCopyConfirmation {
                    Spacer(minLength: 0)
                    QuickSearchCopyConfirmation()
                } else {
                    if presentation == .compact {
                        Text("Tab to Move · ↩ Copy · Esc Back")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    Spacer(minLength: 4)
                    if presentation == .sheet {
                        Button("Cancel", action: onCancel)
                            .controlSize(.large)
                    }
                    Button(action: submit) {
                        Label("Copy Prompt", systemImage: "doc.on.doc")
                    }
                    .controlSize(.large)
                    .buttonStyle(.borderedProminent)
                    .focused($isCopyFocused)
                    .accessibilityIdentifier("quick-fill-copy")
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(minHeight: 56)
        .modifier(QuickSearchChrome(usesNativePopoverSurface: usesSystemSurface))
    }

    private func fieldsPanel(scrolls: Bool) -> some View {
        fillPanel("Variables", systemImage: "curlybraces") {
            if scrolls {
                ScrollViewReader { proxy in
                    ScrollView { fieldStack }
                        .onChange(of: focusedField) { _, field in
                            if let field { proxy.scrollTo(field) }
                        }
                        .onChange(of: focusRevealRevision) {
                            if let focusedField { proxy.scrollTo(focusedField) }
                        }
                }
            } else {
                fieldStack
            }
        }
        .disabled(isShowingCopyConfirmation)
    }

    private func fillPanel<Content: View>(
        _ title: LocalizedStringKey,
        systemImage: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Label(title, systemImage: systemImage)
                .font(.callout.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(nsColor: .windowBackgroundColor))
            Divider()
            content()
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .background(Color(nsColor: .textBackgroundColor))
        .clipShape(.rect(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(Color(nsColor: .separatorColor), lineWidth: contrast == .increased ? 1.5 : 1)
                .allowsHitTesting(false)
        }
    }

    private var fieldStack: some View {
        // Keep fields instantiated for native Tab traversal, even below the fold.
        VStack(alignment: .leading, spacing: 16) {
            ForEach(request.template.fields) { field in
                if field.isRepeatable {
                    repeatableField(field)
                } else {
                    valueField(field)
                }
            }
        }
        .padding(12)
    }

    private func valueField(_ field: PromptTemplateVariable) -> some View {
        let target = TemplateFieldFocus(variableID: field.id, itemID: nil)
        return VStack(alignment: .leading, spacing: 8) {
            Text(field.name)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)

            TextField("Enter a value", text: binding(for: field.name))
                .textFieldStyle(.roundedBorder)
                .controlSize(.large)
                .focused($focusedField, equals: target)
                .accessibilityLabel(field.name)
                .accessibilityIdentifier("quick-fill-field-\(field.id)")
                .id(target)
        }
    }

    private func repeatableField(_ field: PromptTemplateVariable) -> some View {
        let items = repeatableItems[field.name] ?? []
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(field.name)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Text("Repeatable").font(.caption2).foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }

            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                let target = TemplateFieldFocus(variableID: field.id, itemID: item.id)
                HStack(spacing: 6) {
                    TextField(
                        "Item \(index + 1)",
                        text: repeatableBinding(for: field.name, itemID: item.id)
                    )
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.large)
                    .focused($focusedField, equals: target)
                    .accessibilityLabel("\(field.name), item \(index + 1)")
                    .accessibilityIdentifier("quick-fill-field-\(field.id)-\(index + 1)")

                    if items.count > 1 {
                        Button {
                            removeRepeatableValue(for: field, itemID: item.id)
                        } label: {
                            Image(systemName: "minus.circle")
                                .frame(minWidth: 32, minHeight: 32)
                                .contentShape(.rect)
                        }
                        .buttonStyle(.borderless)
                        .help("Remove item \(index + 1) from “\(field.name)”")
                        .accessibilityLabel("Remove item \(index + 1) from “\(field.name)”")
                        .accessibilityIdentifier("quick-fill-remove-\(field.id)-\(index + 1)")
                    }
                }
                .id(target)
            }

            addButton(for: field, count: items.count)
        }
    }

    private func addButton(for field: PromptTemplateVariable, count: Int) -> some View {
        Button {
            addRepeatableValue(for: field)
        } label: {
            Label("Add Item", systemImage: "plus")
                .frame(minHeight: 32)
        }
        .buttonStyle(.borderless)
        .disabled(count >= PromptTemplate.maximumRepeatableValueCount)
        .help("Add an item to “\(field.name)”")
        .accessibilityLabel("Add an item to “\(field.name)”")
        .accessibilityIdentifier("quick-fill-add-\(field.id)")
    }

    private func previewPanel(scrolls: Bool) -> some View {
        fillPanel("Live Preview", systemImage: "doc.text") {
            if scrolls {
                ScrollView { previewText }
            } else {
                previewText.frame(minHeight: 92, alignment: .topLeading)
            }
        }
        .accessibilityIdentifier("quick-fill-preview")
    }

    private var previewText: some View {
        Group {
            #if PROMPTDOCK_CLOUD_DIRECT
            InlinePromptText(content: request.template.source, values: values, lists: repeatableValues, separator: usesChinese ? "、" : ", ") { id in
                if let field = request.template.fields.first(where: { $0.id == id }) {
                    focusedField = focusTarget(for: field)
                }
            }
            #else
            Text(verbatim: previewPrompt)
            #endif
        }
            .font(.system(size: 14))
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
    }

    @ViewBuilder
    private var validationMessage: some View {
        if hasAttemptedCopy, let firstMissing = missingFields.first {
            Label(validationLabel(for: firstMissing), systemImage: "exclamationmark.circle")
                .font(.caption)
                .foregroundStyle(.red)
                .accessibilityIdentifier("quick-fill-validation")
        }
    }

    private func validationLabel(for field: PromptTemplateVariable) -> LocalizedStringKey {
        if field.isRepeatable {
            let values = repeatableValues[field.name, default: []]
            if values.allSatisfy({ $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
                return "Enter at least one item for “\(field.name)”."
            }
            return "Fill or remove each item for “\(field.name)”."
        }
        return "Enter a value for “\(field.name)”."
    }

    private func binding(for variable: String) -> Binding<String> {
        Binding(
            get: { values[variable, default: ""] },
            set: { values[variable] = $0 }
        )
    }

    private func repeatableBinding(for variable: String, itemID: UUID) -> Binding<String> {
        Binding(
            get: { repeatableItems[variable]?.first { $0.id == itemID }?.value ?? "" },
            set: { newValue in
                guard var items = repeatableItems[variable],
                      let index = items.firstIndex(where: { $0.id == itemID }) else { return }
                items[index].value = newValue
                repeatableItems[variable] = items
            }
        )
    }

    private func addRepeatableValue(for field: PromptTemplateVariable) {
        var items = repeatableItems[field.name, default: []]
        guard items.count < PromptTemplate.maximumRepeatableValueCount else { return }
        let item = RepeatableItem()
        items.append(item)
        repeatableItems[field.name] = items
        pendingFocus = TemplateFieldFocus(variableID: field.id, itemID: item.id)
    }

    private func removeRepeatableValue(for field: PromptTemplateVariable, itemID: UUID) {
        guard var items = repeatableItems[field.name], items.count > 1,
              let index = items.firstIndex(where: { $0.id == itemID }) else { return }
        items.remove(at: index)
        repeatableItems[field.name] = items
        pendingFocus = TemplateFieldFocus(variableID: field.id, itemID: items[min(index, items.count - 1)].id)
    }

    private func focusTarget(for field: PromptTemplateVariable) -> TemplateFieldFocus {
        TemplateFieldFocus(variableID: field.id, itemID: field.isRepeatable ? repeatableItems[field.name]?.first?.id : nil)
    }

    private var firstMissingFocusTarget: TemplateFieldFocus? {
        guard let field = missingFields.first else { return nil }
        if field.isRepeatable, let item = repeatableItems[field.name]?.first(where: {
            $0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }) {
            return TemplateFieldFocus(variableID: field.id, itemID: item.id)
        }
        return focusTarget(for: field)
    }

    private func handleFillKey(_ event: NSEvent) -> Bool {
        guard let key = PromptNavigationKey(event) else { return false }
        switch key {
        case .escape:
            if !event.isARepeat, !isShowingCopyConfirmation { onCancel() }
            return true
        case .enter:
            guard !event.isARepeat, !isShowingCopyConfirmation else { return true }
            if isCopyFocused || focusedField != nil || (event.window?.firstResponder as? NSTextView)?.isFieldEditor == true {
                submit()
                return true
            }
            // Allow native activation when a button, rather than a field, is focused.
            return false
        case .tab, .backTab, .up, .down:
            return false
        }
    }

    private func submit() {
        guard !isShowingCopyConfirmation,
              !PromptKeyboardMonitor.hasMarkedText(in: NSApp.keyWindow) else { return }
        guard isComplete else {
            hasAttemptedCopy = true
            if focusedField == firstMissingFocusTarget {
                // Re-reveal the same field if the user scrolled it out of view.
                focusRevealRevision += 1
            } else {
                focusedField = firstMissingFocusTarget
            }
            return
        }
        hasAttemptedCopy = false
        let copied = onCopy(renderedPrompt)
        if presentation == .sheet {
            sheetCopyState = copied ? .copied : .failed
            if copied {
                AccessibilityNotification.Announcement(
                    String(localized: "Copied to clipboard", locale: locale)
                ).post()
            }
        }
    }
}

private enum SheetCopyState {
    case idle
    case failed
    case copied
}

private struct RepeatableItem {
    let id = UUID()
    var value = ""
}

private struct TemplateFieldFocus: Hashable {
    let variableID: String
    let itemID: UUID?
}
