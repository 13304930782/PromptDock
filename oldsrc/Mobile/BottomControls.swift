import SwiftUI

// Inset content floats independently. No full-width bar behind the controls.
struct LibraryDock: View {
    @Binding var query: String
    @FocusState.Binding var searching: Bool
    let create: () -> Void
    @Environment(\.accessibilityReduceTransparency) private var opaque
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        Group {
            #if compiler(>=6.2)
            if #available(iOS 26, *), !opaque {
                GlassEffectContainer(spacing: 8) { controls }
            } else { controls }
            #else
            controls
            #endif
        }
    }

    private var controls: some View {
        HStack(spacing: 12) {
            searchCapsule
            if searching {
                doneButton
            } else {
                addButton.accessibilityLabel(tr("新建提示词", "New Prompt"))
            }
        }
    }

    private var searchCapsule: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
            TextField(tr("搜索提示词", "Search Prompts"), text: $query)
                .textFieldStyle(.plain).focused($searching).submitLabel(.search).autocorrectionDisabled()
                .onSubmit { searching = false }
            if !query.isEmpty {
                Button { query = "" } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain).accessibilityLabel(tr("清除", "Clear"))
            }
        }
        .padding(.leading, 16).padding(.trailing, query.isEmpty ? 16 : 4)
        .frame(maxWidth: .infinity, minHeight: 50)
        .background { Capsule().fill(.clear).contentShape(Capsule()).onTapGesture { searching = true } }
        .modifier(FloatingCapsule(opaque: opaque, contrast: contrast))
    }

    @ViewBuilder private var doneButton: some View {
        let button = Button(tr("完成", "Done")) { searching = false }
            .controlSize(.large).buttonBorderShape(.capsule)
            .fixedSize(horizontal: true, vertical: false).frame(minWidth: 44, minHeight: 44)
        #if compiler(>=6.2)
        if #available(iOS 26, *), !opaque { button.buttonStyle(.glass) }
        else { button.buttonStyle(.bordered) }
        #else
        button.buttonStyle(.bordered)
        #endif
    }

    private var addButton: some View {
        Button(action: create) {
            Image(systemName: "plus").font(.system(size: 22, weight: .medium))
        }
        .buttonBorderShape(.circle).modifier(FloatingPrimary())
    }
}

private struct FloatingPrimary: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var opaque
    func body(content: Content) -> some View {
        Group {
            #if compiler(>=6.2)
            if #available(iOS 26, *), !opaque { content.buttonStyle(.glassProminent) }
            else { content.buttonStyle(.borderedProminent) }
            #else
            content.buttonStyle(.borderedProminent)
            #endif
        }
        .controlSize(.extraLarge).tint(.blue).frame(minWidth: 50, minHeight: 50)
    }
}

private struct FloatingCapsule: ViewModifier {
    let opaque: Bool
    let contrast: ColorSchemeContrast
    func body(content: Content) -> some View {
        Group {
            #if compiler(>=6.2)
            if #available(iOS 26, *), !opaque {
                content.glassEffect(.regular, in: Capsule())
            } else { fallback(content) }
            #else
            fallback(content)
            #endif
        }
        .overlay { if contrast == .increased { Capsule().stroke(.secondary).allowsHitTesting(false) } }
    }

    private func fallback(_ content: Content) -> some View {
        content.background(Color(uiColor: .secondarySystemBackground), in: Capsule())
            .overlay { Capsule().stroke(.quaternary).allowsHitTesting(false) }
    }
}

struct PromptBottomAction: View {
    var fill: Bool = false
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Label(fill ? tr("填写变量", "Fill Variables") : tr("复制提示词", "Copy Prompt"),
                  systemImage: fill ? "text.cursor" : "doc.on.doc")
                .font(.headline).frame(maxWidth: .infinity)
        }
        .buttonBorderShape(.capsule).modifier(FloatingPrimary())
    }
}

extension View {
    func promptBottomBar<Actions: View>(@ViewBuilder actions: () -> Actions) -> some View {
        safeAreaInset(edge: .bottom, spacing: 0) {
            actions().padding(.horizontal, 18).padding(.vertical, 10)
        }
    }
}
