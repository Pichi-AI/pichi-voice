import Foundation
import Metal
import os

/// The default artifact is fixed for each platform. Native preparation checks current
/// process headroom separately from total device RAM and model file size.
public struct GigaAMResourcePolicy: Sendable, Equatable {
    public let hasGPU: Bool
    public let physicalMemory: UInt64
    public let availableProcessMemory: UInt64?
    public let requiresBackgroundExecution: Bool
    /// A14, M1 and newer multiply small matrices on the GPU. An A10X without that needs two to four
    /// times as long as its processor, and an iPhone 18 Pro a quarter of it (measured on 1 January 2027).
    public let hasFastGPU: Bool

    public init(hasGPU: Bool, physicalMemory: UInt64, availableProcessMemory: UInt64? = nil,
                requiresBackgroundExecution: Bool = false, hasFastGPU: Bool = false) {
        self.hasGPU = hasGPU
        self.physicalMemory = physicalMemory
        self.availableProcessMemory = availableProcessMemory
        self.requiresBackgroundExecution = requiresBackgroundExecution
        self.hasFastGPU = hasFastGPU
    }

    public static var current: Self {
        #if os(iOS) && !targetEnvironment(simulator)
        // Zero is meaningful for an iOS app, but the API may report zero for
        // an unmanaged tool. Keep unknown separate from measured exhaustion.
        let headroom: UInt64? = Bundle.main.bundleURL.pathExtension == "app"
            ? UInt64(os_proc_available_memory()) : nil
        #else
        // The simulator enforces no per-process limit and always reports zero.
        let headroom: UInt64? = nil
        #endif
        #if os(iOS)
        // Audio recording can continue while inactive/backgrounded, but Metal cannot.
        // Select CPU before loading and keep it for the complete operation. Checking
        // scene state before each prediction races an in-flight GPU command when
        // Notification Center, the Home screen or another application takes over.
        // `admitsScreenGPU` adds the GPU for short passes, each of which the processor can repeat.
        let requiresBackgroundExecution = true
        #else
        let requiresBackgroundExecution = false
        #endif
        let device = MTLCreateSystemDefaultDevice()
        #if targetEnvironment(simulator)
        let hasFastGPU = false
        #else
        let hasFastGPU = device?.supportsFamily(.apple7) == true
        #endif
        return Self(hasGPU: device != nil,
                    physicalMemory: ProcessInfo.processInfo.physicalMemory,
                    availableProcessMemory: headroom,
                    requiresBackgroundExecution: requiresBackgroundExecution,
                    hasFastGPU: hasFastGPU)
    }

    /// Whether a second copy of the model may lie on the GPU while the app is on screen. The one of
    /// the processor always stays, so a pass that the GPU does not finish is repeated at once.
    public var admitsScreenGPU: Bool {
        self.requiresBackgroundExecution && self.hasFastGPU && self.physicalMemory >= 5_500_000_000
            && self.availableProcessMemory.map { $0 >= 1_024 * 1_024 * 1_024 } ?? true
    }

    public var gpuAdmissionReason: GigaAMExecutionStatus.FallbackReason? {
        if self.requiresBackgroundExecution { return .backgroundExecution }
        guard self.hasGPU else { return .gpuUnavailable }
        if let bytes = self.availableProcessMemory, bytes < 768 * 1_024 * 1_024 { return .memoryBudget }
        return nil
    }

    public var preferredDownload: GigaAMModelDescriptor {
        #if os(macOS)
        return GigaAMModelCatalog.coreMLModel
        #else
        return GigaAMModelCatalog.downloadableModel
        #endif
    }

    public var defaultCPUReason: GigaAMExecutionStatus.FallbackReason? {
        if self.requiresBackgroundExecution { return .backgroundExecution }
        return self.hasGPU ? nil : .gpuUnavailable
    }
}
