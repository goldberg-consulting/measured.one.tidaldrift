import SwiftUI
import MetalKit
import CoreImage

final class FrameStore {
    private let lock = NSLock()
    private var frame: CVPixelBuffer?
    private var revision = 0
    func push(_ next: CVPixelBuffer) {
        lock.withLock { frame = next; revision &+= 1 }
    }
    func latest() -> (CVPixelBuffer?, Int) { lock.withLock { (frame, revision) } }
}

struct MacScreen: UIViewRepresentable {
    let stream: Stream
    let toggleKeyboard: () -> Void
    func makeUIView(context: Context) -> Display {
        Display(stream, toggleKeyboard: toggleKeyboard)
    }
    func updateUIView(_ view: Display, context: Context) {}

    final class Display: MTKView, MTKViewDelegate {
        let stream: Stream
        private let graphics: CIContext
        private let commands: MTLCommandQueue
        private var shown = -1
        private var picture = CGRect.zero
        private let toggleKeyboard: () -> Void
        init(_ session: Stream, toggleKeyboard: @escaping () -> Void) {
            self.toggleKeyboard = toggleKeyboard
            let gpu = MTLCreateSystemDefaultDevice()!
            commands = gpu.makeCommandQueue()!
            graphics = CIContext(mtlCommandQueue: commands, options: [.cacheIntermediates: false])
            stream = session
            super.init(frame: .zero, device: gpu)
            framebufferOnly = false
            delegate = self
            let tap = UITapGestureRecognizer(target: self, action: #selector(clicked(_:)))
            let press = UILongPressGestureRecognizer(target: self, action: #selector(clicked(_:)))
            tap.require(toFail: press)
            addGestureRecognizer(tap)
            addGestureRecognizer(press)
            let keyboard = UITapGestureRecognizer(target: self, action: #selector(keyboardTapped))
            keyboard.numberOfTouchesRequired = 2
            tap.require(toFail: keyboard)
            addGestureRecognizer(keyboard)
        }
        required init(coder: NSCoder) { fatalError() }
        @objc private func keyboardTapped() {
            if stream.control { toggleKeyboard() }
        }
        @objc private func clicked(_ gesture: UIGestureRecognizer) {
            let right = gesture is UILongPressGestureRecognizer
            guard gesture.state == (right ? .began : .ended), stream.control else { return }
            let p = gesture.location(in: self)
            guard picture.contains(p) else { return }
            stream.click(CGPoint(x: (p.x - picture.minX) / picture.width,
                                 y: (p.y - picture.minY) / picture.height), right: right)
        }
        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) { shown = -1; picture = .zero }
        func draw(in view: MTKView) {
            let (frame, revision) = stream.frames.latest()
            guard revision != shown, let frame, bounds.width > 0, bounds.height > 0,
                  let surface = currentDrawable, let buffer = commands.makeCommandBuffer() else { return }
            let image = CIImage(cvPixelBuffer: frame)
            let size = drawableSize
            let scale = min(size.width / image.extent.width, size.height / image.extent.height)
            let scaled = image.transformed(by: .init(scaleX: scale, y: scale))
            let dx = (size.width - scaled.extent.width) / 2
            let dy = (size.height - scaled.extent.height) / 2
            let result = scaled.transformed(by: .init(translationX: dx, y: dy))
                .composited(over: CIImage(color: .black))
            graphics.render(result, to: surface.texture, commandBuffer: buffer,
                            bounds: CGRect(origin: .zero, size: size), colorSpace: CGColorSpaceCreateDeviceRGB())
            buffer.present(surface)
            buffer.commit()
            picture = bounds.insetBy(dx: dx * bounds.width / size.width, dy: dy * bounds.height / size.height)
            shown = revision
        }
    }
}
