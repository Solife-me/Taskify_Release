#if canImport(SwiftUI)
import SwiftUI

public struct ExpandableChatMessage<Content: View, Footer: View>: View {
    private let content: Content
    private let footer: Footer
    private let foregroundColor: Color
    #if os(watchOS)
    private let previewHeight: CGFloat = 130
    private let toggleHeight: CGFloat = 24
    private let toggleHitHeight: CGFloat = 34
    private let fadeHeight: CGFloat = 18
    private let toggleFont = Font.caption
    #else
    private let previewHeight: CGFloat = 420
    private let toggleHeight: CGFloat = 26
    private let toggleHitHeight: CGFloat = 44
    private let fadeHeight: CGFloat = 24
    private let toggleFont = Font.subheadline
    #endif
    @State private var isLong = false
    @State private var isExpanded = false

    public init(
        foregroundColor: Color,
        @ViewBuilder content: () -> Content,
        @ViewBuilder footer: () -> Footer = { EmptyView() }
    ) {
        self.foregroundColor = foregroundColor
        self.content = content()
        self.footer = footer()
    }

    public var body: some View {
        // Measure the complete Markdown at the bubble's width, even while the preview is clipped.
        let text = content
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: Bool.self) { geometry in
                geometry.size.height > previewHeight + toggleHeight
            } action: { exceedsPreview in
                isLong = exceedsPreview
            }

        VStack(alignment: .leading, spacing: 0) {
            if isLong && !isExpanded {
                text
                    .frame(height: previewHeight, alignment: .top)
                    .contentShape(Rectangle())
                    .mask {
                        VStack(spacing: 0) {
                            Color.black
                            LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom)
                                .frame(height: min(fadeHeight, previewHeight / 6))
                        }
                    }
            } else {
                // Reserve the collapsed height on the first layout so lazy rows don't jump.
                text
                    .frame(maxHeight: isExpanded ? nil : previewHeight + toggleHeight, alignment: .top)

                footer
            }

            if isLong {
                Button {
                    // Reveal the continuation below the reader instead of following the new bottom.
                    var transaction = Transaction()
                    if #available(iOS 18.0, macOS 15.0, watchOS 11.0, *), !isExpanded {
                        transaction.scrollContentOffsetAdjustmentBehavior = .disabled
                    }
                    withTransaction(transaction) { isExpanded.toggle() }
                } label: {
                    Text(isExpanded ? "Show less" : "Show more")
                        .font(toggleFont.weight(.semibold))
                        .foregroundStyle(foregroundColor)
                        .frame(minHeight: toggleHeight)
                        // Keep the inline label compact and extend its hit area beyond the text.
                        .contentShape(Rectangle().inset(by: -(toggleHitHeight - toggleHeight) / 2))
                }
                .buttonStyle(.plain)
            }
        }
    }
}
#endif
