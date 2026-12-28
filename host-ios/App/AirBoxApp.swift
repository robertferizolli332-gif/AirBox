import AVKit
import SwiftUI
import UIKit
import UniformTypeIdentifiers

private enum AirBoxHIDType {
    static let move: UInt8 = 0
    static let select: UInt8 = 1
    static let menu: UInt8 = 2
    static let home: UInt8 = 3
    static let playPause: UInt8 = 4
}

struct AirPlayPickerButton: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView(frame: .zero)
        picker.prioritizesVideoDevices = true
        picker.tintColor = .white
        picker.activeTintColor = .systemBlue
        picker.backgroundColor = .clear
        return picker
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {
        uiView.prioritizesVideoDevices = true
        uiView.tintColor = .white
        uiView.activeTintColor = .systemBlue
        uiView.backgroundColor = .clear
    }
}

@main
struct AirBoxApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        _ = ExternalDisplayManager.shared
        return true
    }
}

final class ExternalDisplayManager: NSObject, ObservableObject {
    static let shared = ExternalDisplayManager()

    @Published private(set) var isExternalDisplayConnected = false
    private var externalWindow: UIWindow?

    override init() {
        super.init()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleSceneWillConnect(_:)),
            name: UIScene.willConnectNotification,
            object: nil)
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleSceneDidDisconnect(_:)),
            name: UIScene.didDisconnectNotification,
            object: nil)
        DispatchQueue.main.async { [weak self] in
            self?.syncConnectedScenes()
        }
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func handleSceneWillConnect(_ notification: Notification) {
        guard let scene = notification.object as? UIScene else { return }
        DispatchQueue.main.async { [weak self] in
            self?.attachExternalScene(scene)
        }
    }

    @objc private func handleSceneDidDisconnect(_ notification: Notification) {
        guard let scene = notification.object as? UIScene else { return }
        DispatchQueue.main.async { [weak self] in
            self?.detachExternalScene(scene)
        }
    }

    private func syncConnectedScenes() {
        for scene in UIApplication.shared.connectedScenes
            where scene.session.configuration.role == UISceneSession.Role.windowExternalDisplayNonInteractive {
            attachExternalScene(scene)
        }
    }

    private func attachExternalScene(_ scene: UIScene) {
        guard let windowScene = scene as? UIWindowScene,
              windowScene.session.configuration.role == UISceneSession.Role.windowExternalDisplayNonInteractive,
              externalWindow == nil else { return }

        let window = UIWindow(windowScene: windowScene)
        let hostController = UIHostingController(rootView: MetalFramebufferView().ignoresSafeArea())
        hostController.view.backgroundColor = .black
        window.rootViewController = hostController
        window.frame = windowScene.screen.bounds
        window.isHidden = false
        externalWindow = window
        isExternalDisplayConnected = true
    }

    private func detachExternalScene(_ scene: UIScene) {
        guard let windowScene = scene as? UIWindowScene,
              externalWindow?.windowScene === windowScene else { return }
        externalWindow?.isHidden = true
        externalWindow?.rootViewController = nil
        externalWindow = nil
        isExternalDisplayConnected = false
    }
}

struct SiriRemoteView: View {
    @State private var lastTrackpadLocation: CGPoint?

    var body: some View {
        VStack(spacing: 16) {
            ZStack(alignment: .top) {
                RoundedRectangle(cornerRadius: 24)
                    .fill(Color.white.opacity(0.10))
                    .overlay(
                        RoundedRectangle(cornerRadius: 24)
                            .stroke(Color.white.opacity(0.22), lineWidth: 1)
                    )
                VStack(spacing: 6) {
                    HStack {
                        Text("Siri Remote")
                            .font(.caption.weight(.semibold))
                        Spacer()
                        AirPlayPickerButton()
                            .frame(width: 32, height: 32)
                    }
                    Spacer()
                    Text("Swipe to navigate  •  Tap to select")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
                .padding()
            }
            .frame(height: 150)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 1)
                    .onChanged { value in
                        let origin = lastTrackpadLocation ?? value.startLocation
                        let dx = value.location.x - origin.x
                        let dy = value.location.y - origin.y
                        lastTrackpadLocation = value.location
                        QEMUBridge.shared().sendHIDEvent(
                            type: AirBoxHIDType.move,
                            dx: clampedAxis(dx),
                            dy: clampedAxis(dy),
                            buttons: 0)
                    }
                    .onEnded { value in
                        lastTrackpadLocation = nil
                        QEMUBridge.shared().sendHIDEvent(
                            type: AirBoxHIDType.move,
                            dx: clampedAxis(value.translation.width),
                            dy: clampedAxis(value.translation.height),
                            buttons: 0)
                    }
            )
            .simultaneousGesture(
                TapGesture()
                    .onEnded {
                        QEMUBridge.shared().sendHIDEvent(
                            type: AirBoxHIDType.select,
                            dx: 0,
                            dy: 0,
                            buttons: 1)
                    }
            )

            HStack(spacing: 22) {
                remoteButton(title: "Back", systemImage: "arrow.left.circle.fill", type: AirBoxHIDType.menu)
                remoteButton(title: "Home", systemImage: "house.circle.fill", type: AirBoxHIDType.home)
                remoteButton(title: "Play/Pause", systemImage: "playpause.fill", type: AirBoxHIDType.playPause)
            }
        }
    }

    private func clampedAxis(_ value: CGFloat) -> Int16 {
        Int16(max(-127, min(127, Int(value.rounded()))))
    }

    private func remoteButton(title: String, systemImage: String, type: UInt8) -> some View {
        Button {
            QEMUBridge.shared().sendHIDEvent(type: type, dx: 0, dy: 0, buttons: 1)
        } label: {
            VStack(spacing: 6) {
                Image(systemName: systemImage)
                    .font(.system(size: 30))
                    .frame(width: 66, height: 66)
                    .background(Circle().fill(Color.white.opacity(0.14)))
                    .overlay(Circle().stroke(Color.white.opacity(0.25), lineWidth: 1))
                Text(title)
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
    }
}

struct ContentView: View {
    @ObservedObject private var displayManager = ExternalDisplayManager.shared
    @ObservedObject private var provisioner = FirmwareProvisioner.shared
    @State private var isIPSWImporterPresented = false
    @State private var isRootFSImporterPresented = false
    @State private var selectedIPSWURL: URL?
    @State private var selectedRootFSURL: URL?
    @State private var isSessionRunning = false
    @State private var selectedMemoryMB: UInt = 3072
    @State private var statusMessage = "Tap Auto-Download & Boot tvOS or import your own IPSW."

    private var bundledRootFSPath: String? {
        Bundle.main.path(forResource: "alpine-rootfs", ofType: "tar.gz")
    }

    var body: some View {
        VStack(spacing: 18) {
            HStack(spacing: 12) {
                Text("AirBox")
                    .font(.largeTitle.bold())
                Spacer()
                Text(displayManager.isExternalDisplayConnected
                     ? "TV Connected (720p@30)" : "iPhone Preview")
                    .font(.caption.weight(.semibold))
                    .foregroundColor(displayManager.isExternalDisplayConnected ? .green : .secondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Color.white.opacity(0.08))
                    .clipShape(Capsule())
                AirPlayPickerButton()
                    .frame(width: 36, height: 36)
                    .accessibilityLabel("AirPlay")
            }

            if !isSessionRunning {
                VStack(spacing: 6) {
                    Text("VM RAM")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Picker("VM RAM", selection: $selectedMemoryMB) {
                        Text("2 GB").tag(2048)
                        Text("3 GB").tag(3072)
                        Text("4 GB").tag(4096)
                    }
                    .pickerStyle(.segmented)
                    .disabled(provisioner.isBusy)
                }
            }

            if displayManager.isExternalDisplayConnected {
                SiriRemoteView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                Text("Projecting full-screen to your TV. Use the Siri Remote above.")
                    .font(.footnote)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
            } else {
                MetalFramebufferView()
                    .aspectRatio(16 / 9, contentMode: .fit)
                    .frame(maxWidth: .infinity)
                    .background(Color.black)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12)
                            .stroke(Color.white.opacity(0.18), lineWidth: 1)
                    )

                VStack(spacing: 10) {
                    Button {
                        provisioner.autoProvisionAndBoot(memoryMB: selectedMemoryMB)
                    } label: {
                        Label("Auto-Download & Boot tvOS", systemImage: "tv.and.hifispeaker.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(provisioner.isBusy)

                    if provisioner.isBusy || provisioner.progress > 0 {
                        ProgressView(value: provisioner.progress)
                            .progressViewStyle(.linear)
                        Text(provisioner.statusMessage)
                            .font(.caption2)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    HStack(spacing: 10) {
                        Button("Select IPSW") {
                            isIPSWImporterPresented = true
                        }
                        .buttonStyle(.bordered)

                        Button("Select RootFS") {
                            isRootFSImporterPresented = true
                        }
                        .buttonStyle(.bordered)

                        if isSessionRunning {
                            Button("Stop") {
                                stopSession()
                            }
                            .buttonStyle(.bordered)
                        } else {
                            Button("Boot tvOS") {
                                bootSession()
                            }
                            .buttonStyle(.bordered)
                            .disabled(selectedIPSWURL == nil)
                        }
                    }
                }

                Text(statusMessage)
                    .font(.footnote)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)

                SiriRemoteView()
                Spacer(minLength: 0)
            }
        }
        .padding()
        .background(Color.black.ignoresSafeArea())
        .foregroundColor(.white)
        .fileImporter(
            isPresented: $isIPSWImporterPresented,
            allowedContentTypes: [UTType(filenameExtension: "ipsw") ?? .item],
            allowsMultipleSelection: false) { result in
                handleImport(result) { url in
                    selectedIPSWURL?.stopAccessingSecurityScopedResource()
                    selectedIPSWURL = url
                    statusMessage = "Selected \(url.lastPathComponent)"
                }
            }
        .fileImporter(
            isPresented: $isRootFSImporterPresented,
            allowedContentTypes: [.archive, .data],
            allowsMultipleSelection: false) { result in
                handleImport(result) { url in
                    selectedRootFSURL?.stopAccessingSecurityScopedResource()
                    selectedRootFSURL = url
                    statusMessage = "RootFS: \(url.lastPathComponent)"
                }
            }
        .onChange(of: provisioner.statusMessage) { message in
            if message.hasPrefix("Booting tvOS from") {
                isSessionRunning = true
            }
        }
        .onAppear {
            provisioner.refreshManifest()
        }
        .onDisappear {
            releaseSecurityScopes()
        }
    }

    private func handleImport(_ result: Result<[URL], Error>, onSuccess: (URL) -> Void) {
        switch result {
        case .success(let urls):
            guard let url = urls.first else {
                statusMessage = "No file was selected."
                return
            }
            if url.startAccessingSecurityScopedResource() {
                onSuccess(url)
            } else {
                statusMessage = "Unable to access \(url.lastPathComponent)"
            }
        case .failure(let error):
            statusMessage = "Import failed: \(error.localizedDescription)"
        }
    }

    private func bootSession() {
        guard let ipswURL = selectedIPSWURL else { return }
        let rootfs = selectedRootFSURL?.path ?? bundledRootFSPath ?? ""
        statusMessage = "Booting \(ipswURL.lastPathComponent) at 30 FPS..."
        isSessionRunning = true
        QEMUBridge.shared().startVM(ipswPath: ipswURL.path,
                                   rootfsPath: rootfs,
                                   memoryMB: selectedMemoryMB)
    }

    private func stopSession() {
        QEMUBridge.shared().stopVM()
        isSessionRunning = false
        releaseSecurityScopes()
        statusMessage = "Session stopped. Import an IPSW to boot again."
    }

    private func releaseSecurityScopes() {
        selectedIPSWURL?.stopAccessingSecurityScopedResource()
        selectedRootFSURL?.stopAccessingSecurityScopedResource()
    }
}
