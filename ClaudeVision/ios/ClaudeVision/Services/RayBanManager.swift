import Foundation
import Combine
import UIKit
import MWDATCore
import MWDATCamera

@MainActor
class RayBanManager: NSObject, ObservableObject, FrameSource {

    // MARK: - FrameSource Protocol

    @Published var latestFrame: Data?
    @Published var latestImage: UIImage?
    @Published private(set) var isRunning: Bool = false
    @Published private(set) var connectionStatus: FrameSourceStatus = .disconnected
    @Published var frameCount: Int = 0

    let sourceType: FrameSourceType = .rayBan

    // MARK: - State

    @Published var glassesName: String = "Not Connected"
    @Published var hasActiveDevice: Bool = false
    @Published var registrationState: String = "unregistered"
    @Published var isRegistered: Bool = false

    // DAT SDK
    // DAT 0.9: a DeviceSession (link to the glasses) plus a Camera whose `stream` carries video
    private var deviceSession: DeviceSession?
    private var camera: Camera?
    private var wantsStream: Bool = false
    private var sessionStateToken: AnyListenerToken?
    private var deviceSelector: AutoDeviceSelector?
    private var stateToken: AnyListenerToken?
    private var frameToken: AnyListenerToken?
    private var errorToken: AnyListenerToken?
    private var deviceMonitorTask: Task<Void, Never>?
    private var registrationTask: Task<Void, Never>?

    private var frameInterval: TimeInterval = 1.0
    private var jpegQuality: CGFloat = 0.5
    private var lastCaptureTime: Date = .distantPast

    // MARK: - Configuration

    func configure(frameInterval: TimeInterval = 1.0, jpegQuality: CGFloat = 0.5) {
        self.frameInterval = frameInterval
        self.jpegQuality = jpegQuality
    }

    // MARK: - Registration (MUST complete before streaming)

    func startMonitoringRegistration() {
        let wearables = Wearables.shared
        registrationTask = Task { @MainActor in
            for await state in wearables.registrationStateStream() {
                switch state {
                case .registered:
                    self.registrationState = "registered"
                    self.isRegistered = true
                    print("[RayBan] Registration complete")
                case .registering:
                    self.registrationState = "registering"
                    print("[RayBan] Registration in progress...")
                case .available, .unavailable:
                    self.registrationState = "unregistered"
                    self.isRegistered = false
                    print("[RayBan] Not registered")
                @unknown default:
                    break
                }
            }
        }

        // Check current state
        let currentState = wearables.registrationState
        switch currentState {
        case .registered:
            isRegistered = true
            registrationState = "registered"
        case .registering:
            registrationState = "registering"
        case .available, .unavailable:
            registrationState = "unregistered"
        @unknown default:
            break
        }
    }

    func register() async {
        guard !isRegistered else {
            print("[RayBan] Already registered")
            return
        }

        do {
            print("[RayBan] Starting registration with Meta AI...")
            connectionStatus = .connecting
            try await Wearables.shared.startRegistration()
        } catch {
            print("[RayBan] Registration error: \(error)")
            connectionStatus = .error("Registration failed: \(error.localizedDescription)")
        }
    }

    // MARK: - FrameSource Implementation

    func start() throws {
        guard !isRunning else { return }

        // Re-check registration state directly from SDK
        let currentState = Wearables.shared.registrationState
        if currentState == .registered {
            isRegistered = true
            registrationState = "registered"
        }

        guard isRegistered else {
            print("[RayBan] Not registered (state: \(currentState)) — starting registration first")
            connectionStatus = .error("Tap 'Connect Glasses' in Settings to register with Meta AI first")
            Task { await register() }
            return
        }

        connectionStatus = .connecting
        print("[RayBan] Starting device session...")

        let wearables = Wearables.shared
        let selector = AutoDeviceSelector(wearables: wearables)
        self.deviceSelector = selector
        self.wantsStream = true

        // Monitor device availability
        deviceMonitorTask = Task { @MainActor in
            for await device in selector.activeDeviceStream() {
                self.hasActiveDevice = device != nil
                if device != nil {
                    self.glassesName = "Meta Glasses"
                    print("[RayBan] Device active")
                } else {
                    self.glassesName = "No Device"
                    print("[RayBan] No active device")
                }
            }
        }

        // Request camera permission THEN start the session
        Task { @MainActor in
            do {
                let status = try await wearables.checkPermissionStatus(.camera)
                print("[RayBan] Camera permission status: \(status)")
                if status != .granted {
                    print("[RayBan] Requesting camera permission (will open Meta AI)...")
                    let result = try await wearables.requestPermission(.camera)
                    print("[RayBan] Permission result: \(result)")
                    if result != .granted {
                        self.connectionStatus = .error("Camera permission denied. Grant in Meta AI app.")
                        return
                    }
                }
            } catch {
                print("[RayBan] Permission error: \(error) — trying to start anyway")
            }
            self.startDeviceSession()
        }
    }

    private func startDeviceSession() {
        guard let selector = deviceSelector else { return }
        do {
            let session = try Wearables.shared.createSession(deviceSelector: selector)
            self.deviceSession = session
            // Subscribe before start() so no initial transitions are missed
            sessionStateToken = session.statePublisher.listen { [weak self] (state: DeviceSessionState) in
                Task { @MainActor [weak self] in
                    self?.handleSessionState(state)
                }
            }
            try session.start()
        } catch {
            print("[RayBan] Session error: \(error)")
            deviceSession = nil
            connectionStatus = .error("Glasses session failed: \(error)")
        }
    }

    private func handleSessionState(_ state: DeviceSessionState) {
        print("[RayBan] Session state: \(state)")
        switch state {
        case .started:
            // A camera can only be added to a started session
            if wantsStream, camera == nil { beginStream() }
        case .idle, .stopped:
            camera = nil
            deviceSession = nil
            isRunning = false
            connectionStatus = .disconnected
        case .starting, .stopping, .paused:
            connectionStatus = .connecting
        @unknown default:
            break
        }
    }

    private func beginStream() {
        guard let session = deviceSession, session.state == .started else { return }
        do {
            // Stream at 30fps, high resolution
            let config = StreamConfiguration(videoCodec: .raw, resolution: .high, frameRate: 30)
            guard let newCamera = try session.addCamera(config: config) else {
                connectionStatus = .error("Could not attach the glasses camera. Try again.")
                return
            }
            camera = newCamera
            let stream = newCamera.stream

            stateToken = stream.statePublisher.listen { [weak self] (state: StreamState) in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    print("[RayBan] Stream state: \(state)")
                    switch state {
                    case .streaming:
                        self.isRunning = true
                        self.connectionStatus = .connected
                    case .stopped:
                        self.isRunning = false
                        self.connectionStatus = .disconnected
                    case .waitingForDevice, .starting, .stopping, .paused:
                        self.connectionStatus = .connecting
                    @unknown default:
                        break
                    }
                }
            }

            frameToken = stream.videoFramePublisher.listen { [weak self] (videoFrame: VideoFrame) in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    guard let uiImage = videoFrame.makeUIImage() else { return }
                    self.latestImage = uiImage
                    self.frameCount += 1
                    let now = Date()
                    if now.timeIntervalSince(self.lastCaptureTime) >= self.frameInterval {
                        self.lastCaptureTime = now
                        if let jpegData = uiImage.jpegData(compressionQuality: self.jpegQuality) {
                            self.latestFrame = jpegData
                        }
                    }
                }
            }

            errorToken = stream.errorPublisher.listen { [weak self] (error: StreamError) in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    let msg = self.formatError(error)
                    print("[RayBan] Error: \(msg)")
                    self.connectionStatus = .error(msg)
                }
            }

            stream.start()
        } catch {
            camera = nil
            print("[RayBan] addCamera error: \(error)")
            connectionStatus = .error("Glasses camera error: \(error)")
        }
    }

    func stop() {
        wantsStream = false
        camera?.stop()
        deviceSession?.stop()
        camera = nil
        deviceSession = nil
        sessionStateToken = nil
        stateToken = nil
        frameToken = nil
        errorToken = nil
        deviceMonitorTask?.cancel()
        deviceMonitorTask = nil
        deviceSelector = nil
        isRunning = false
        connectionStatus = .disconnected
        latestFrame = nil
        latestImage = nil
        glassesName = "Not Connected"
        hasActiveDevice = false
    }

    func consumeFrame() -> Data? {
        return latestFrame
    }

    func cleanup() {
        stop()
        registrationTask?.cancel()
        registrationTask = nil
    }

    // MARK: - Error Formatting

    private func formatError(_ error: StreamError) -> String {
        switch error {
        case .deviceNotFound: return "Glasses not found. Power on and open hinges."
        case .deviceNotConnected: return "Glasses disconnected. Check Bluetooth."
        case .permissionDenied: return "Camera permission denied. Grant in Meta AI app Settings."
        case .hingesClosed: return "Open the glasses hinges to stream."
        case .thermalCritical, .thermalEmergency: return "Glasses overheating. Streaming paused."
        case .peakPowerShutdown, .batteryCritical: return "Glasses battery too low to stream."
        case .photoCaptureFailed: return "Photo capture failed."
        case .timeout: return "Connection timed out. Try again."
        case .videoStreamingError: return "Video stream failed. Restart app."
        case .internalError: return "Internal SDK error. Restart app."
        @unknown default: return "Unknown glasses error."
        }
    }
}
