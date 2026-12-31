import XCTest
@testable import Obelisk

final class VRControlsTests: XCTestCase {
    func testADBQuestDetectionForUSBRecovery() {
        let devices = VRModel.parseADBDevices("""
        List of devices attached
        quest-in-serial device usb:3-2 product:sparrow model:A9210 device:sparrow
        headset device usb:1-1 product:eureka model:Quest_3 device:eureka
        other unauthorized usb:1-2
        """)
        XCTAssertEqual(devices.map { $0.isQuest }, [false, true])
        XCTAssertEqual(devices.map { $0.model }, ["A9210", "Meta Quest 3"])
    }

    @MainActor
    func testOverlayAndDragDefaultsAndSavedBindings() throws {
        let name = "com.zagrios.obelisk.tests.vr-controls.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let library = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        let locations = ObeliskLocations.of(library: library)
        let vr = VRModel(locations: locations, defaults: defaults)
        XCTAssertEqual(vr.overlayShortcut, .doubleTapY)
        XCTAssertEqual(vr.spaceDragMode, .off)

        // These values also go over the wire to VRmin. Keep legacy choices stable.
        let shortcuts: [String: VROverlayShortcut] = [
            "menu2x": .doubleTapMenu, "watchOnly": .watchOnly, "y2x": .doubleTapY, "x2x": .doubleTapX
        ]
        for (raw, binding) in shortcuts {
            vr.overlayShortcut = binding
            XCTAssertEqual(defaults.string(forKey: "obelisk.vr.overlay.shortcut"), raw)
            XCTAssertEqual(VRModel(locations: locations, defaults: defaults).overlayShortcut, binding)
        }
        let drag: [VRSpaceDragMode] = [.off, .leftStick, .rightStick, .leftGripX, .rightGripA]
        for (raw, binding) in drag.enumerated() {
            vr.spaceDragMode = binding
            XCTAssertEqual(defaults.object(forKey: "obelisk.vr.spaceDragMode") as? Int, raw)
            XCTAssertEqual(VRModel(locations: locations, defaults: defaults).spaceDragMode, binding)
        }
    }

    func testBaseAppleSiliconDetection() {
        XCTAssertTrue(MacHardware.isBaseAppleSilicon(chip: "Apple M1", gpuCores: 8))
        XCTAssertTrue(MacHardware.isBaseAppleSilicon(chip: "Apple M2", gpuCores: 10))
        XCTAssertTrue(MacHardware.isBaseAppleSilicon(chip: "Apple M3", gpuCores: 10))
        XCTAssertFalse(MacHardware.isBaseAppleSilicon(chip: "Apple M2 Pro", gpuCores: 19))
        XCTAssertFalse(MacHardware.isBaseAppleSilicon(chip: "Apple M2 Max", gpuCores: 38))
        XCTAssertFalse(MacHardware.isBaseAppleSilicon(chip: "Apple M3 Ultra", gpuCores: 80))
        XCTAssertFalse(MacHardware.isBaseAppleSilicon(chip: "Intel Core i9", gpuCores: nil))
    }

    @MainActor
    func testBaseAppleSiliconAndProVRDefaults() throws {
        let baseName = "com.zagrios.obelisk.tests.vr-base.\(UUID().uuidString)"
        let baseDefaults = try XCTUnwrap(UserDefaults(suiteName: baseName))
        defer { baseDefaults.removePersistentDomain(forName: baseName) }
        let baseLib = FileManager.default.temporaryDirectory.appendingPathComponent(baseName)
        let baseVR = VRModel(locations: ObeliskLocations.of(library: baseLib), defaults: baseDefaults, isBaseAppleSilicon: true)
        XCTAssertEqual(baseVR.eye, 1440)
        XCTAssertEqual(baseVR.eyeH, 1584)
        XCTAssertEqual(baseVR.fps, 72)
        XCTAssertEqual(baseVR.mbps, 80)
        XCTAssertEqual(baseVR.foveation, .balanced)
        XCTAssertTrue(baseVR.hideDesktopWindowInVR)

        baseVR.hideDesktopWindowInVR = false
        let reloadedBase = VRModel(locations: ObeliskLocations.of(library: baseLib), defaults: baseDefaults, isBaseAppleSilicon: true)
        XCTAssertFalse(reloadedBase.hideDesktopWindowInVR)

        let proName = "com.zagrios.obelisk.tests.vr-pro.\(UUID().uuidString)"
        let proDefaults = try XCTUnwrap(UserDefaults(suiteName: proName))
        defer { proDefaults.removePersistentDomain(forName: proName) }
        let proLib = FileManager.default.temporaryDirectory.appendingPathComponent(proName)
        let proVR = VRModel(locations: ObeliskLocations.of(library: proLib), defaults: proDefaults, isBaseAppleSilicon: false)
        XCTAssertEqual(proVR.eye, 1832)
        XCTAssertEqual(proVR.eyeH, 1920)
        XCTAssertEqual(proVR.fps, 90)
        XCTAssertEqual(proVR.mbps, 150)
        XCTAssertEqual(proVR.foveation, .off)
        XCTAssertFalse(proVR.hideDesktopWindowInVR)
    }

    @MainActor
    func testBaseAppleSiliconKeepsDefaultResolutionAcrossRelaunchAfterTuningControls() throws {
        let suiteName = "com.zagrios.obelisk.tests.vr-base-relaunch.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let library = FileManager.default.temporaryDirectory.appendingPathComponent(suiteName)
        let locations = ObeliskLocations.of(library: library)

        let first = VRModel(locations: locations, defaults: defaults, isBaseAppleSilicon: true)
        XCTAssertEqual(first.eye, 1440)
        XCTAssertEqual(first.eyeH, 1584)

        first.fps = 90
        first.mbps = 120
        first.foveation = .strong
        XCTAssertEqual(first.preset, .custom)

        let relaunched = VRModel(locations: locations, defaults: defaults, isBaseAppleSilicon: true)
        XCTAssertEqual(relaunched.eye, 1440)
        XCTAssertEqual(relaunched.eyeH, 1584)
        XCTAssertEqual(relaunched.fps, 90)
        XCTAssertEqual(relaunched.mbps, 120)
        XCTAssertEqual(relaunched.foveation, .strong)

        relaunched.preset = .native
        let nativeRelaunched = VRModel(locations: locations, defaults: defaults, isBaseAppleSilicon: true)
        XCTAssertEqual(nativeRelaunched.eye, 1832)
        XCTAssertEqual(nativeRelaunched.eyeH, 1920)

        nativeRelaunched.fps = 72
        let nativeTuned = VRModel(locations: locations, defaults: defaults, isBaseAppleSilicon: true)
        XCTAssertEqual(nativeTuned.eye, 1832)
        XCTAssertEqual(nativeTuned.eyeH, 1920)
        XCTAssertEqual(nativeTuned.fps, 72)
    }

    @MainActor
    func testVirtualDesktopDefaultsAndPersistence() throws {
        let suiteName = "com.zagrios.obelisk.tests.vd.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let library = FileManager.default.temporaryDirectory.appendingPathComponent(suiteName)
        let locations = ObeliskLocations.of(library: library)

        let vr = VRModel(locations: locations, defaults: defaults, isBaseAppleSilicon: true)
        XCTAssertFalse(vr.vdEnabled)
        XCTAssertFalse(vr.vdConnected)

        vr.vdEnabled = true
        XCTAssertEqual(defaults.object(forKey: "obelisk.vr.vd.enabled") as? Bool, true)

        let reloaded = VRModel(locations: locations, defaults: defaults, isBaseAppleSilicon: true)
        XCTAssertTrue(reloaded.vdEnabled)
    }

    @MainActor
    func testDxmtMsaaDiscardDefaultAndVdSpacewarpMapping() throws {
        let suiteName = "com.zagrios.obelisk.tests.msaa-ssw.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let library = FileManager.default.temporaryDirectory.appendingPathComponent(suiteName)
        let locations = ObeliskLocations.of(library: library)

        let vr = VRModel(locations: locations, defaults: defaults, isBaseAppleSilicon: false)
        XCTAssertTrue(vr.dxmtMsaaDiscardInVR)
        vr.dxmtMsaaDiscardInVR = false
        let reloaded = VRModel(locations: locations, defaults: defaults, isBaseAppleSilicon: false)
        XCTAssertFalse(reloaded.dxmtMsaaDiscardInVR)

        XCTAssertEqual(VRModel.vdSpacewarpEnvValue(for: .off), "off")
        XCTAssertEqual(VRModel.vdSpacewarpEnvValue(for: .autoFill), "headset")
        XCTAssertEqual(VRModel.vdSpacewarpEnvValue(for: .spaceWarp), "on")
        XCTAssertEqual(VRModel.vdSpacewarpEnvValue(for: .macOpticalFlow), "off")
    }
}
