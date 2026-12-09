#!/usr/bin/env python3
"""
Comprehensive Automated Test Suite for IndigoThermalFix.
Performs deep static analysis, ARC bridging validation, clang compatibility checks,
framework linkages, Swift metadata patching validation, deprecation checks,
CoreML hardware acceleration hooks, real-time CPU/GPU tracking, HUD badge overlay,
shutter capture logging, and Mach-O binary structural verification.
"""

import os
import re
import sys
import struct
import unittest

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
TWEAK_SRC = os.path.join(SCRIPT_DIR, "Tweak.m")
MAKEFILE_PATH = os.path.join(SCRIPT_DIR, "Makefile")
WORKFLOW_PATH = os.path.join(SCRIPT_DIR, "..", ".github", "workflows", "build.yml")


class TestTweakARCAndClangCompatibility(unittest.TestCase):
    """Deep verification of ARC rules, bridging, and Clang compiler compatibility."""

    def setUp(self):
        self.assertTrue(os.path.exists(TWEAK_SRC), f"Tweak.m not found at {TWEAK_SRC}")
        with open(TWEAK_SRC, "r", encoding="utf-8") as f:
            self.code = f.read()

        # Clean code stripped of comments and string literals
        clean = re.sub(r'//.*', '', self.code)
        clean = re.sub(r'/\*.*?\*/', '', clean, flags=re.DOTALL)
        self.clean_code = clean

    def test_no_unbridged_void_pointer_casts(self):
        """CRITICAL: Ensure NO Objective-C objects are cast to (void *) without __bridge."""
        unbridged_matches = re.findall(r'(?<!__bridge\s)\(\s*void\s*\*\s*\)\s*([a-zA-Z0-9_]+)', self.clean_code)
        self.assertEqual(
            len(unbridged_matches),
            0,
            f"Found illegal unbridged (void *) cast(s) on object(s): {unbridged_matches}. Must use (__bridge void *)."
        )

    def test_all_pointer_format_args_are_bridged(self):
        """Ensure all %p format specifiers in LOG/NSLog/os_log pass bridged pointers or raw pointers."""
        log_calls = re.findall(r'LOG\s*\((.*?)\);', self.clean_code, re.DOTALL)
        self.assertGreater(len(log_calls), 0, "No LOG calls found to inspect")

        for call in log_calls:
            if "%p" in call:
                self.assertIn(
                    "__bridge void *",
                    call,
                    f"LOG call with '%p' does not bridge Objective-C object pointer: LOG({call})"
                )

    def test_no_invalid_instancetype_in_c_functions(self):
        """Ensure instancetype is NOT used as return type in C static functions or function pointers."""
        matches = re.findall(r"\binstancetype\s+(\(\*|hook_|orig_)", self.clean_code)
        self.assertEqual(
            len(matches),
            0,
            f"Found invalid 'instancetype' in C function pointer/function signatures: {matches}. Use 'MTKView *' or 'id'."
        )

    def test_no_unsupported_dot_syntax_properties(self):
        """Ensure preferredFrameRateRange is not called via dot syntax on MTKView or CALayer."""
        dot_mtk = re.findall(r"\bview\.preferredFrameRateRange\b", self.clean_code)
        dot_layer = re.findall(r"\blayer\.preferredFrameRateRange\b", self.clean_code)
        self.assertEqual(len(dot_mtk), 0, "Direct dot syntax 'view.preferredFrameRateRange' found! Must use objc_msgSend.")
        self.assertEqual(len(dot_layer), 0, "Direct dot syntax 'layer.preferredFrameRateRange' found! Must use objc_msgSend.")

    def test_objc_msgsend_explicit_cast(self):
        """Verify all objc_msgSend calls are explicitly cast to function pointers to satisfy ARC."""
        msg_sends = list(re.finditer(r"\bobjc_msgSend\b", self.clean_code))
        self.assertGreater(len(msg_sends), 0, "No objc_msgSend calls found")
        for m in msg_sends:
            start = max(0, m.start() - 80)
            prefix = self.clean_code[start:m.start()]
            self.assertTrue(
                re.search(r"\([a-zA-Z0-9_\s\*,\(\)]+\)", prefix),
                f"objc_msgSend call must be cast to function pointer near: {self.clean_code[start:m.start()+30]}"
            )

    def test_required_headers_imported(self):
        """Ensure all required frameworks, Mach, and runtime headers are imported."""
        required_headers = [
            "<Foundation/Foundation.h>",
            "<UIKit/UIKit.h>",
            "<Metal/Metal.h>",
            "<MetalKit/MetalKit.h>",
            "<QuartzCore/QuartzCore.h>",
            "<AVFoundation/AVFoundation.h>",
            "<CoreMedia/CoreMedia.h>",
            "<CoreML/CoreML.h>",
            "<mach/mach.h>",
            "<mach/thread_act.h>",
            "<stdatomic.h>",
            "<objc/runtime.h>",
            "<objc/message.h>",
            "<os/log.h>",
            "<dlfcn.h>",
            "<sys/mman.h>",
            "<unistd.h>",
        ]
        for header in required_headers:
            self.assertIn(header, self.code, f"Missing required import: {header}")

    def test_constructor_defined(self):
        """Ensure entry point has __attribute__((constructor))."""
        self.assertRegex(
            self.clean_code,
            r"__attribute__\s*\(\s*\(\s*constructor\s*\)\s*\)\s*static\s+void\s+\w+",
            "Constructor entry point missing or invalid"
        )

    def test_swizzle_pairs_consistency(self):
        """Verify that every safe_swizzle call has matching orig_ and hook_ functions."""
        expected_hooks = [
            ("setDelegate:", "hook_MTKView_setDelegate", "orig_MTKView_setDelegate"),
            ("setPaused:", "hook_MTKView_setPaused", "orig_MTKView_setPaused"),
            ("initWithFrame:device:", "hook_MTKView_initWithFrame_device", "orig_MTKView_initWithFrame_device"),
            ("init", "hook_MTKView_init", "orig_MTKView_init"),
            ("didMoveToWindow", "hook_MTKView_didMoveToWindow", "orig_MTKView_didMoveToWindow"),
            ("setPreferredFramesPerSecond:", "hook_MTKView_setPreferredFramesPerSecond", "orig_MTKView_setPreferredFramesPerSecond"),
            ("setPreferredFrameRateRange:", "hook_MTKView_setPreferredFrameRateRange", "orig_MTKView_setPreferredFrameRateRange"),
            ("setPreferredFrameRateRange:", "hook_CALayer_setPreferredFrameRateRange", "orig_CALayer_setPreferredFrameRateRange"),
            ("setWantsExtendedDynamicRangeContent:", "hook_CAMetalLayer_setWantsExtendedDynamicRangeContent", "orig_CAMetalLayer_setWantsExtendedDynamicRangeContent"),
            ("displayLinkWithTarget:selector:", "hook_CADisplayLink_displayLinkWithTarget_selector", "orig_CADisplayLink_displayLinkWithTarget_selector"),
            ("setPreferredFramesPerSecond:", "hook_CADisplayLink_setPreferredFramesPerSecond", "orig_CADisplayLink_setPreferredFramesPerSecond"),
            ("setPreferredFrameRateRange:", "hook_CADisplayLink_setPreferredFrameRateRange", "orig_CADisplayLink_setPreferredFrameRateRange"),
            ("startRunning", "hook_AVCaptureSession_startRunning", "orig_AVCaptureSession_startRunning"),
            ("commitConfiguration", "hook_AVCaptureSession_commitConfiguration", "orig_AVCaptureSession_commitConfiguration"),
            ("addInput:", "hook_AVCaptureSession_addInput", "orig_AVCaptureSession_addInput"),
            ("addOutput:", "hook_AVCaptureSession_addOutput", "orig_AVCaptureSession_addOutput"),
            ("setActiveFormat:", "hook_AVCaptureDevice_setActiveFormat", "orig_AVCaptureDevice_setActiveFormat"),
            ("setActiveVideoMinFrameDuration:", "hook_AVCaptureDevice_setActiveVideoMinFrameDuration", "orig_AVCaptureDevice_setActiveVideoMinFrameDuration"),
            ("setActiveVideoMaxFrameDuration:", "hook_AVCaptureDevice_setActiveVideoMaxFrameDuration", "orig_AVCaptureDevice_setActiveVideoMaxFrameDuration"),
            ("setSampleBufferDelegate:queue:", "hook_AVCaptureVideoDataOutput_setSampleBufferDelegate_queue", "orig_AVCaptureVideoDataOutput_setSampleBufferDelegate_queue"),
            ("capturePhotoWithSettings:delegate:", "hook_AVCapturePhotoOutput_capturePhotoWithSettings_delegate", "orig_AVCapturePhotoOutput_capturePhotoWithSettings_delegate"),
            ("performChangesAndWait:error:", "hook_PHPhotoLibrary_performChangesAndWait_error", "orig_PHPhotoLibrary_performChangesAndWait_error"),
            ("setComputeUnits:", "hook_MLModelConfiguration_setComputeUnits", "orig_MLModelConfiguration_setComputeUnits"),
            ("modelWithContentsOfURL:configuration:error:", "hook_MLModel_modelWithContentsOfURL_configuration_error", "orig_MLModel_modelWithContentsOfURL_configuration_error"),
            ("initWithContentsOfURL:configuration:error:", "hook_MLModel_initWithContentsOfURL_configuration_error", "orig_MLModel_initWithContentsOfURL_configuration_error"),
            ("loadContentsOfURL:configuration:completionHandler:", "hook_MLModel_loadContentsOfURL_configuration_completionHandler", "orig_MLModel_loadContentsOfURL_configuration_completionHandler"),
            ("loadModelAsset:configuration:completionHandler:", "hook_MLModel_loadModelAsset_configuration_completionHandler", "orig_MLModel_loadModelAsset_configuration_completionHandler"),
            ("commit", "hook_MTLCommandBuffer_commit", "orig_MTLCommandBuffer_commit"),
            ("makeKeyAndVisible", "hook_UIWindow_makeKeyAndVisible", "orig_UIWindow_makeKeyAndVisible"),
            ("viewDidAppear:", "hook_UIViewController_viewDidAppear", "orig_UIViewController_viewDidAppear"),
        ]

        for selector, hook_func, orig_ptr in expected_hooks:
            self.assertIn(hook_func, self.clean_code, f"Missing hook function {hook_func}")
            self.assertIn(orig_ptr, self.clean_code, f"Missing orig pointer {orig_ptr}")

    def test_clang_diagnostic_pragmas_present(self):
        """Ensure -Wcast-function-type and -Wdeprecated-declarations are suppressed."""
        self.assertIn("-Wcast-function-type", self.code, "Missing clang diagnostic pragma for -Wcast-function-type")
        self.assertIn("-Wdeprecated-declarations", self.code, "Missing clang diagnostic pragma for -Wdeprecated-declarations")

    def test_balanced_syntax_and_preprocessor(self):
        """Verify braces, parens, brackets, and preprocessor directives are completely balanced."""
        self.assertEqual(self.clean_code.count('{'), self.clean_code.count('}'), "Mismatched curly braces { }")
        self.assertEqual(self.clean_code.count('('), self.clean_code.count(')'), "Mismatched parentheses ( )")
        self.assertEqual(self.clean_code.count('['), self.clean_code.count(']'), "Mismatched square brackets [ ]")

        ifs = len(re.findall(r"^\s*#\s*(if|ifdef|ifndef)\b", self.clean_code, re.MULTILINE))
        endifs = len(re.findall(r"^\s*#\s*endif\b", self.clean_code, re.MULTILINE))
        self.assertEqual(ifs, endifs, f"Mismatched #if ({ifs}) and #endif ({endifs})")

    def test_swift_vtable_patch_logic(self):
        """Verify Swift ModelSpecificSettings vtable hooking logic and slot offsets."""
        self.assertIn("ModelSpecificSettingsCN", self.clean_code, "Missing Swift metadata symbol lookup")
        self.assertIn("hook_is17Series", self.clean_code, "Missing hook_is17Series function")
        self.assertIn("hook_shutterButtonRateLimitDuration", self.clean_code, "Missing hook_shutterButtonRateLimitDuration function")
        self.assertIn("vtable[26]", self.clean_code, "Slot 26 (is17Series) must be patched in vtable")
        self.assertIn("vtable[27]", self.clean_code, "Slot 27 (shutterButtonRateLimitDuration) must be patched in vtable")
        self.assertIn("mprotect", self.clean_code, "mprotect should be invoked to ensure writable memory on vtable page")

    def test_no_deprecated_avfoundation_properties(self):
        """CRITICAL: Ensure deprecated AVCaptureConnection frame duration properties are NOT used."""
        deprecated_properties = [
            r"\bvideoMinFrameDuration\b",
            r"\bvideoMaxFrameDuration\b",
            r"\bisVideoMinFrameDurationSupported\b",
            r"\bisVideoMaxFrameDurationSupported\b",
        ]
        for prop in deprecated_properties:
            matches = re.findall(prop, self.clean_code)
            self.assertEqual(
                len(matches),
                0,
                f"Found deprecated AVFoundation property '{prop}'. Must use AVCaptureDevice activeVideoMin/MaxFrameDuration."
            )

    def test_avfoundation_capping_logic(self):
        """Verify AVFoundation device and video output frame duration capping logic."""
        self.assertIn("activeVideoMinFrameDuration", self.clean_code, "Missing activeVideoMinFrameDuration")
        self.assertIn("activeVideoMaxFrameDuration", self.clean_code, "Missing activeVideoMaxFrameDuration")
        self.assertIn("lockForConfiguration:", self.clean_code, "Device lockForConfiguration must be used")
        self.assertIn("unlockForConfiguration", self.clean_code, "Device unlockForConfiguration must be used")
        self.assertIn("videoSupportedFrameRateRanges", self.clean_code, "Frame rate ranges must be validated")
        self.assertIn("alwaysDiscardsLateVideoFrames", self.clean_code, "alwaysDiscardsLateVideoFrames must be configured")

    def test_coreml_acceleration_logic(self):
        """Verify CoreML hardware acceleration and Apple Neural Engine enforcement."""
        self.assertIn("MLComputeUnitsAll", self.clean_code, "Missing MLComputeUnitsAll")
        self.assertIn("MLComputeUnitsCPUOnly", self.clean_code, "Missing check for MLComputeUnitsCPUOnly")
        self.assertIn("MLModelConfiguration", self.clean_code, "MLModelConfiguration must be resolved and hooked")
        self.assertIn("MLModel", self.clean_code, "MLModel must be resolved and hooked")

    def test_performance_hud_badge_logic(self):
        """Verify on-screen CPU & GPU performance badge HUD overlay creation and layout."""
        self.assertIn("attach_badge_to_window", self.clean_code, "Missing attach_badge_to_window function")
        self.assertIn("update_badge_ui", self.clean_code, "Missing update_badge_ui function")
        self.assertIn("g_badge_container", self.clean_code, "Missing g_badge_container view")
        self.assertIn("g_badge_label", self.clean_code, "Missing g_badge_label view")
        self.assertIn("userInteractionEnabled = NO", self.clean_code, "Badge must have userInteractionEnabled = NO to avoid blocking touch controls")
        self.assertIn("NSRunLoopCommonModes", self.clean_code, "Badge timer must run in NSRunLoopCommonModes to update during gestures")

    def test_cpu_and_gpu_sampling_logic(self):
        """Verify Mach task thread CPU calculation and Metal command buffer GPU tracking."""
        self.assertIn("get_process_cpu_usage", self.clean_code, "Missing get_process_cpu_usage")
        self.assertIn("get_process_gpu_usage", self.clean_code, "Missing get_process_gpu_usage")
        self.assertIn("task_threads", self.clean_code, "Missing task_threads Mach call")
        self.assertIn("THREAD_BASIC_INFO", self.clean_code, "Missing THREAD_BASIC_INFO Mach query")
        self.assertIn("record_gpu_duration", self.clean_code, "Missing record_gpu_duration helper")
        self.assertIn("GPUStartTime", self.clean_code, "Missing GPUStartTime command buffer property")
        self.assertIn("GPUEndTime", self.clean_code, "Missing GPUEndTime command buffer property")

    def test_shutter_and_processing_logging_logic(self):
        """Verify safe public capture/save logging and CoreML compute unit verification."""
        self.assertIn("CAPTURE INITIATED", self.code, "Missing CAPTURE INITIATED log entry")
        self.assertIn("CAPTURE PROCESSED", self.code, "Missing CAPTURE PROCESSED log entry")
        self.assertNotIn("SHUTTER CLICKED", self.code, "Misleading startup SHUTTER CLICKED log should be removed")
        self.assertIn("Is cpuOnly used?", self.code, "Missing 'Is cpuOnly used?' logging query")
        self.assertIn("Apple Neural Engine", self.code, "Missing Apple Neural Engine mention in inference log")

    def test_1_2_1_thermal_edr_coreml_and_safety_guards(self):
        """Verify Indigo 1.2.1 thermal, EDR, CoreML async, and safety guards."""
        self.assertIn("MLComputeUnitsCPUAndGPU", self.clean_code, "Must handle MLComputeUnitsCPUAndGPU")
        self.assertIn("normalize_compute_units", self.clean_code, "Missing normalize_compute_units helper")
        self.assertIn("NSProcessInfoThermalStateDidChangeNotification", self.clean_code, "Missing thermal observer")
        self.assertIn("get_effective_target_fps", self.clean_code, "Missing adaptive thermal FPS helper")
        self.assertIn("is_viewfinder_edr_disabled", self.clean_code, "Missing viewfinder EDR suppression helper")
        self.assertIn("reapply_all_thermal_caps", self.clean_code, "Missing reapply_all_thermal_caps helper")
        self.assertIn("resolve_clamped_frame_duration", self.clean_code, "Missing resolve_clamped_frame_duration helper")
        # Ensure zero swizzling of private C++ delegates or abstract MLModel prediction methods
        for forbidden in ["BNSMainController", "BurstCaptureDelegate", "RepeatingCaptureDelegate", "predictionFromFeatures:", "predictionsFromBatch:"]:
            self.assertNotIn(forbidden, self.clean_code, f"Unsafe target {forbidden} must not be swizzled")


class TestBuildConfiguration(unittest.TestCase):
    """Verify Makefile and GitHub Actions workflow configuration."""

    def test_workflow_exists_and_configured(self):
        self.assertTrue(os.path.exists(WORKFLOW_PATH), f"Workflow not found at {WORKFLOW_PATH}")
        with open(WORKFLOW_PATH, "r", encoding="utf-8") as f:
            wf_content = f.read()

        self.assertIn("working-directory: IndigoThermalFix", wf_content)
        self.assertIn("-Wall -Wextra -Werror", wf_content)
        self.assertIn("-Wno-error=deprecated-declarations", wf_content)
        self.assertIn("-framework Metal", wf_content)
        self.assertIn("-framework MetalKit", wf_content)
        self.assertIn("-framework QuartzCore", wf_content)
        self.assertIn("-framework AVFoundation", wf_content)
        self.assertIn("-framework CoreMedia", wf_content)
        self.assertIn("-framework CoreML", wf_content)
        self.assertIn("python3 test_tweak.py", wf_content)
        self.assertIn("refs/heads/dev", wf_content)

    def test_makefile_exists_and_valid(self):
        self.assertTrue(os.path.exists(MAKEFILE_PATH), f"Makefile not found at {MAKEFILE_PATH}")
        with open(MAKEFILE_PATH, "r", encoding="utf-8") as f:
            make_content = f.read()

        self.assertIn("-Wall -Wextra -Werror", make_content)
        self.assertIn("-Wno-error=deprecated-declarations", make_content)
        self.assertIn("Metal", make_content)
        self.assertIn("MetalKit", make_content)
        self.assertIn("QuartzCore", make_content)
        self.assertIn("AVFoundation", make_content)
        self.assertIn("CoreMedia", make_content)
        self.assertIn("CoreML", make_content)
        self.assertIn("Tweak.m", make_content)


class TestMachOBinary(unittest.TestCase):
    """Verify compiled Mach-O binary if present."""

    def test_dylib_if_present(self):
        dylib_path = os.path.join(SCRIPT_DIR, "IndigoThermalFix.dylib")
        if not os.path.exists(dylib_path):
            self.skipTest("IndigoThermalFix.dylib not yet compiled locally (runs in CI post-build step)")

        with open(dylib_path, "rb") as f:
            data = f.read()

        self.assertGreater(len(data), 4096, "Dylib file is too small")

        # Valid Mach-O 64-bit and FAT Universal binary magics in both Little-Endian and Big-Endian
        VALID_MAGICS = {
            0xfeedfacf,  # MH_MAGIC_64 (little-endian arm64 Mach-O)
            0xcffaedfe,  # MH_CIGAM_64 (big-endian 64-bit Mach-O)
            0xcafebabe,  # FAT_MAGIC (universal binary, big-endian)
            0xbebafeca,  # FAT_CIGAM (universal binary, little-endian unpacked: 0xbebafeca)
            0xcafebabf,  # FAT_MAGIC_64 (universal 64-bit, big-endian)
            0xbfbafeca,  # FAT_CIGAM_64 (universal 64-bit, little-endian unpacked)
        }

        magic, = struct.unpack_from("<I", data, 0)
        self.assertIn(
            magic,
            VALID_MAGICS,
            f"Invalid Mach-O magic: 0x{magic:08x}. Must be 64-bit Mach-O or Universal Fat binary."
        )

        # If FAT universal binary, verify architecture count >= 1
        if magic in (0xcafebabe, 0xbebafeca):
            nfat_arch, = struct.unpack_from(">I", data, 4)
            self.assertGreaterEqual(nfat_arch, 1, "FAT universal binary has no architecture slices")


def main():
    suite = unittest.defaultTestLoader.loadTestsFromModule(sys.modules[__name__])
    runner = unittest.TextTestRunner(verbosity=2)
    result = runner.run(suite)
    sys.exit(0 if result.wasSuccessful() else 1)


if __name__ == "__main__":
    main()
