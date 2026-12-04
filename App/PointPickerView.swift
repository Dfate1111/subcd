import SwiftUI
import PhotosUI
import UIKit

/// 对着游戏截图点三下，把奥义点的位置直接量出来。
///
/// 为什么要有这个：那个在后台读取屏幕的采集扩展，其画面坐标和游戏画面之间隔着缩放、旋转，
/// 屏幕分辨率又各不相同，写死的坐标永远会差几像素。而在截图上是人眼直接点的，误差为零。
///
/// 只需要三个点：
/// 1. 左方第 1 颗（最靠中间的那颗）
/// 2. 左方第 4 颗（用来算相邻间距）
/// 3. 右方第 1 颗（最靠右的那颗）
struct PointPickerView: View {

    @Binding var config: CDConfig
    var onApply: () -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var item: PhotosPickerItem?
    @State private var image: UIImage?
    @State private var points: [CGPoint] = []
    @State private var samples: [String] = []

    private let prompts = ["左方第 1 颗（最靠中间）",
                           "左方第 4 颗（最靠边）",
                           "右方第 1 颗（最靠右）"]

    var body: some View {
        NavigationView {
            VStack(spacing: 10) {
                PhotosPicker(selection: $item, matching: .images) {
                    Label(image == nil ? "选一张对局截图" : "换一张截图",
                          systemImage: "photo.on.rectangle")
                        .font(.subheadline)
                }
                .onChange(of: item) { _, newItem in load(newItem) }

                if let img = image {
                    GeometryReader { geo in
                        let aspect = img.size.width / max(1, img.size.height)
                        let bw = min(geo.size.width, geo.size.height * aspect)
                        let bh = bw / aspect
                        let ox = (geo.size.width - bw) / 2
                        let oy = (geo.size.height - bh) / 2

                        ZStack(alignment: .topLeading) {
                            Image(uiImage: img)
                                .resizable()
                                .frame(width: bw, height: bh)
                                .offset(x: ox, y: oy)

                            ForEach(Array(points.enumerated()), id: \.offset) { i, p in
                                Circle()
                                    .stroke(Color.orange, lineWidth: 2)
                                    .background(Circle().fill(Color.orange.opacity(0.25)))
                                    .frame(width: 20, height: 20)
                                    .position(x: ox + p.x * bw, y: oy + p.y * bh)
                                Text("\(i + 1)")
                                    .font(.caption2.bold())
                                    .foregroundColor(.orange)
                                    .position(x: ox + p.x * bw + 16, y: oy + p.y * bh - 16)
                            }
                        }
                        .contentShape(Rectangle())
                        .gesture(DragGesture(minimumDistance: 0).onEnded { v in
                            let nx = (v.location.x - ox) / bw
                            let ny = (v.location.y - oy) / bh
                            guard nx >= 0, nx <= 1, ny >= 0, ny <= 1 else { return }
                            add(CGPoint(x: nx, y: ny))
                        })
                    }
                } else {
                    Spacer()
                    Text("选一张能看清血条下面那排点的截图")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                    Spacer()
                }

                VStack(alignment: .leading, spacing: 5) {
                    Text(points.count < prompts.count
                         ? "请点：\(prompts[points.count])"
                         : "三个点齐了，点右上角「应用」")
                        .font(.footnote)
                        .foregroundColor(.orange)
                    ForEach(Array(samples.enumerated()), id: \.offset) { i, s in
                        Text("\(i + 1)  \(s)")
                            .font(.caption.monospaced())
                            .foregroundColor(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                HStack {
                    Button("清空重取") {
                        points = []
                        samples = []
                    }
                    .font(.footnote)
                    Spacer()
                }
            }
            .padding()
            .navigationTitle("截图取点")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("应用") { apply() }
                        .disabled(points.count < 3)
                }
            }
        }
    }

    // MARK: - 取点

    private func add(_ p: CGPoint) {
        guard points.count < prompts.count else { return }
        points.append(p)
        if let img = image, let rgb = sample(img, at: p) {
            let y = (rgb.0 * 299 + rgb.1 * 587 + rgb.2 * 114) / 1000
            samples.append("x=\(String(format: "%.4f", p.x))  y=\(String(format: "%.4f", p.y))  "
                           + "RGB(\(rgb.0),\(rgb.1),\(rgb.2))  Y=\(y)")
        } else {
            samples.append("x=\(String(format: "%.4f", p.x))  y=\(String(format: "%.4f", p.y))")
        }
    }

    /// 读图片上某归一化位置的颜色。只取 1 像素，和运行时读点的口径一致。
    private func sample(_ img: UIImage, at p: CGPoint) -> (Int, Int, Int)? {
        guard let cg = img.cgImage else { return nil }
        let x = Int(p.x * CGFloat(cg.width))
        let y = Int(p.y * CGFloat(cg.height))
        guard x >= 0, y >= 0, x < cg.width, y < cg.height else { return nil }

        var buf = [UInt8](repeating: 0, count: 4)
        guard let ctx = CGContext(data: &buf, width: 1, height: 1, bitsPerComponent: 8,
                                  bytesPerRow: 4,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        ctx.draw(cg, in: CGRect(x: -x, y: y - cg.height + 1, width: cg.width, height: cg.height))
        return (Int(buf[0]), Int(buf[1]), Int(buf[2]))
    }

    private func load(_ newItem: PhotosPickerItem?) {
        guard let newItem else { return }
        points = []
        samples = []
        Task {
            guard let data = try? await newItem.loadTransferable(type: Data.self),
                  let raw = UIImage(data: data) else { return }
            await MainActor.run { image = upright(raw) }
        }
    }

    /// 相册里的图经常带 EXIF 方向，不先摆正的话点下去的坐标和像素对不上。
    private func upright(_ img: UIImage) -> UIImage {
        if img.imageOrientation == .up { return img }
        UIGraphicsBeginImageContextWithOptions(img.size, false, img.scale)
        img.draw(in: CGRect(origin: .zero, size: img.size))
        let out = UIGraphicsGetImageFromCurrentImageContext() ?? img
        UIGraphicsEndImageContext()
        return out
    }

    private func apply() {
        guard points.count >= 3 else { return }
        config.chakraX = points[0].x
        config.chakraY = points[0].y
        let step = abs(points[1].x - points[0].x) / 3.0
        config.chakraStepX = max(0.001, step)
        config.chakraRightX = points[2].x
        onApply()
        dismiss()
    }
}
