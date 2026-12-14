import Foundation
import CassiniEngine
#if os(iOS)
import UIKit
import os
#endif

/// Reads live iOS/iPadOS hardware memory (`os_proc_available_memory()`, `physicalMemory`) and free storage
/// into a pure `LocalLLMHardwareProfile` value for `LocalLLMTierSelector`.
struct IOSLocalLLMHardwareProbe: Sendable {
    private let storage: any StorageProbe
    private let storageURL: URL

    init(storage: any StorageProbe = FileSystemStorageProbe(), storageURL: URL = URL.documentsDirectory) {
        self.storage = storage
        self.storageURL = storageURL
    }

    @MainActor
    func probe() -> LocalLLMHardwareProfile {
        let gib = Double(1024 * 1024 * 1024)
        let totalRamGiB = Double(ProcessInfo.processInfo.physicalMemory) / gib

        let freeBytes = storage.availableBytes(at: storageURL)
        let freeDiskGiB = freeBytes == .max ? 0.0 : Double(max(0, freeBytes)) / gib

        #if os(iOS)
        let platform: LocalLLMPlatform = UIDevice.current.userInterfaceIdiom == .pad ? .iPad : .iPhone
        let procAvail = os_proc_available_memory()
        let jetsamHeadroomGiB: Double? = procAvail > 0 ? Double(procAvail) / gib : nil
        return LocalLLMHardwareProfile(
            platform: platform,
            totalRamGiB: totalRamGiB,
            freeRamGiB: jetsamHeadroomGiB,
            vramGiB: nil,
            freeDiskGiB: freeDiskGiB,
            jetsamHeadroomGiB: jetsamHeadroomGiB
        )
        #else
        return LocalLLMHardwareProfile(
            platform: .desktop,
            totalRamGiB: totalRamGiB,
            freeRamGiB: nil,
            vramGiB: nil,
            freeDiskGiB: freeDiskGiB,
            jetsamHeadroomGiB: nil
        )
        #endif
    }
}
