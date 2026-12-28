import IOSurface
import Metal
import MetalKit
import QuartzCore
import SwiftUI
import UIKit

struct MetalFramebufferView: UIViewRepresentable {
    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> MTKView {
        let view = MTKView(frame: .zero, device: MTLCreateSystemDefaultDevice())
        view.preferredFramesPerSecond = 30
        view.isPaused = true
        view.enableSetNeedsDisplay = false
        view.framebufferOnly = false
        view.autoResizeDrawable = false
        view.colorPixelFormat = .bgra8Unorm
        view.clearColor = MTLClearColor(red: 0.0, green: 0.0, blue: 0.0, alpha: 1.0)
        view.backgroundColor = .black
        view.contentMode = .scaleAspectFit
        context.coordinator.attach(to: view)
        return view
    }

    func updateUIView(_ uiView: MTKView, context: Context) {
        uiView.preferredFramesPerSecond = 30
        uiView.isPaused = true
        context.coordinator.refreshDrawableSize(on: uiView)
    }

    final class Coordinator: NSObject {
        private final class DisplayLinkTarget {
            weak var coordinator: Coordinator?

            init(_ coordinator: Coordinator) {
                self.coordinator = coordinator
            }

            @objc func renderFrame(_ link: CADisplayLink) {
                coordinator?.renderFrame(link)
            }
        }

        private weak var view: MTKView?
        private var displayLink: CADisplayLink?
        private var displayLinkTarget: DisplayLinkTarget?
        private var surfaceTexture: MTLTexture?
        private var boundSurface: IOSurface?
        private var commandQueue: MTLCommandQueue?
        private var configuredSize: CGSize = .zero

        func attach(to view: MTKView) {
            self.view = view
            if let device = view.device {
                commandQueue = device.makeCommandQueue()
            }
            refreshDrawableSize(on: view)

            let target = DisplayLinkTarget(self)
            let link = CADisplayLink(target: target, selector: #selector(DisplayLinkTarget.renderFrame(_:)))
            link.preferredFramesPerSecond = 30
            link.add(to: .main, forMode: .common)
            displayLinkTarget = target
            displayLink = link
        }

        func refreshDrawableSize(on view: MTKView) {
            let width: Int
            let height: Int
            if let surface = QEMUBridge.shared().framebufferSurface {
                width = Int(IOSurfaceGetWidth(surface))
                height = Int(IOSurfaceGetHeight(surface))
            } else {
                width = 1280
                height = 720
            }
            let targetSize = CGSize(width: width, height: height)
            guard targetSize != configuredSize else { return }
            configuredSize = targetSize
            view.drawableSize = targetSize
        }

        deinit {
            displayLink?.invalidate()
            displayLinkTarget = nil
        }

        @objc func renderFrame(_ link: CADisplayLink) {
            guard let view = view,
                  let device = view.device,
                  QEMUBridge.shared().consumeDirtyFrame(),
                  let surface = QEMUBridge.shared().framebufferSurface else { return }

            refreshDrawableSize(on: view)

            if surfaceTexture == nil || boundSurface !== surface {
                let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                    pixelFormat: .bgra8Unorm,
                    width: Int(IOSurfaceGetWidth(surface)),
                    height: Int(IOSurfaceGetHeight(surface)),
                    mipmapped: false)
                descriptor.usage = .shaderRead
                // IOSurface-backed textures automatically use shared unified memory.
                guard let texture = device.makeTexture(
                    descriptor: descriptor,
                    iosurface: surface,
                    plane: 0) else { return }
                surfaceTexture = texture
                boundSurface = surface
            }

            guard let sourceTexture = surfaceTexture,
                  let queue = commandQueue ?? device.makeCommandQueue(),
                  let commandBuffer = queue.makeCommandBuffer(),
                  let drawable = view.currentDrawable,
                  let blitEncoder = commandBuffer.makeBlitCommandEncoder() else { return }
            commandQueue = queue

            blitEncoder.copy(
                from: sourceTexture,
                sourceSlice: 0,
                sourceLevel: 0,
                sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                sourceSize: MTLSize(width: sourceTexture.width, height: sourceTexture.height, depth: 1),
                to: drawable.texture,
                destinationSlice: 0,
                destinationLevel: 0,
                destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
            blitEncoder.endEncoding()
            commandBuffer.present(drawable)
            commandBuffer.commit()
        }
    }
}
