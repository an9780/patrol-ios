import SwiftUI
import UIKit

// MARK: - 照片条（多处复用）

struct PhotoStrip: View {
    private enum Source: String, Identifiable {
        case camera, library
        var id: String { rawValue }
    }

    @Binding var photos: [UIImage]
    @State private var photoSource: Source?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("现场照片").font(.system(size: 12)).foregroundColor(C.sub)
            if photos.isEmpty {
                HStack(spacing: 10) {
                    if UIImagePickerController.isSourceTypeAvailable(.camera) {
                        btn("拍照", "camera.fill") { photoSource = .camera }
                    }
                    btn("相册", "photo.on.rectangle") { photoSource = .library }
                }
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(Array(photos.enumerated()), id: \.offset) { idx, img in
                            ZStack(alignment: .topTrailing) {
                                Image(uiImage: img).resizable().scaledToFill()
                                    .frame(width: 86, height: 86)
                                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                Button { photos.remove(at: idx) } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .foregroundColor(.white)
                                        .background(Circle().fill(Color.black.opacity(0.5)))
                                }
                                .buttonStyle(.plain)
                                .offset(x: 4, y: -4)
                            }
                        }
                        Button {
                            photoSource = UIImagePickerController.isSourceTypeAvailable(.camera) ? .camera : .library
                        } label: {
                            Image(systemName: "camera.fill")
                                .font(.system(size: 20)).foregroundColor(C.blue)
                                .frame(width: 86, height: 86)
                                .background(C.cardBg, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(C.cardBorder, lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                    }
                }
                Text("共 \(photos.count) 张").font(.system(size: 11)).foregroundColor(C.sub)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(Color.white, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.black.opacity(0.045), lineWidth: 0.6)
        )
        .sheet(item: $photoSource) { source in
            CameraPicker(images: $photos, useCamera: source == .camera)
        }
    }

    private func btn(_ title: String, _ icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: icon).font(.system(size: 20))
                Text(title).font(.system(size: 11))
            }
            .frame(maxWidth: .infinity).padding(.vertical, 18)
            .background(C.cardBg, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(C.cardBorder, style: StrokeStyle(lineWidth: 1, dash: [4]))
            )
        }
        .buttonStyle(.plain)
    }
}


// MARK: - 指定角圆角（兼容 iOS 15）

struct RoundCorners: Shape {
    var corners: UIRectCorner
    var radius: CGFloat

    func path(in rect: CGRect) -> Path {
        let path = UIBezierPath(roundedRect: rect,
                                byRoundingCorners: corners,
                                cornerRadii: CGSize(width: radius, height: radius))
        return Path(path.cgPath)
    }
}
