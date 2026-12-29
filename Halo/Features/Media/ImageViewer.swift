import SwiftUI

/// Full-screen zoomable image viewer.
struct ImageViewer: View {
    let item: MediaItem
    @Environment(\.dismiss) private var dismiss
    @State private var saveMessage: String?
    @State private var saving = false
    @State private var viewport: CGSize = .zero
    @State private var scale: CGFloat = 1
    @State private var lastScale: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var dragOffset: CGSize = .zero

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
                .opacity(1 - min(0.6, abs(dragOffset.height) / 400))
            if let img = MediaStore.image(for: item) {
                Image(platformImage: img)
                    .resizable()
                    .scaledToFit()
                    .scaleEffect(scale)
                    .offset(x: offset.width + dragOffset.width, y: offset.height + dragOffset.height)
                    .gesture(
                        MagnifyGesture()
                            .onChanged { v in scale = max(1, min(6, lastScale * v.magnification)) }
                            .onEnded { _ in
                                lastScale = scale
                                withAnimation(Motion.smooth) { offset = bounded(offset, image: img.size) }
                            }
                    )
                    .simultaneousGesture(
                        DragGesture()
                            .onChanged { v in dragOffset = v.translation }
                            .onEnded { v in
                                if scale <= 1.01 && abs(v.translation.height) > 140 { dismiss(); return }
                                if scale > 1.01 { offset.width += v.translation.width; offset.height += v.translation.height }
                                withAnimation(Motion.smooth) {
                                    offset = bounded(offset, image: img.size)
                                    dragOffset = .zero
                                }
                            }
                    )
                    .onTapGesture(count: 2) {
                        withAnimation(Motion.smooth) {
                            scale = scale > 1 ? 1 : 2.5
                            lastScale = scale
                            if scale == 1 { offset = .zero }
                        }
                    }
                VStack {
                    HStack {
                        Button { dismiss() } label: { Image(systemName: "xmark").font(.body.weight(.semibold)).frame(width: 40, height: 40) }
                            .buttonStyle(.haloGlass).buttonBorderShape(.circle)
                        Spacer()
                        ShareLink(item: Image(platformImage: img), preview: SharePreview(item.prompt ?? "Image", image: Image(platformImage: img))) {
                            Image(systemName: "square.and.arrow.up").font(.body.weight(.semibold)).frame(width: 40, height: 40)
                        }
                        .buttonStyle(.haloGlass).buttonBorderShape(.circle)
                        Button {
                            saving = true
                            Task {
                                saveMessage = await ImageSaver.save(img, item: item)
                                saving = false
                            }
                        } label: { Image(systemName: "arrow.down.to.line").font(.body.weight(.semibold)).frame(width: 40, height: 40) }
                            .buttonStyle(.haloGlass).buttonBorderShape(.circle)
                            .disabled(saving)
                            .accessibilityLabel(ImageSaver.actionTitle)
                    }
                    .padding(.horizontal, 16)
                    if let saveMessage {
                        Text(saveMessage)
                            .font(.subheadline.weight(.medium))
                            .multilineTextAlignment(.center)
                            .padding(14)
                            .glassCard(cornerRadius: 18)
                            .padding(.horizontal)
                            .task(id: saveMessage) {
                                try? await Task.sleep(for: .seconds(3))
                                if !Task.isCancelled { self.saveMessage = nil }
                            }
                    }
                    Spacer()
                    if let prompt = item.prompt, prompt != "Figure" {
                        Text(prompt)
                            .font(.footnote)
                            .foregroundStyle(Theme.textSecondary)
                            .lineLimit(4)
                            .padding(14)
                            .glassCard(cornerRadius: 18)
                            .padding(16)
                    }
                }
                .opacity(scale > 1.01 ? 0 : 1)
                .animation(Motion.gentle, value: scale)
            } else {
                ContentUnavailableView {
                    Label("Image unavailable", systemImage: "photo")
                } actions: {
                    Button("Close") { dismiss() }
                }
            }
        }
        .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
            viewport = size
            offset = .zero
        }
        .statusBarHidden()
    }

    /// Keep a zoomed image reachable, even after a long drag or pinching back out.
    private func bounded(_ proposed: CGSize, image: CGSize) -> CGSize {
        guard image.width > 0, image.height > 0, viewport.width > 0, viewport.height > 0 else { return .zero }
        let fit = min(viewport.width / image.width, viewport.height / image.height)
        let x = max(0, (image.width * fit * scale - viewport.width) / 2)
        let y = max(0, (image.height * fit * scale - viewport.height) / 2)
        return CGSize(width: min(x, max(-x, proposed.width)), height: min(y, max(-y, proposed.height)))
    }
}
