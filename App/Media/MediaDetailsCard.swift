import SwiftUI

struct MediaDetailsOverlay<Panel: View>: ViewModifier {
    @Binding var isPresented: Bool
    @ViewBuilder var panel: (@escaping () -> Void) -> Panel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content.overlay {
            if isPresented {
                GeometryReader { geometry in
                    let wide = geometry.size.width >= 720
                    let height = min(wide ? 660 : 490, geometry.size.height * (wide ? 0.8 : 0.61))
                    panel { isPresented = false }
                        .frame(width: min(wide ? 540 : 450, geometry.size.width - 32), height: height)
                        .tint(.white)
                        .glassEffect(.regular,in:.rect(cornerRadius:28))
                        .contentShape(.rect(cornerRadius: 28))
                        .padding(.trailing, wide ? 34 : 0)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: wide ? .trailing : .center)
                }
                .transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: isPresented)
    }
}

struct MediaDetailsCard<Rows: View>: View {
    let title: String
    let identifier: String
    let scrollIdentifier: String
    var closeTitle = "Done"
    let close: () -> Void
    @ViewBuilder var rows: () -> Rows
    #if os(tvOS)
    @FocusState private var closeFocused: Bool
    #endif

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(title).font(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                Button(closeTitle, systemImage: "xmark", action: close)
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    #if os(tvOS)
                    .focused($closeFocused)
                    #else
                    .frame(minWidth: 44, minHeight: 44)
                    #endif
            }
            .padding(.horizontal, 22)
            #if os(tvOS)
            .padding(.vertical, 18)
            #else
            .padding(.vertical, 8)
            #endif
            Divider().padding(.horizontal, 22)
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    rows()
                }
                .font(.callout)
                .padding(22)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .accessibilityIdentifier(scrollIdentifier)
            #if os(tvOS)
            .focusable()
            #endif
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(identifier)
        .accessibilityAction(.escape, close)
        #if os(tvOS)
        .task { closeFocused = true }
        #endif
    }
}

struct MediaDetailsSection<Content: View>: View {
    let title: String
    @ViewBuilder let content: () -> Content

    init(_ title: String, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                .accessibilityAddTraits(.isHeader)
            content()
        }
    }
}
