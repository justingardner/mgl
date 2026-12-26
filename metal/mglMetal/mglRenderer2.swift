//
//  mglRenderer2.swift
//  mglMetal
//
//  Created by Benjamin Heasly on 12/22/23.
//  Copyright © 2023 GRU. All rights reserved.
//

import Foundation
import MetalKit
import QuartzCore

/*
 This mglRenderer2 processes commands and handles details of setting up Metal rendering passes for each frame.
 This takes unprocessed commands from our mglCommandInterface, but doesn't know about how the commands were created.
 This processes each command in a few steps, but doesn't worry about the details of each command:
 - doNondrawingWork() is a chance for each command to modify the state of this app and/or gather data about the system.
 - draw() is a chance for each command to draw itself as part of a rendering pass / frame.
 - this fills in success status and timing results around each command
 This reports completed commands back to our mglCommandInterface, but doesn't know what happens from there.
 */
class mglRenderer2: NSObject {
    // A logging interface that handles macOS version dependency and remembers the last error message.
    private let logger: mglLogger

    // GPU Device!
    private let device: MTLDevice
    
    // link to metalView
    var metalView: MTKView?

    // MetalDIsplayLink. On systems 14.0 and later, this
    // provides more prediction and control over frame timing
    // then allowing the MTKView to control when render updates happen
    // since it is only available 14.0, we make the variable AnyObject so
    // it will compile and work on older systems, and we provide a way
    // to get it cast as a CAMetalDisplayLInk on 14.0+ systems
    private var displayLink: AnyObject?
    // Drives drawing when the app was launched hidden (see mglLaunchedHidden)
    private var hiddenDrawTimer: Timer?
    @available(macOS 14.0, *)
    var metalDisplayLink: CAMetalDisplayLink? {
        return displayLink as? CAMetalDisplayLink
    }
    
    
    // GPU and CPU buffers where we can gather and read out detailed redering pipeline timestamps (if GPU supports).
    // We configure render passes to store timestamps in the GPU buffer, then explicitly blit the results to the CPU buffer.
    // There's supposed to be an easier API with one shared GPU buffer, but it seems not to work in general -- even on an M1 iMac!
    // https://developer.apple.com/documentation/metal/gpu_counters_and_counter_sample_buffers/converting_a_gpu_s_counter_data_into_a_readable_format
    private let gpuTimestampBuffer: MTLCounterSampleBuffer?
    private let cpuTimestampBuffer: MTLBuffer?

    // Utility to get system nano time.
    let secs = mglSecs()

    // The Metal commandQueue tells the device what to do.
    private let commandQueue: MTLCommandQueue!

    // Our command interface communicates with the client process like Matlab.
    private let commandInterface: mglCommandInterface

    // Keep track of one frame in-flight at a time.
    private var flushInFlight: mglCommand? = nil
    private var flushInFlightSemaphore = DispatchSemaphore(value: 0)

    // Number of the last presented frame ended by a flush (frame numbers start at 1).
    private var frameCount: UInt32 = 0

    // The last CPU/GPU clock sample, for converting detailed GPU stage times to seconds.
    // Written from command buffer completion handlers, so access is locked.
    private let gpuClockLock = NSLock()
    private var gpuClockSample: (cpu: Double, gpu: Double)? = nil

    // Keep track of depth and stencil state, like creating vs applying a stencil, and which stencil.
    private let depthStencilState: mglDepthStencilState

    // Keep track of color rendering state, like oncreen vs offscreen texture, and which texture.
    private let colorRenderingState: mglColorRenderingState

    // Keeps the current coordinate xform specified by the client, like screen pixels vs device visual degrees.
    private var deg2metal = matrix_identity_float4x4
    
    // For use with CTMetalDisplayLink which requires setting up the
    // renderPassDescriptor once, and updating its texture
    var onscreenRenderPassDescriptor: MTLRenderPassDescriptor?
    
    // Persistent depth/stencil storage for the CAMetalDisplayLink path.
    // Recreated when the drawable dimensions or depth/stencil format change.
    private var onscreenDepthStencilTexture: MTLTexture?

    init(logger: mglLogger, metalView: MTKView, commandInterface: mglCommandInterface) {
        self.logger = logger
        self.commandInterface = commandInterface

        // Initialize the GPU device.
        guard let device = MTLCreateSystemDefaultDevice() else {
            fatalError("GPU not available")
        }
        self.device = device
        metalView.device = device
        self.metalView = metalView
        
        // Try to set up buffers to holder detailed pipeline stage timestamps.
        // The timestamps we want are "stage boundary" timestamps before and after the vertex and fragment pipeline stages.
        // Not all OS versions and GPUs support these timestamps.
        let supportsStageBoundaryTimestamps = gpuSupportsStageBoundaryTimestamps(logger: logger, device: device)

        // We also need to check whether the GPU is capable of repording timestamps to a buffer at all.
        let timestampCounterSet = getGpuTimestampCounter(logger: logger, device: device)

        if supportsStageBoundaryTimestamps && timestampCounterSet != nil {
            // OK we can try to set up buffers for detailed pipeline timestamps.
            gpuTimestampBuffer = makeGpuTimestampBuffer(logger: logger, device: device, counterSet: timestampCounterSet!)
            cpuTimestampBuffer = makeCpuTimestampBuffer(logger: logger, device: device)
            if gpuTimestampBuffer != nil && cpuTimestampBuffer != nil {
                logger.info(component: "mglRenderer2",
                            details: "OK -- Created GPU buffer to collect detailed pipeline stage timestamps.")
            } else {
                logger.info(component: "mglRenderer2",
                            details: "Could not create GPU and CPU timestamp buffers -- frame times will be best-effort.")
            }
        } else {
            // We'll have to fall back on best-effort CPU timestamps.
            gpuTimestampBuffer = nil
            cpuTimestampBuffer = nil
            logger.info(component: "mglRenderer2",
                        details: "GPU device does not support detailed pipeline stage timestmps, frame times will be best-effort.")
        }

        // Initialize the low-level Metal command queue.
        commandQueue = device.makeCommandQueue()!

        // Inititialize 8 stencil planes and depth testing.
        metalView.depthStencilPixelFormat = .depth32Float_stencil8
        metalView.clearDepth = 1.0
        depthStencilState = mglDepthStencilState(logger: logger, device: device)

        // Initialize color rendering, default to onscreen.
        // Default gray clear color applies to onscreen presentation and offscreen rendering to texture.
        metalView.clearColor = MTLClearColor(red: 0.5, green: 0.5, blue: 0.5, alpha: 1.0)
        colorRenderingState = mglColorRenderingState(logger: logger, device: device, view: metalView)

        // init the super class
        super.init()

        // for 14.0, we are good to use a CAMetalDisplayLInk instead of MTKView
        // for controlling timing of when our rendeer is called.
        if mglLaunchedHidden {
            // A hidden window may be throttled by macOS, so draw on a timer instead of the
            // display: each tick calls the view's draw(), which calls render(). Commands are
            // read in render(), so this keeps them flowing at well above the display rate.
            logger.info(component: "mglRenderer2", details: "Using a timer to draw, because the app was launched hidden")
            metalView.isPaused = true
            metalView.enableSetNeedsDisplay = false
            metalView.delegate = self
            let timer = Timer(timeInterval: 0.001, repeats: true) { [weak metalView] _ in metalView?.draw() }
            RunLoop.main.add(timer, forMode: .common)
            self.hiddenDrawTimer = timer
        }
        else if #available(macOS 14.0, *), let metalLayer = metalView.layer as? CAMetalLayer {
            
            logger.info(component: "mglRenderer2", details: "Using CAMetalDisplayLink delegate")

            // these lines keep the metalView from calling our render function
            metalView.isPaused = true
            metalView.enableSetNeedsDisplay = false
            metalView.delegate = nil

            // Get the CAMetalDisplayLInk
            let link = CAMetalDisplayLink(metalLayer: metalLayer)
            
            // set the delegate to be this object, so that it gets its metalDisplayLInk called each frame
            link.delegate = self
            link.add(to: .current, forMode: .common)
            link.isPaused = false
            
            // set preferred frame rate
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 120, maximum: 120, preferred: 120)
            
            // keep pointer
            self.displayLink = link
            
            // for CAMetalDisplayLink updating, we keep one renderPassDescriptor and
            // update its texture its frame, rather then getting the renderPassDescriptor
            // from the view
            let renderPassDescriptor = MTLRenderPassDescriptor()

            // Color attachment
            renderPassDescriptor.colorAttachments[0].loadAction = .clear
            renderPassDescriptor.colorAttachments[0].storeAction = .store
            renderPassDescriptor.colorAttachments[0].clearColor = metalView.clearColor

            // Depth + stencil configuration (no texture yet)
            depthStencilState.configureRenderPassDescriptor(renderPassDescriptor: renderPassDescriptor)

            // Timestamp attachment setup that never changes
            setUpRenderPassGpuTimestamps(renderPassDescriptor: renderPassDescriptor)

            self.onscreenRenderPassDescriptor = renderPassDescriptor
        }
        else {
            logger.info(component: "mglRenderer2", details: "Using metalView delegate")
           // Tell the view that this class will be used as the delegate for draw() and resize() callbacks.
            metalView.isPaused = false
            metalView.enableSetNeedsDisplay = false
            metalView.delegate = self
        }

        // Get some info about the underlying layer and drawables.
        let layer = metalView.layer as? CAMetalLayer
        if layer != nil {
            logger.info(component: "mglRenderer2", details: "View's CAMetalLayer has maximumDrawableCount: \(layer!.maximumDrawableCount).")
            logger.info(component: "mglRenderer2", details: "View's CAMetalLayer has displaySyncEnabled: \(layer!.displaySyncEnabled).")
        }

        logger.info(component: "mglRenderer2", details: "Init OK.")
    }
}


// for 14.0+ add an extension that mglRenderer2 can get callbacks from CAMetalDiplayLink
@available(macOS 14.0, *)
extension mglRenderer2: CAMetalDisplayLinkDelegate {
    // this is the callback which will get called every frame, it will call renderFrame
    func metalDisplayLink(_ link: CAMetalDisplayLink,
                          needsUpdate update: CAMetalDisplayLink.Update) {
        guard let view = metalView else { return }
        // run render with the update drawable and targetPresentationTimestamp
        self.render(in: view, metalDisplayLinkDrawable: update.drawable, targetPresentationTimestamp: update.targetPresentationTimestamp)
    }
}

extension mglRenderer2: MTKViewDelegate {
    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        logger.info(component: "mglRenderer2", details: "drawableSizeWillChange \(String(describing: size))")
    }
    
    // We expect the view to be configured for "Timed updates" (the default),
    // which is the traditional way of running once per "video frame", "screen refresh", etc.
    // as described here:
    //   https://developer.apple.com/documentation/metalkit/mtkview?language=objc
    func draw(in view: MTKView) {
        // Using autoreleasepool lets us attempt to release system resources like the "drawable" as soon as we're done.
        // Apple's guidance is to do this once per frame, rather than letting it happen lazily at some later time.
        //  https://developer.apple.com/library/archive/documentation/3DDrawing/Conceptual/MTLBestPracticesGuide/Drawables.html
        autoreleasepool {
            render(in: view)
        }
    }
    
    // This is called by the view on a frame-by-frame schedule. If we are using CAMetalDisplayLink,
    // it gets called by the display link frame-by-frame and provides the drawable and targetPresentationTimestamp (see delegate above)
    private func render(in view: MTKView, metalDisplayLinkDrawable: CAMetalDrawable? = nil, targetPresentationTimestamp: CFTimeInterval? = nil) {
        // Resolve the current flush command in-flight, if any.
        // This could involve a short wait to make sure:
        //  - any previous renders to texture are done and synced for CPU access like reading / frame grabbing.
        //  - any GPU timestamp samples are synced for CPU access and reporting.
        // We don't expect to wait much, if at all.
        // But this is a sync point for consistency betweeh CPU and GPU, which in general are asynchronous.
        if flushInFlight != nil {
            waitForFlushInFlight()
            commandInterface.done(command: flushInFlight!)
            flushInFlight = nil
        }

        // Keep the frame period current, for limiting how long a batch finish waits.
        if let framesPerSecond = view.window?.screen?.maximumFramesPerSecond, framesPerSecond > 0 {
            commandInterface.framePeriod = 1.0 / Double(framesPerSecond)
        }

        // Let the command interface read new commands from the client, if any.
        // This will wait up to a new milliseconds before timing out.
        // Waiting a little is good here: it gives the client a chance to compute and send the next command.
        // If we didn't wait here, the client might miss its chance to draw into this frame,
        // so we'd drop this frame and wait all the way until the next frame before reading the next command.
        // However, we dont' want to wait forever, so this won't block indefinitely.
        commandInterface.readAny(device: device)

        // A batch finish waits for its frames' measured presentation times: report it once they are in.
        _ = commandInterface.serviceFinishBatch()
        
        // Get the next command to be processed from the command interface, if any.
        // If we don't get one this time, that's fine, we'll check again on the next frame.
        guard var command = commandInterface.next() else {
            return
        }

        // Let the command do non-drawing work, like getting and setting the state of the app.
        let nondrawingSuccess = command.doNondrawingWork(
            logger: logger,
            view: view,
            depthStencilState: depthStencilState,
            colorRenderingState: colorRenderingState,
            renderer: self,
            deg2metal: &deg2metal,
            targetPresentationTimestamp: targetPresentationTimestamp
        )
        
        // On failure, exit right away.
        if !nondrawingSuccess {
            commandInterface.done(command: command, success: false)
            return
        }
        
        // On success, check whether the command also wants to draw something.
        if command.framesRemaining <= 0 {
            // No "frames remaining" means that this nondrawing command is all done.
            commandInterface.done(command: command)
            return
        }
        
        // Yes "frames remaining" means that this command wants to draw something.  So:
        //  1. Set up a Metal rendering pass.
        //  2. Enter a tight loop to accept more commands in the same frame.
        //  3. Present the frame representing all commands until "flush".
        
        //
        // 1. Set up a Metal rendering pass.
        //
        
        // This call to view.currentDrawable accesses an expensive system resource, the "drawable".
        // Normally this is fast and not a problem.
        // But we've seen it get slow when using large amounts of video memory.
        // For example when we have 30 full-screen-sized textures loaded at once.
        // For rgba Float32 textures, 30 of these can take up about a GB of memory.
        // In this case the call duration is sometimes <1ms, sometimes ~7ms, sometimes even ~14 ms.
        // It's not entirely consistent, but the durations seem to come in runs that last for many frames or several seconds.
        // Even when in a run of ~14ms durations, we don't necessarily drop more frames than usual.
        // When we do drop a frame, this seems to kick off a new run with a different call duration, for a while.
        // We may be seeing some blocking/synchronizing on the expensive "drawable" resource.
        // We seem to be already following the guidance about the "drawable" as discussed in Apple docs:
        //   https://developer.apple.com/documentation/metalkit/mtkview
        //   https://developer.apple.com/documentation/quartzcore/cametallayer#3385893
        //   https://developer.apple.com/library/archive/documentation/3DDrawing/Conceptual/MTLBestPracticesGuide/Drawables.html
        // In particular, we're doing our rendering work inside an autoreleasepool {} block,
        // and we're not acquiring the drawable until we really are about to render a frame.
        // So, are we just finding out how to tax the system and seeing what happens in that case?
        // Does the system "know best" and we are blocking/synchronizing as expected?
        // Or is there somethign else we can do about these long call durations?
        
        // Get whether we are drawing offscreen
        let isRenderingOffscreen = colorRenderingState.isRenderingOffscreen()
        
        // Acquire drawable if rendering onscreen, nil if offscreen
        let drawable: CAMetalDrawable? = isRenderingOffscreen ? nil : (metalDisplayLinkDrawable ?? view.currentDrawable)
        
        // Validate we got a drawable when we need one
        if !isRenderingOffscreen && drawable == nil {
            logger.error(component: "mglRenderer2", details: "Could not get current drawable for onscreen rendering")
            commandInterface.done(command: command, success: false)
            return
        }

        // Record how long it took to acquire the drawable in response to this drawing command.
        let drawableAcquired = secs.get()

        // Get the appropriate render pass descriptor - UNIFIED!
        guard let renderPassDescriptor = colorRenderingState.getRenderPassDescriptor(
            view: view,
            drawable: drawable,
            onscreenRenderPassDescriptor: self.onscreenRenderPassDescriptor
        ) else {
            logger.error(component: "mglRenderer2", details: "Could not get render pass descriptor, aborting render pass.")
            commandInterface.done(command: command, success: false)
            return
        }

        // The manually created CAMetalDisplayLink descriptor needs its own
        // persistent depth/stencil attachment. The MTKView and offscreen
        // paths already supply their attachments.
        var initializeOnscreenStencil = false

        if !isRenderingOffscreen && self.onscreenRenderPassDescriptor != nil {
            guard let drawableTexture = drawable?.texture else {
                logger.error(
                    component: "mglRenderer2",
                    details: "Missing drawable texture for depth/stencil setup."
                )
                commandInterface.done(command: command, success: false)
                return
            }

            // Match the actual drawable dimensions, including Retina scaling.
            let width = drawableTexture.width
            let height = drawableTexture.height
            let pixelFormat = view.depthStencilPixelFormat

            let needsNewTexture =
                onscreenDepthStencilTexture == nil ||
                onscreenDepthStencilTexture?.width != width ||
                onscreenDepthStencilTexture?.height != height ||
                onscreenDepthStencilTexture?.pixelFormat != pixelFormat

            if needsNewTexture {
                let textureDescriptor = MTLTextureDescriptor.texture2DDescriptor(
                    pixelFormat: pixelFormat,
                    width: width,
                    height: height,
                    mipmapped: false
                )
                textureDescriptor.storageMode = .private
                textureDescriptor.usage = .renderTarget

                guard let texture = device.makeTexture(descriptor: textureDescriptor) else {
                    logger.error(
                        component: "mglRenderer2",
                        details: "Could not allocate onscreen depth/stencil texture."
                    )
                    commandInterface.done(command: command, success: false)
                    return
                }

                texture.label = "mglMetal onscreen depth/stencil"
                onscreenDepthStencilTexture = texture
                initializeOnscreenStencil = true

                logger.info(
                    component: "mglRenderer2",
                    details: "Created onscreen depth/stencil texture \(width)x\(height). Existing stencil masks must be recreated."
                )
            }

            // Depth and stencil share one combined-format texture.
            renderPassDescriptor.depthAttachment.texture = onscreenDepthStencilTexture
            renderPassDescriptor.stencilAttachment.texture = onscreenDepthStencilTexture

            // Depth starts fresh each pass; stencil masks persist separately.
            renderPassDescriptor.depthAttachment.loadAction = .clear
            renderPassDescriptor.depthAttachment.storeAction = .dontCare
            renderPassDescriptor.depthAttachment.clearDepth = view.clearDepth
        }

        // Stencil configuration depends on the current creation/testing state.
        // Apply it every pass, even when reusing a cached descriptor.
        depthStencilState.configureRenderPassDescriptor(
            renderPassDescriptor: renderPassDescriptor
        )

        // Newly allocated texture contents are undefined. Clear all stencil
        // bits on its first pass, before any mask geometry is drawn.
        // Do this after state configuration so its .load does not override us.
        if initializeOnscreenStencil {
            renderPassDescriptor.stencilAttachment.loadAction = .clear
            renderPassDescriptor.stencilAttachment.clearStencil = 0
        }

        // Timestamp attachment configuration is safe to repeat each pass.
        setUpRenderPassGpuTimestamps(renderPassDescriptor: renderPassDescriptor)
        
        // The command buffer and render encoder are how we instruct the GPU to draw things on each frame.
        guard let commandBuffer = commandQueue.makeCommandBuffer(),
              let renderEncoder = commandBuffer.makeRenderCommandEncoder(descriptor: renderPassDescriptor) else {
            logger.error(component: "mglRenderer2", details: "Could not get command buffer and renderEncoder from the command queue, aborting render pass.")
            commandInterface.done(command: command, success: false)
            return
        }
        depthStencilState.configureRenderEncoder(renderEncoder: renderEncoder)
        
        // Attach our view transform to the same location expected by all vertex shaders (our convention).
        renderEncoder.setVertexBytes(&deg2metal, length: MemoryLayout<float4x4>.stride, index: 1)
        
        //
        // 2. Enter a tight loop to accept more commands in the same frame.
        //

        while !(command is mglFlushCommand) {

            // Here at the top of the tight loop, this command is either:
            //  - the command received above with framesRemaining > 0, which initiated this frame's tight loop
            //  - another command received below which is being processed as part of the same frame
            command.results.drawableAcquired = drawableAcquired
            let drawSuccess = command.draw(
                logger: logger,
                view: view,
                depthStencilState: depthStencilState,
                colorRenderingState: colorRenderingState,
                deg2metal: &deg2metal,
                targetPresentationTimestamp: targetPresentationTimestamp,
                renderEncoder: renderEncoder
            )
            
            // On failure, end the frame.
            if !drawSuccess {
                commandInterface.done(command: command, success: false)
                renderEncoder.endEncoding()
                colorRenderingState.finishDrawing(commandBuffer: commandBuffer, drawable: drawable)
                if let drawable = drawable { commandBuffer.present(drawable) }
                commandBuffer.commit()
                return
            }
            
            // On success, count the command as having drawn a frame.
            command.framesRemaining -= 1
            
            // We have special case for "repeating" commands which draw across multiple frames.
            if command.framesRemaining > 0 {
                // Done adding drawing commands for this frame.
                renderEncoder.endEncoding()
                
                // If supported by OS and GPU, resolve pipeline stage timestamps gethered during the render pass.
                resolveRenderPassGpuTimestamps(commandBuffer: commandBuffer, command: command)
                
                // Set up this command as the flush command in-flight.
                // JG: This was not working as originally written because
                // the callback fro each frame needed to be given an
                // independent variable to report the presentedTime in
                // otherwise it would write over the old ones, and since
                // order is not guaranteed would give weird results. So, now
                // call the one that is written in mglCommandModel which
                // properly keeps an array of presentedTimes
                command.setUpFlushInFlight(renderer: self, drawable: drawable, commandBuffer: commandBuffer)
                
                // Present this frame.
                colorRenderingState.finishDrawing(commandBuffer: commandBuffer, drawable: drawable)
                if let drawable = drawable { commandBuffer.present(drawable) }
                commandBuffer.commit()
                
                // And also re-add this command so it will be the one processed on the next frame.
                commandInterface.addNext(command: command)
                return
            }
            
            // Normal, non-repeating commands can just be done now.
            commandInterface.done(command: command)
            
            // Tight loop: wait for the next command here in the same frame.
            // At this point we assume the client has sent another command, or intends to soon.
            // We don't want to exit the frame early on a race condition, so we are willing to block and wait.
            commandInterface.awaitNext(device: device)
            if let nextCommand = commandInterface.next() {
                command = nextCommand
                
                // Let the next command get or set app state, even during the frame tight loop.
                let nextNondrawingSuccess = command.doNondrawingWork(
                    logger: logger,
                    view: view,
                    depthStencilState: depthStencilState,
                    colorRenderingState: colorRenderingState,
                    renderer: self,
                    deg2metal: &deg2metal,
                    targetPresentationTimestamp: targetPresentationTimestamp
                )
                
                // On failure, end the frame.
                if !nextNondrawingSuccess {
                    commandInterface.done(command: command, success: false)
                    renderEncoder.endEncoding()
                    colorRenderingState.finishDrawing(commandBuffer: commandBuffer, drawable: drawable)
                    if let drawable = drawable { commandBuffer.present(drawable) }
                    commandBuffer.commit()
                    return
                }
                
            } else {
                // This is unexpected, maybe the client disconnected or sent bad data.
                // Just end the frame.
                commandInterface.done(command: command, success: false)
                renderEncoder.endEncoding()
                colorRenderingState.finishDrawing(commandBuffer: commandBuffer, drawable: drawable)
                if let drawable = drawable { commandBuffer.present(drawable) }
                commandBuffer.commit()
                return
            }
        }
        
        //
        // 3. Present the frame representing all commands until "flush".
        //

        // This command is the flush command that got us out of the frame tight loop.
        command.results.drawableAcquired = drawableAcquired
        command.framesRemaining -= 1
        
        // Done adding drawing commands for this frame.
        renderEncoder.endEncoding()
        
        // If supported by OS and GPU, resolve pipeline stage timestamps gethered during the render pass.
        resolveRenderPassGpuTimestamps(commandBuffer: commandBuffer, command: command)
        
        // Set up this command as the flush command in-flight.
        // We'll report this to the client at the start of the next frame's render() call.
        setUpFlushInFlight(drawable: drawable, commandBuffer: commandBuffer, command: command, targetPresentationTimestamp: targetPresentationTimestamp)
        
        // Present this frame.
        colorRenderingState.finishDrawing(commandBuffer: commandBuffer, drawable: drawable)
        if let drawable = drawable { commandBuffer.present(drawable) }
        commandBuffer.commit()

    }
    
    // Wait for a flush command in-flight, as set up by setUpFlushInFlight().
    // This waits until we know the command is complete and records a completion timesetamp.
    private func waitForFlushInFlight() {
        // Don't start the next command until the previous frame is done processing.
        // We don't expect this wait to be long, if at all.
        flushInFlightSemaphore.wait()
    }
    
    // Set up a flush command as being in-flight, which means:
    // The client may be blocked, waiting for this command to be complete.
    // We report it as complete once the GPU has finished the frame, at the start of the next
    // frame's render() call. The frame is usually not on screen yet then, so the reply carries
    // the frame's number and the time the system intends to show it (presentationTarget, from
    // CAMetalDisplayLink, 0 without it). The time it was actually shown arrives with a later
    // reply, from this drawable's own presented handler (see mglPresentationLedger).
    private func setUpFlushInFlight(drawable: MTLDrawable?, commandBuffer: MTLCommandBuffer, command: mglCommand, targetPresentationTimestamp: CFTimeInterval?) {
        if let drawable = drawable {
            frameCount &+= 1
            if frameCount == 0 { frameCount = 1 }
            let frameNumber = frameCount
            command.results.frameNumber = frameNumber
            command.results.presentationTarget = targetPresentationTimestamp ?? 0.0
            if #available(macOS 10.15.4, *) {
                // presentedTime is on the same host clock as mglSecs, and 0 when macOS did not show the drawable.
                let presentations = commandInterface.presentations
                presentations.expect(frameNumber: frameNumber, now: secs.get())
                drawable.addPresentedHandler { drawable in
                    presentations.record(frameNumber: frameNumber, time: drawable.presentedTime)
                }
            }
        }
        
        // Setting flushInFlight will make us wait for completion at the start of the next frame's render() call.
        // So, always pair setting flushInFlight with a semaphore signal().
        // In this case, let the system call back when the command is all done processing, and signal then.
        // Note: "done processing" means ready to present on the screen,
        // but actual presentation on the screen may happen later, on the system's schedule.
        commandBuffer.addCompletedHandler { [flushInFlightSemaphore] commandBuffer in
            flushInFlightSemaphore.signal()
        }
        self.flushInFlight = command
    }
    
    /*
     Set up the current render pass to record detailed pipeline stage timestamps, if supported by OS and GPU.
     This only seems to be available on macOS 11.0 and later (Big Sur 2020).
     */
    private func setUpRenderPassGpuTimestamps(renderPassDescriptor: MTLRenderPassDescriptor) {
        guard let gpuTimestampBuffer = self.gpuTimestampBuffer else {
            return
        }
        
        if #available(macOS 11.0, *) {
            guard let sampleAttachment = renderPassDescriptor.sampleBufferAttachments[0] else {
                return
            }
            // Sample GPU stage times only for detailed results (profiling).
            sampleAttachment.sampleBuffer = commandInterface.resultsDetail ? gpuTimestampBuffer : nil
            sampleAttachment.startOfVertexSampleIndex = 0
            sampleAttachment.endOfVertexSampleIndex = 1
            sampleAttachment.startOfFragmentSampleIndex = 2
            sampleAttachment.endOfFragmentSampleIndex = 3
        }
    }
    
    /*
     Resolve detailed pipeline state timestamps from the GPU buffer to the CPU buffer.
     This only seems to be available on macOS 11.0 and later (Big Sur 2020).
     */
    private func resolveRenderPassGpuTimestamps(commandBuffer: MTLCommandBuffer, command: mglCommand) {
        guard commandInterface.resultsDetail,
              let gpuTimestampBuffer = self.gpuTimestampBuffer,
              let cpuTimestampBuffer = self.cpuTimestampBuffer else {
            return
        }
        
        if #available(macOS 11.0, *) {
            // Explicitly blit recorded timestamps from the GPU's private buffer to the CPU buffer we can read.
            // Doing this explicitly with two buffers and a blit seems to be the more reliable of two documented approaches:
            // https://developer.apple.com/documentation/metal/gpu_counters_and_counter_sample_buffers/converting_a_gpu_s_counter_data_into_a_readable_format
            guard let bltCommandEncoder = commandBuffer.makeBlitCommandEncoder() else {
                return
            }
            bltCommandEncoder.resolveCounters(gpuTimestampBuffer, range: 0..<4, destinationBuffer: cpuTimestampBuffer, destinationOffset: 0)
            bltCommandEncoder.endEncoding()
            
            // The GPU timestamps will be recorded and blited later, while the render pass is executing.
            // This callback will run afterwards, when we expect the data to be available.
            commandBuffer.addCompletedHandler { [weak self, cpuTimestampBuffer, command] commandBuffer in
                // Copy each timestamp sample into the given command's timing results, converted to
                // seconds on the mglSecs clock. This uses the sample buffer array indexes we
                // specified above in setUpRenderPassGpuTimestamps().
                guard let strongSelf = self else { return }
                let elementSize = MemoryLayout<MTLCounterResultTimestamp>.size
                var samples = [MTLCounterResultTimestamp](repeating: MTLCounterResultTimestamp(timestamp: 0), count: 4)
                memcpy(&samples, cpuTimestampBuffer.contents(), 4 * elementSize)
                let seconds = strongSelf.gpuTimesToSeconds(samples.map { Double($0.timestamp) })
                command.results.vertexStart = seconds[0]
                command.results.vertexEnd = seconds[1]
                command.results.fragmentStart = seconds[2]
                command.results.fragmentEnd = seconds[3]
            }
        }
    }
}

// ================================================================
// Converting GPU stage times to seconds
// ================================================================
extension mglRenderer2 {
    // ================================================================
    // Start GPU time conversion afresh from a new CPU/GPU clock sample (when detailed results start).
    func resetGpuClockSample() {
        let sample = sampleGpuClock()
        gpuClockLock.lock(); defer { gpuClockLock.unlock() }
        gpuClockSample = sample
    }

    // ================================================================
    // One CPU/GPU clock sample from the same moment, CPU in seconds (mglSecs clock), GPU in its own units.
    private func sampleGpuClock() -> (cpu: Double, gpu: Double)? {
        guard #available(macOS 11.0, *) else { return nil }
        let (cpu, gpu) = device.sampleTimestamps()
        return (Double(cpu) * 1e-9, Double(gpu))
    }

    // ================================================================
    // Convert GPU times from a finished frame to seconds, interpolating between the clock sample
    // taken when the previous frame finished and one taken now (as in Apple's "Converting GPU
    // timestamps into CPU time"). Times of 0 mean no data and stay 0.
    func gpuTimesToSeconds(_ gpuTimes: [Double]) -> [Double] {
        guard let now = sampleGpuClock() else { return gpuTimes.map { _ in 0.0 } }
        gpuClockLock.lock()
        let before = gpuClockSample
        gpuClockSample = now
        gpuClockLock.unlock()
        guard let before = before, now.gpu > before.gpu else { return gpuTimes.map { _ in 0.0 } }
        let scale = (now.cpu - before.cpu) / (now.gpu - before.gpu)
        return gpuTimes.map { $0 == 0 ? 0.0 : before.cpu + ($0 - before.gpu) * scale }
    }
}

/*
 Check whether the GPU device supports timestamp stampling at pipeline stage boundaries.
 I.e., can we gather start and end of vertex and fragment pipeline stages?
 This only seems to be available on macOS 11.0 and later (Big Sur 2020).
 */
private func gpuSupportsStageBoundaryTimestamps(logger: mglLogger, device: MTLDevice) -> Bool {
    if #available(macOS 11.0, *) {
        // Report all the supported boundaries.
        let allBoundaries: [MTLCounterSamplingPoint: String] = [.atStageBoundary: "atStageBoundary",
                                                                .atDrawBoundary: "atDrawBoundary",
                                                                .atBlitBoundary: "atBlitBoundary",
                                                                .atDispatchBoundary: "atDispatchBoundary",
                                                                .atTileDispatchBoundary: "atTileDispatchBoundary"]
        for (boundary, name) in allBoundaries {
            let boundarySupported = device.supportsCounterSampling(boundary)
            if boundarySupported {
                logger.info(component: "mglRenderer2",
                            details: "GPU device \"\(device.name)\" supports sampling at boundary \(name).")
            } else {
                logger.info(component: "mglRenderer2",
                            details: "GPU device \"\(device.name)\" does not support sampling at boundary \(name).")
            }
        }

        // Check the one we're specifically interested in.
        return device.supportsCounterSampling(.atStageBoundary)
    } else {
        logger.info(component: "mglRenderer2",
                    details: "GPU processing stage timestamps are only available on macOS 11.0 or later.")
        return false
    }
}

/*
 Check which counter sets and counters the GPU device supports.
 If the timestamp counter is available, return its counter set so we can use it to gather detailed frame timing.
 */
private func getGpuTimestampCounter(logger: mglLogger, device: MTLDevice) -> MTLCounterSet? {
    guard let counterSets = device.counterSets else {
        logger.info(component: "mglRenderer2",
                    details: "GPU device \"\(device.name)\" doesn't support any counter sets.")
        return nil
    }

    var timestampCounterSet: MTLCounterSet? = nil
    for counterSet in counterSets {
        for counter in counterSet.counters {
            logger.info(component: "mglRenderer2",
                        details: "GPU device \"\(device.name)\" supports counter set \"\(counterSet.name)\" with counter \"\(counter.name)\".")

            if counterSet.name == MTLCommonCounterSet.timestamp.rawValue && counter.name == MTLCommonCounter.timestamp.rawValue {
                timestampCounterSet = counterSet
            }
        }
    }
    return timestampCounterSet
}

/*
 Create a new GPU buffer where we can store detailed pipline stage timestamps.
 The buffer will be "private" for GPU access only.
 The buffer will store 4 timestamps: vertex stage start and end, plus fragment stage start and end.
 */
private func makeGpuTimestampBuffer(logger: mglLogger, device: MTLDevice, counterSet: MTLCounterSet) -> MTLCounterSampleBuffer? {
    let descriptor = MTLCounterSampleBufferDescriptor()
    descriptor.counterSet = counterSet
    descriptor.storageMode = .private
    descriptor.sampleCount = 4
    guard let buffer = try? device.makeCounterSampleBuffer(descriptor: descriptor) else {
        logger.error(component: "mglRenderer2", details: "Device failed to create a GPU counter sample buffer.")
        return nil
    }
    return buffer
}

/*
 Create a new CPU buffer where we can read out detailed pipline stage timestamps.
 The buffer will be "shared" for GPU as well as CPU access.
 The buffer will store 4 timestamps: vertex stage start and end, plus fragment stage start and end.
 */
private func makeCpuTimestampBuffer(logger: mglLogger, device: MTLDevice) -> MTLBuffer? {
    let counterBufferLength = MemoryLayout<MTLCounterResultTimestamp>.size * 4
    guard let buffer = device.makeBuffer(length: counterBufferLength, options: .storageModeShared) else {
        logger.error(component: "mglRenderer2", details: "Device failed to create a CPU counter sample buffer.")
        return nil
    }
    return buffer
}
