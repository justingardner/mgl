//
//  mglSampleTimestamps.swift
//  mglMetal
//
//  Created by Benjamin Heasly on 1/30/24.
//  Copyright © 2024 GRU. All rights reserved.
//

import Foundation
import MetalKit

class mglSampleTimestampsCommand : mglCommand {
    private let device: MTLDevice
    private var cpu: Double = 0.0
    private var gpu: Double = 0.0

    init(device: MTLDevice) {
        // Hold on to the device so we can use it later, when the command is executed.
        self.device = device
    }

    override func doNondrawingWork(
        logger: mglLogger,
        view: MTKView,
        depthStencilState: mglDepthStencilState,
        colorRenderingState: mglColorRenderingState,
        renderer: mglRenderer2,
        deg2metal: inout simd_float4x4,
        targetPresentationTimestamp: CFTimeInterval?
    ) -> Bool {
        if #available(macOS 11.0, *) {
            // Sample CPU and GPU timestamps "from the same moment in time", according to sampleTimestamps() docs.
            let (cpuSample, gpuSample) = device.sampleTimestamps()

            // Convert the CPU timestamp to seconds.
            // According to docs, the CPU timestamp is "nanoseconds for a point in absolute time or Mach absolute time",
            // Which I think makes it comparable to what we have in mglGetSecs (in Matlab) and mglSecs (in this app).
            // - https://developer.apple.com/documentation/metal/gpu_counters_and_counter_sample_buffers/converting_gpu_timestamps_into_cpu_time#3730882
            // - https://developer.apple.com/documentation/metal/mtltimestamp?changes=_3
            cpu = Double(cpuSample) * 1e-9

            // Leave the gpu timestamp as-is (assuming it fits in a double).
            gpu = Double(gpuSample)
        }
        return true
    }

    override func writeQueryResults(
        logger: mglLogger,
        commandInterface : mglCommandInterface
    ) -> Bool {
        _ = commandInterface.writeDouble(data: cpu)
        _ = commandInterface.writeDouble(data: gpu)
        return true
    }
}

// ================================================================
// mglGetProtocolVersionCommand: report the command results format version (mglProtocolVersion),
// so clients can stop with a clear message when they and this app disagree on the format.
// ================================================================
class mglGetProtocolVersionCommand : mglCommand {
    override func writeQueryResults(
        logger: mglLogger,
        commandInterface : mglCommandInterface
    ) -> Bool {
        _ = commandInterface.writeUInt32(data: mglUInt32(mglProtocolVersion))
        return true
    }
}

// ================================================================
// mglSetResultsDetailCommand: turn detailed command results on (1) or off (0).
// Detailed results add drawableAcquired and the GPU pipeline stage times (in seconds) to every
// reply, starting with this command's own reply. Collecting the GPU times costs a timestamp
// readback each frame, so they are off by default and meant for profiling.
// ================================================================
class mglSetResultsDetailCommand : mglCommand {
    private let commandInterface: mglCommandInterface
    private let detail: Bool

    init?(commandInterface: mglCommandInterface) {
        guard let level = commandInterface.readUInt32() else { return nil }
        self.commandInterface = commandInterface
        self.detail = level > 0
        super.init()
    }

    override func doNondrawingWork(
        logger: mglLogger,
        view: MTKView,
        depthStencilState: mglDepthStencilState,
        colorRenderingState: mglColorRenderingState,
        renderer: mglRenderer2,
        deg2metal: inout simd_float4x4,
        targetPresentationTimestamp: CFTimeInterval?
    ) -> Bool {
        commandInterface.resultsDetail = detail
        renderer.resetGpuClockSample()
        logger.info(component: "mglSetResultsDetailCommand", details: "Detailed command results \(detail ? "on" : "off").")
        return true
    }
}
