import AppKit
import SwiftUI

struct PromptTemplateCopyRequest: Identifiable {
    let id = UUID()
    let promptID: UUID
    let promptTitle: String
    let template: PromptTemplate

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
    @State private var hasAttemptedCopy = false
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

    private var isComplete: Bool {
        missingFields.isEmpty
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
            guard !Task.isCancelled, focusedField == nil else { return }
            focusedField = request.template.fields.first.flatMap(focusTarget)
        }
        .task(id: pendingFocus) { @MainActor in
            guard let pendingFocus else { return }
            await Task.yield()
            guard !Task.isCancelled, self.pendingFocus == pendingFocus else { return }
            focusedField = pendingFocus
            self.pendingFocus = nil
        }
    }

    private var sheetContent: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 8) {
                Label {
                    Text(usesChinese ? "填写变量" : "Fill Variables")
                } icon: {
                    Image(systemName: "curlybraces")
                }
                .font(.title2.weight(.semibold))

                Text(
                    usesChinese
                        ? "完成“\(request.promptTitle)”中的变量，然后复制最终提示词。"
                        : "Complete the variables in “\(request.promptTitle)”, then copy the finished prompt."
                )
                .foregroundStyle(.secondary)
            }

            variableFields

            preview(minHeight: 90, maxHeight: 180)

            validationMessage

            Divider()

            HStack(spacing: 12) {
                Spacer()
                Button(usesChinese ? "取消" : "Cancel", action: onCancel)

                Button {
                    submit()
                } label: {
                    Label {
                        Text(usesChinese ? "复制提示词" : "Copy Prompt")
                    } icon: {
                        Image(systemName: "doc.on.doc")
                    }
                }
                .buttonStyle(.borderedProminent)
                .focused($isCopyFocused)
            }
        }
        .padding(24)
        .frame(width: 600)
        .frame(minHeight: 440)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var compactContent: some View {
        VStack(spacing: 8) {
            compactHeader

            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        fieldStack
                        preview(minHeight: 78, maxHeight: nil)
                    }
                    .padding(12)
                    .disabled(didCopy)
                }
                .background(Color(nsColor: .controlBackgroundColor), in: .rect(cornerRadius: 14))
                .clipShape(.rect(cornerRadius: 14))
                .onChange(of: focusedField) { _, field in
                    if let field { proxy.scrollTo(field) }
                }
            }

            compactFooter
        }
        .accessibilityIdentifier("quick-fill")
    }

    private var compactHeader: some View {
        HStack(spacing: 10) {
            Button(action: onCancel) {
                Label("Back", systemImage: "chevron.left")
                    .frame(minHeight: 32)
            }
            .help("Back to Quick Search")
            .accessibilityLabel("Back to Quick Search")
            .accessibilityIdentifier("quick-fill-back")
            .disabled(didCopy)

            VStack(alignment: .leading, spacing: 2) {
                Text("Fill Variables")
                    .font(.system(size: 15, weight: .semibold))
                Text(request.promptTitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .modifier(QuickSearchChrome(usesNativePopoverSurface: usesNativePopoverSurface))
    }

    private var compactFooter: some View {
        VStack(alignment: .leading, spacing: 4) {
            if hasAttemptedCopy, !isComplete {
                validationMessage
            } else if let copyError {
                Label(copyError, systemImage: "exclamationmark.circle")
                    .foregroundStyle(.red)
                    .font(.caption)
                    .accessibilityIdentifier("quick-copy-error")
            }
            HStack(spacing: 8) {
                if didCopy {
                    Spacer(minLength: 0)
                    QuickSearchCopyConfirmation()
                } else {
                    Text("Tab to Move · ↩ Copy · Esc Back")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    Button(action: submit) {
                        Label("Copy Prompt", systemImage: "doc.on.doc")
                            .frame(minHeight: 24)
                    }
                    .buttonStyle(.borderedProminent)
                    .focused($isCopyFocused)
                    .accessibilityIdentifier("quick-fill-copy")
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .frame(minHeight: 44)
        .modifier(QuickSearchChrome(usesNativePopoverSurface: usesNativePopoverSurface))
    }

    private var variableFields: some View {
        ScrollViewReader { proxy in
            ScrollView { fieldStack }
                .frame(minHeight: 80, maxHeight: 210)
                .onChange(of: focusedField) { _, field in
                    if let field { proxy.scrollTo(field) }
                }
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
        .padding(.vertical, 2)
    }

    private func valueField(_ field: PromptTemplateVariable) -> some View {
        let target = TemplateFieldFocus(variableID: field.id, itemID: nil)
        return VStack(alignment: .leading, spacing: 8) {
            Text(field.name)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)

            TextField(
                presentation == .compact ? LocalizedStringKey("Enter a value") : LocalizedStringKey(usesChinese ? "输入\(field.name)" : "Enter \(field.name)"),
                text: binding(for: field.name)
            )
            .textFieldStyle(.roundedBorder)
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
                if presentation == .compact {
                    Text("Repeatable").font(.caption2).foregroundStyle(.secondary)
                } else {
                    Text(usesChinese ? "可重复" : "Repeatable").font(.caption2).foregroundStyle(.secondary)
                }
                Spacer()
                Text("\(items.count)/\(PromptTemplate.maximumRepeatableValueCount)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                if presentation == .sheet { addButton(for: field, count: items.count) }
            }

            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                let target = TemplateFieldFocus(variableID: field.id, itemID: item.id)
                HStack(spacing: 6) {
                    TextField(
                        itemLabel(at: index),
                        text: repeatableBinding(for: field.name, itemID: item.id)
                    )
                    .textFieldStyle(.roundedBorder)
                    .focused($focusedField, equals: target)
                    .accessibilityLabel(itemAccessibilityLabel(for: field, at: index))
                    .accessibilityIdentifier("quick-fill-field-\(field.id)-\(index + 1)")

                    if items.count > 1 {
                        Button {
                            removeRepeatableValue(for: field, itemID: item.id)
                        } label: {
                            Image(systemName: "minus.circle")
                                .frame(minWidth: presentation == .compact ? 32 : nil, minHeight: presentation == .compact ? 32 : nil)
                        }
                        .buttonStyle(.borderless)
                        .help(presentation == .compact ? LocalizedStringKey("Remove Item \(index + 1)") : LocalizedStringKey(usesChinese ? "移除这一项" : "Remove Item"))
                        .accessibilityLabel(removeAccessibilityLabel(for: field, at: index))
                        .accessibilityIdentifier("quick-fill-remove-\(field.id)-\(index + 1)")
                    }
                }
                .id(target)
            }

            if presentation == .compact { addButton(for: field, count: items.count) }
        }
    }

    private func itemLabel(at index: Int) -> LocalizedStringKey {
        if presentation == .compact { return "Item \(index + 1)" }
        return LocalizedStringKey(usesChinese ? "第 \(index + 1) 项" : "Item \(index + 1)")
    }

    private func itemAccessibilityLabel(for field: PromptTemplateVariable, at index: Int) -> LocalizedStringKey {
        if presentation == .compact { return "\(field.name), item \(index + 1)" }
        return LocalizedStringKey(usesChinese ? "\(field.name)，第 \(index + 1) 项" : "\(field.name), item \(index + 1)")
    }

    private func removeAccessibilityLabel(for field: PromptTemplateVariable, at index: Int) -> LocalizedStringKey {
        if presentation == .compact { return "Remove Item \(index + 1)" }
        return LocalizedStringKey(usesChinese ? "移除\(field.name)的第 \(index + 1) 项" : "Remove item \(index + 1) from \(field.name)")
    }

    private func addButton(for field: PromptTemplateVariable, count: Int) -> some View {
        Button {
            addRepeatableValue(for: field)
        } label: {
            if presentation == .compact {
                Label("Add Item", systemImage: "plus")
                    .frame(minHeight: 32)
            } else {
                Image(systemName: "plus.circle.fill")
            }
        }
        .buttonStyle(.borderless)
        .disabled(count >= PromptTemplate.maximumRepeatableValueCount)
        .help(presentation == .compact ? LocalizedStringKey("Add Item") : LocalizedStringKey(usesChinese ? "添加一项" : "Add Item"))
        .accessibilityLabel(presentation == .compact ? LocalizedStringKey("Add Item") : LocalizedStringKey(usesChinese ? "为\(field.name)添加一项" : "Add an item to \(field.name)"))
        .accessibilityIdentifier("quick-fill-add-\(field.id)")
    }

    private func preview(minHeight: CGFloat, maxHeight: CGFloat?) -> some View {
        GroupBox {
            Group {
                if let maxHeight {
                    ScrollView { previewText }
                        .frame(minHeight: minHeight, maxHeight: maxHeight)
                } else {
                    previewText
                        .frame(minHeight: minHeight, alignment: .topLeading)
                }
            }
            .background(Color(nsColor: .textBackgroundColor), in: .rect(cornerRadius: 10))
        } label: {
            Label {
                if presentation == .compact { Text("Live Preview") }
                else { Text(usesChinese ? "实时预览" : "Live Preview") }
            } icon: {
                Image(systemName: "doc.text")
            }
        }
        .accessibilityIdentifier("quick-fill-preview")
    }

    private var previewText: some View {
        Text(renderedPrompt)
            .font(.system(size: 13))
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
        if presentation == .compact {
            if field.isRepeatable {
                let values = repeatableValues[field.name, default: []]
                if values.allSatisfy({ $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
                    return "Enter at least one item for “\(field.name)”."
                }
                return "Fill or remove each item for “\(field.name)”."
            }
            return "Enter a value for “\(field.name)”."
        }
        return LocalizedStringKey(usesChinese ? "请填写“\(field.name)”。" : "Enter a value for “\(field.name)”.")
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
            if !event.isARepeat { onCancel() }
            return true
        case .enter:
            guard !event.isARepeat, !didCopy else { return true }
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
        guard !didCopy else { return }
        guard isComplete else {
            hasAttemptedCopy = true
            focusedField = firstMissingFocusTarget
            return
        }
        hasAttemptedCopy = false
        _ = onCopy(renderedPrompt)
    }
}

private struct RepeatableItem {
    let id = UUID()
    var value = ""
}

private struct TemplateFieldFocus: Hashable {
    let variableID: String
    let itemID: UUID?
}
