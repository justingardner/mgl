//
//  mglColorRenderingConfig.swift
//  mglMetal
//
//  Created by Benjamin Heasly on 5/2/22.
//  Copyright © 2022 GRU. All rights reserved.
//

import Foundation
import MetalKit

// structure for keeping track of text drawing parameters
struct mglTextRenderingParameters {
    // Match the current Python textCreate() defaults.
    var fontName: String = "Helvetica"
    var fontSize: Float = 40.0

    // Match Python's padding = 11.
    var paddingPixels: UInt32 = 11

    // Likely the current validateColor(None) behavior.
    var foregroundRed: Float = 1.0
    var foregroundGreen: Float = 1.0
    var foregroundBlue: Float = 1.0
    var foregroundAlpha: Float = 1.0

    // Match:
    // Image.new("RGBA", size, (0, 0, 0, 0))
    var backgroundRed: Float = 0.0
    var backgroundGreen: Float = 0.0
    var backgroundBlue: Float = 0.0
    var backgroundAlpha: Float = 0.0
}
//\/\/\/\/\/\/\/\/\/\/\/\/\/\/
// Color management types
//\/\/\/\/\/\/\/\/\/\/\/\/\/\/
// How macOS treats what we draw. With .system the view's layer is tagged as
// sRGB (the MTKView default), so macOS (ColorSync) converts every frame from
// sRGB to the profile of the display the window is on. With .none the layer
// has no colorspace, so drawn values go to the display unchanged (apart from
// the gamma table), which is what calibrated displays need.
enum mglColorManagementMode: UInt32 {
    case system = 0
    case none = 1
}

// The color space that a texture's or movie's values are encoded in, such as
// sRGB or Rec.709: a matrix from linear source rgb to CIE XYZ, and the source
// tone curve as ICC parametric curve parameters, curve0 = (g, a, b, c) and
// curve1 = (d, e, f, unused): linear = (a*v+b)^g + e for v >= d, else c*v + f.
struct mglSourceColorSpace {
    var toXYZ: simd_float3x3
    var curve0: simd_float4
    var curve1: simd_float4
}

// Parameters passed to fragment_textures. Must match mglColorConversion in mglShaders.metal.
struct mglColorConversion {
    var matrix: simd_float3x3 = matrix_identity_float3x3
    var curve0: simd_float4 = simd_float4(1, 1, 0, 0)
    var curve1: simd_float4 = simd_float4(0, 0, 0, 0)
    var tableLow: simd_float4 = simd_float4(0, 0, 0, 0)
    var tableHigh: simd_float4 = simd_float4(1, 1, 1, 0)
    var enabled: UInt32 = 0
    var lutLength: UInt32 = 2
    var tableSize: UInt32 = 0
}

/*
 mglColorRenderingState keeps track the current color rendering state for the app, including:
 - whether we're rendering to screen or to an offscreen texture
 - how to set up a rendering pass for screen or texture
 - depth and stencil textures that correspond to the color rendering target

 Color rendering config needs to be applied at a couple of points for each render pass.
 At each point we need to be consistent about what state we're in and which texture to target.
 mglColorRenderingState encloses the state-dependent consistency with a polymorphic/strategy approach,
 which seems nicer than having lots of conditionals in the render pass setup code.
 mglRenderer just needs to call mglColorRenderingState methods at the right times.
 */
class mglColorRenderingState {
    private let logger: mglLogger
    
    // The Metal library that holds our compiled shaders.
    private let library: MTLLibrary
    
    // The usual config for on-screen rendering.
    private var onscreenRenderingConfig: mglColorRenderingConfig!
    
    // The current config might be onscreenRenderingConfig, or one targeting a specific texture.
    private var currentColorRenderingConfig: mglColorRenderingConfig!
    
    // A collection of user-managed textures to render to and/or blt to screen.
    private var textureSequence = UInt32(1)
    private var textures : [UInt32: MTLTexture] = [:]
    
    // Current/default parameters used when creating text textures.
    private var textRenderingParameters = mglTextRenderingParameters()

    // A collection of user-managed movies (stored as AVPlayerItems) that
    // can be rendered to the screen
    private var movieSequence = UInt32(1)
    private var movies : [UInt32: mglMovie] = [:]

    // Color management (see mglColorManagementCommands.swift). The mode sets how
    // macOS treats drawn values. The display conversion (from CIE XYZ to linear
    // display rgb, then the encode lookup table to drawn values) is used to show
    // textures and movies whose values are in a source color space.
    private(set) var colorManagementMode: mglColorManagementMode = .system
    private var displayFromXYZ = matrix_identity_float3x3
    private var encodeLUT: MTLTexture!
    private var encodeLUTLength = UInt32(2)
    // n x n x n color table from linear display rgb to the values to draw (see mglSetDisplayColorTable)
    private var colorTable: MTLTexture!
    private var colorTableSize = UInt32(0)
    private var colorTableLow = simd_float4(0, 0, 0, 0)
    private var colorTableHigh = simd_float4(1, 1, 1, 0)
    private var displayConversionEnabled = false
    private var textureColorSpaces: [UInt32: mglSourceColorSpace] = [:]

    init(logger: mglLogger, device: MTLDevice, view: MTKView) {
        self.logger = logger
        
        guard let library = device.makeDefaultLibrary() else {
            fatalError("Could not create Metal shader library!")
        }
        self.library = library
        
        // Default to onscreen rendering config.
        guard let onscreenRenderingConfig = mglOnscreenRenderingConfig(
            logger: logger,
            device: device,
            library: library,
            view: view
        ) else {
            fatalError("Could not create onscreen rendering config, got nil!")
        }
        self.onscreenRenderingConfig = onscreenRenderingConfig
        self.currentColorRenderingConfig = onscreenRenderingConfig

        // An identity encode table, so the texture shader always has one bound.
        guard let identityLUT = makeEncodeLUT(device: device, values: [0, 0, 0, 1, 1, 1]) else {
            fatalError("Could not create color conversion lookup table!")
        }
        self.encodeLUT = identityLUT

        // An unused 1 x 1 x 1 color table, so the texture shader always has one bound.
        guard let emptyTable = makeColorTable(device: device, size: 1, values: [0, 0, 0]) else {
            fatalError("Could not create color table!")
        }
        self.colorTable = emptyTable
    }
    
    // Collaborate with mglRenderer to set up a render pass.
    func getRenderPassDescriptor(view: MTKView) -> MTLRenderPassDescriptor? {
        return currentColorRenderingConfig.getRenderPassDescriptor(view: view)
    }
    
    // JG: THis is the new one, which works with both MTKView and metalDisplayLink
    func getRenderPassDescriptor(
        view: MTKView,
        drawable: CAMetalDrawable?,
        onscreenRenderPassDescriptor: MTLRenderPassDescriptor?
    ) -> MTLRenderPassDescriptor? {
        if currentColorRenderingConfig is mglOffScreenTextureRenderingConfig {
            // Rendering offscreen - drawable and onscreenRenderPassDescriptor are ignored
            return currentColorRenderingConfig.getRenderPassDescriptor(view: view)
        } else {
            // Rendering onscreen, onscreenRenderPassDescriptor will be nil for
            // old MTKView pathway, as it is only initialized in metalDisplayLInk
            if let onscreenDescriptor = onscreenRenderPassDescriptor {
                // CAMetalDisplayLink path - update pre-configured descriptor
                guard let drawableTexture = drawable?.texture else {
                    logger.error(component: "mglColorRenderingState", details: "Onscreen rendering requires a drawable with texture")
                    return nil
                }
                onscreenDescriptor.colorAttachments[0].texture = drawableTexture
                onscreenDescriptor.colorAttachments[0].clearColor = view.clearColor
                return onscreenDescriptor
            } else {
                // MTKView path - get fresh descriptor from view
                return currentColorRenderingConfig.getRenderPassDescriptor(view: view)
            }
        }
    }

    
    // Collaborate with mglRenderer to set up a render pass.
    func finishDrawing(commandBuffer: MTLCommandBuffer, drawable: CAMetalDrawable?) {
        return currentColorRenderingConfig.finishDrawing(commandBuffer: commandBuffer, drawable: drawable)
    }
    
    // Collaborate with mglRenderer to set up a render pass.
    func getDotsPipelineState() -> MTLRenderPipelineState {
        return currentColorRenderingConfig.dotsPipelineState
    }
    
    // Collaborate with mglRenderer to set up a render pass.
    func getArcsPipelineState() -> MTLRenderPipelineState {
        return currentColorRenderingConfig.arcsPipelineState
    }
    
    // Collaborate with mglRenderer to set up a render pass.
    func getTexturePipelineState() -> MTLRenderPipelineState {
        return currentColorRenderingConfig.texturePipelineState
    }
    
    // Collaborate with mglRenderer to set up a render pass.
    func getVerticesWithColorPipelineState() -> MTLRenderPipelineState {
        return currentColorRenderingConfig.verticesWithColorPipelineState
    }
    
    // Let mglRenderer grab the current fame from a texture target.
    func frameGrab() -> (width: Int, height: Int, pointer: UnsafeMutablePointer<Float>?) {
        return currentColorRenderingConfig.frameGrab()
    }
    
    // Select a pixel format for onscreen rendering.
    func setOnscreenColorPixelFormat(view: MTKView, pixelFormat: MTLPixelFormat) -> Bool {
        view.colorPixelFormat = pixelFormat
        // keep the color management mode with the new pixel format
        applyColorManagement(view: view)
        
        // Recreate the onscreen color rendering config so that render pipelines will use the new color pixel format.
        guard let device = view.device,
              let newOnscreenRenderingConfig = mglOnscreenRenderingConfig(
                logger: logger,
                device: device,
                library: library,
                view: view
              ) else {
            logger.error(component: "mglColorRenderingState", details: "Could not create onscreen rendering config for pixel format \(String(describing: view.colorPixelFormat)).")
            return false
        }
        
        if (self.currentColorRenderingConfig is mglOnscreenRenderingConfig) {
            // Start using the new config right away!
            self.currentColorRenderingConfig = newOnscreenRenderingConfig
        }
        
        // Remember the new onscreen config for later, even if we're currently rendering offscreen.
        self.onscreenRenderingConfig = newOnscreenRenderingConfig
        
        return true
    }
    
    // Default back to onscreen rendering.
    func setOnscreenRenderingTarget() -> Bool {
        currentColorRenderingConfig = onscreenRenderingConfig
        return true
    }
    
    // Check whether we're currently rendering to an offscreen texture
    func isRenderingOffscreen() -> Bool {
        return currentColorRenderingConfig is mglOffScreenTextureRenderingConfig
    }

    // Should we configure depth/stencil and timestamps?
    // Returns true if we need to configure (offscreen OR MTKView path)
    // Returns false if already pre-configured (CAMetalDisplayLink onscreen path)
    func needsRenderPassConfiguration(onscreenRenderPassDescriptor: MTLRenderPassDescriptor?) -> Bool {
        // If rendering offscreen, always need to configure
        if currentColorRenderingConfig is mglOffScreenTextureRenderingConfig {
            return true
        }
         
        // If rendering onscreen with CAMetalDisplayLink (has pre-configured descriptor), don't need to configure
        if onscreenRenderPassDescriptor != nil {
            return false  // Already configured in init
        }
         
        // MTKView path (no pre-configured descriptor), need to configure
        return true
    }

    // Use the given texture as an offscreen rendering target.
    func setRenderTarget(view: MTKView, targetTexture: MTLTexture) -> Bool {
        guard let device = view.device,
              let newTextureRenderingConfig = mglOffScreenTextureRenderingConfig(
                logger: logger,
                device: device,
                library: library,
                view: view,
                texture: targetTexture
              ) else {
            logger.error(component: "mglColorRenderingState", details: "Could not create offscreen rendering config, got nil.")
            return false
        }
        currentColorRenderingConfig = newTextureRenderingConfig
        return true
    }
    
    // Report the size of the onscreen drawable or offscreen texture.
    func getSize(view: MTKView) -> (Float, Float) {
        return currentColorRenderingConfig.getSize(view: view)
    }
    
    // Add a new texture to the available blt sources and render targets.
    func addTexture(texture: MTLTexture) -> UInt32 {
        // Consume a texture number from the bookkeeping sequence.
        let consumedTextureNumber = textureSequence
        textures[consumedTextureNumber] = texture
        textureSequence += 1
        return consumedTextureNumber
    }
    
    // Get an existing texture from the collection, if one exists with the given number.
    func getTexture(textureNumber: UInt32) -> MTLTexture? {
        guard let texture = textures[textureNumber] else {
            logger.error(component: "mglColorRenderingState", details: "Can't get invalid texture number \(textureNumber), valid numbers are \(String(describing: textures.keys))")
            return nil
        }
        return texture
    }
    
    // Remove and return an existing texture from the collection, if one exists with the given number.
    func removeTexture(textureNumber: UInt32) -> MTLTexture? {
        guard let texture = textures.removeValue(forKey: textureNumber) else {
            logger.error(component: "mglColorRenderingState", details: "Can't remove invalid texture number \(textureNumber), valid numbers are \(String(describing: textures.keys))")
            return nil
        }
        
        textureColorSpaces.removeValue(forKey: textureNumber)
        logger.info(component: "mglColorRenderingState", details: "Removed texture number \(textureNumber), remaining numbers are \(String(describing: textures.keys))")
        return texture
    }
    
    func getTextureCount() -> UInt32 {
        return UInt32(textures.count)
    }
    
    func getTextureNumbers() -> Array<UInt32> {
        return Array(textures.keys).sorted()
    }
    
    // Get a snapshot of the current parameters for creating text textures.
    func getTextRenderingParameters() -> mglTextRenderingParameters {
        return textRenderingParameters
    }
    
    // Replace all current text-rendering parameters.
    //
    // Future commands can:
    // 1. get the current parameters,
    // 2. modify selected fields,
    // 3. set the complete updated parameter value back here.
    func setTextRenderingParameters(
        parameters: mglTextRenderingParameters
    ) -> Bool {
        guard !parameters.fontName.isEmpty else {
            logger.error(
                component: "mglColorRenderingState",
                details: "Cannot set text rendering parameters with an empty font name."
            )
            return false
        }

        guard parameters.fontSize.isFinite, parameters.fontSize > 0 else {
            logger.error(
                component: "mglColorRenderingState",
                details: "Cannot set text rendering parameters with invalid font size \(parameters.fontSize)."
            )
            return false
        }

        let colorValues = [
            parameters.foregroundRed,
            parameters.foregroundGreen,
            parameters.foregroundBlue,
            parameters.foregroundAlpha,
            parameters.backgroundRed,
            parameters.backgroundGreen,
            parameters.backgroundBlue,
            parameters.backgroundAlpha
        ]

        guard colorValues.allSatisfy({ $0.isFinite }) else {
            logger.error(
                component: "mglColorRenderingState",
                details: "Cannot set text rendering parameters with non-finite color values."
            )
            return false
        }

        textRenderingParameters = parameters
        return true
    }
    
    //\/\/\/\/\/\/\/\/\/\/\/\/\/\/
    // Color management
    //\/\/\/\/\/\/\/\/\/\/\/\/\/\/
    // Set whether macOS color manages what we draw (see mglColorManagementMode).
    func setColorManagement(view: MTKView, mode: mglColorManagementMode) -> Bool {
        colorManagementMode = mode
        applyColorManagement(view: view)
        logger.info(component: "mglColorRenderingState", details: "Color management \(mode), view colorspace \(getColorSpaceName(view: view))")
        return true
    }

    // Tag the view's layer for the current color management mode.
    private func applyColorManagement(view: MTKView) {
        switch colorManagementMode {
        case .none: view.colorspace = nil
        case .system: view.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        }
    }

    // Name of the colorspace the view's layer is tagged with, or "none" for no color matching.
    func getColorSpaceName(view: MTKView) -> String {
        guard let colorspace = view.colorspace else { return "none" }
        return (colorspace.name as String?) ?? "unnamed"
    }

    // Make an encode lookup table texture from interleaved r,g,b values (n entries of 3).
    private func makeEncodeLUT(device: MTLDevice, values: [Float]) -> MTLTexture? {
        let n = values.count / 3
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float, width: n, height: 1, mipmapped: false)
        descriptor.usage = .shaderRead
        guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }
        var rgba = [Float](repeating: 1, count: n * 4)
        for i in 0..<n {
            rgba[i * 4] = values[i * 3]
            rgba[i * 4 + 1] = values[i * 3 + 1]
            rgba[i * 4 + 2] = values[i * 3 + 2]
        }
        texture.replace(region: MTLRegionMake2D(0, 0, n, 1), mipmapLevel: 0, withBytes: rgba, bytesPerRow: n * 4 * MemoryLayout<Float>.size)
        return texture
    }

    // Set the display side of the conversion of textures and movies: the matrix from CIE XYZ to
    // linear display rgb and the encode table (interleaved r,g,b of n >= 2 entries from linear
    // 0 to 1) that gives the value to draw for each linear value. Disabled, textures and movies
    // are drawn with their values unchanged.
    func setDisplayColorConversion(device: MTLDevice, enabled: Bool, fromXYZ: simd_float3x3, lut: [Float]) -> Bool {
        if enabled {
            guard lut.count >= 6, lut.count % 3 == 0, lut.allSatisfy({ $0.isFinite }) else {
                logger.error(component: "mglColorRenderingState", details: "Color conversion lookup table needs at least 2 finite r,g,b entries, got \(lut.count) values")
                return false
            }
            guard let texture = makeEncodeLUT(device: device, values: lut) else {
                logger.error(component: "mglColorRenderingState", details: "Could not create color conversion lookup table")
                return false
            }
            encodeLUT = texture
            encodeLUTLength = UInt32(lut.count / 3)
            displayFromXYZ = fromXYZ
        }
        displayConversionEnabled = enabled
        return true
    }

    private func makeColorTable(device: MTLDevice, size n: Int, values: [Float]) -> MTLTexture? {
        let descriptor = MTLTextureDescriptor()
        descriptor.textureType = .type3D
        descriptor.pixelFormat = .rgba32Float
        descriptor.width = n
        descriptor.height = n
        descriptor.depth = n
        descriptor.usage = .shaderRead
        guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }
        let count = n * n * n
        var rgba = [Float](repeating: 1, count: count * 4)
        for i in 0..<count {
            rgba[i * 4] = values[i * 3]
            rgba[i * 4 + 1] = values[i * 3 + 1]
            rgba[i * 4 + 2] = values[i * 3 + 2]
        }
        let bytesPerRow = n * 4 * MemoryLayout<Float>.size
        texture.replace(region: MTLRegionMake3D(0, 0, 0, n, n, n), mipmapLevel: 0, slice: 0, withBytes: rgba, bytesPerRow: bytesPerRow, bytesPerImage: bytesPerRow * n)
        return texture
    }

    // Set the n x n x n color table that gives the values to draw for linear display rgb, used
    // instead of the encode table of setDisplayColorConversion. values are interleaved r,g,b for
    // grid points ordered with red fastest, then green, then blue; grid point i of each channel is
    // at linear value (cbrt(low) + i/(n-1) * (cbrt(high) - cbrt(low)))^3, with low <= 0 and high >= 1
    // the table's range of linear r, g, b. size 0 stops using a table.
    func setDisplayColorTable(device: MTLDevice, size: Int, low: [Float], high: [Float], values: [Float]) -> Bool {
        if size == 0 {
            colorTableSize = 0
            return true
        }
        guard size >= 2, size <= 129, values.count == size * size * size * 3, values.allSatisfy({ $0.isFinite }) else {
            logger.error(component: "mglColorRenderingState", details: "Color table needs size 2-129 and size^3 finite r,g,b entries, got size \(size) and \(values.count) values")
            return false
        }
        guard low.count == 3, high.count == 3, (0..<3).allSatisfy({ low[$0].isFinite && high[$0].isFinite && low[$0] <= 0 && high[$0] >= 1 }) else {
            logger.error(component: "mglColorRenderingState", details: "Color table range needs low <= 0 and high >= 1 for each channel, got \(low) and \(high)")
            return false
        }
        guard let texture = makeColorTable(device: device, size: size, values: values) else {
            logger.error(component: "mglColorRenderingState", details: "Could not create color table")
            return false
        }
        colorTable = texture
        colorTableSize = UInt32(size)
        // the shader indexes the table by the signed cube root
        let root = { (x: Float) -> Float in x < 0 ? -pow(-x, 1 / 3) : pow(x, 1 / 3) }
        colorTableLow = simd_float4(root(low[0]), root(low[1]), root(low[2]), 0)
        colorTableHigh = simd_float4(root(high[0]), root(high[1]), root(high[2]), 0)
        return true
    }

    // Set (or with nil clear) the source color space of a texture's values.
    func setTextureColorSpace(textureNumber: UInt32, colorSpace: mglSourceColorSpace?) -> Bool {
        guard textures[textureNumber] != nil else {
            logger.error(component: "mglColorRenderingState", details: "Can't set color space of invalid texture number \(textureNumber)")
            return false
        }
        textureColorSpaces[textureNumber] = colorSpace
        return true
    }

    func getTextureColorSpace(textureNumber: UInt32) -> mglSourceColorSpace? {
        return textureColorSpaces[textureNumber]
    }

    // Bind the color conversion for drawing a texture or movie frame whose values are in
    // colorSpace (nil for values to draw unchanged) with the texture pipeline.
    func bindColorConversion(renderEncoder: MTLRenderCommandEncoder, colorSpace: mglSourceColorSpace?) {
        var conversion = mglColorConversion()
        if displayConversionEnabled, let colorSpace = colorSpace {
            conversion.matrix = displayFromXYZ * colorSpace.toXYZ
            conversion.curve0 = colorSpace.curve0
            conversion.curve1 = colorSpace.curve1
            conversion.enabled = 1
            conversion.lutLength = encodeLUTLength
            conversion.tableSize = colorTableSize
            conversion.tableLow = colorTableLow
            conversion.tableHigh = colorTableHigh
        }
        renderEncoder.setFragmentBytes(&conversion, length: MemoryLayout<mglColorConversion>.stride, index: 3)
        renderEncoder.setFragmentTexture(encodeLUT, index: 1)
        renderEncoder.setFragmentTexture(colorTable, index: 2)
    }

    // Add a new movie to our collection
    func addMovie(movie: mglMovie) -> UInt32 {
        // Consume a movie number from the bookkeeping sequence.
        let consumedMovieNumber = movieSequence
        movies[consumedMovieNumber] = movie
        movieSequence += 1
        return consumedMovieNumber
    }

    // Get an existing movie from the collection, if one exists with the given number.
    func getMovie(movieNumber: UInt32) -> mglMovie? {
        guard let movie = movies[movieNumber] else {
            logger.error(component: "mglColorRenderingState", details: "Can't get invalid movie number \(movieNumber), valid numbers are \(String(describing: movies.keys))")
            return nil
        }
        return movie
    }

    // Remove and return an existing movie from the collection, if one exists with the given number.
    func removeMovie(movieNumber: UInt32) -> mglMovie? {
        guard let movie = movies.removeValue(forKey: movieNumber) else {
            logger.error(component: "mglColorRenderingState", details: "Can't remove invalid movie number \(movieNumber), valid numbers are \(String(describing: movies.keys))")
            return nil
        }

        logger.info(component: "mglColorRenderingState", details: "Removed movie number \(movieNumber), remaining numbers are \(String(describing: movies.keys))")
        return movie
    }

    func getMovieCount() -> UInt32 {
        return UInt32(movies.count)
    }

    func getMovieNumbers() -> Array<UInt32> {
        return Array(movies.keys).sorted()
    }

}

// This declares the operations that mglRenderer relies on to set up Metal rendering passes and pipelines.
// It will have different implementations for on-screen vs off-screen rendering.
private protocol mglColorRenderingConfig {
    var dotsPipelineState: MTLRenderPipelineState { get }
    var arcsPipelineState: MTLRenderPipelineState { get }
    var verticesWithColorPipelineState: MTLRenderPipelineState { get }
    var texturePipelineState: MTLRenderPipelineState { get }

    func getRenderPassDescriptor(view: MTKView) -> MTLRenderPassDescriptor?
    func getSize(view: MTKView) -> (Float, Float)

    func finishDrawing(commandBuffer: MTLCommandBuffer, drawable: CAMetalDrawable?)
    func frameGrab()->(width: Int, height: Int, pointer: UnsafeMutablePointer<Float>?)
}

private class mglOnscreenRenderingConfig : mglColorRenderingConfig {
    private let logger: mglLogger
    let dotsPipelineState: MTLRenderPipelineState
    let arcsPipelineState: MTLRenderPipelineState
    let verticesWithColorPipelineState: MTLRenderPipelineState
    let texturePipelineState: MTLRenderPipelineState

    init?(logger: mglLogger, device: MTLDevice, library: MTLLibrary, view: MTKView) {
        self.logger = logger
        do {
            dotsPipelineState = try device.makeRenderPipelineState(
                descriptor: dotsPipelineStateDescriptor(
                    colorPixelFormat: view.colorPixelFormat,
                    depthPixelFormat: view.depthStencilPixelFormat,
                    stencilPixelFormat: view.depthStencilPixelFormat,
                    library: library))
            arcsPipelineState = try device.makeRenderPipelineState(
                descriptor: arcsPipelineStateDescriptor(
                    colorPixelFormat: view.colorPixelFormat,
                    depthPixelFormat: view.depthStencilPixelFormat,
                    stencilPixelFormat: view.depthStencilPixelFormat,
                    library: library))
            verticesWithColorPipelineState = try device.makeRenderPipelineState(
                descriptor: drawVerticesPipelineStateDescriptor(
                    colorPixelFormat: view.colorPixelFormat,
                    depthPixelFormat: view.depthStencilPixelFormat,
                    stencilPixelFormat: view.depthStencilPixelFormat,
                    library: library))
            texturePipelineState = try device.makeRenderPipelineState(
                descriptor: bltTexturePipelineStateDescriptor(
                    colorPixelFormat: view.colorPixelFormat,
                    depthPixelFormat: view.depthStencilPixelFormat,
                    stencilPixelFormat: view.depthStencilPixelFormat,
                    library: library))
        } catch let error {
            logger.error(component: "mglOnscreenRenderingConfig", details: "Could not create onscreen pipeline state: \(String(describing: error))")
            return nil
        }
    }

    func getRenderPassDescriptor(view: MTKView) -> MTLRenderPassDescriptor? {
        return view.currentRenderPassDescriptor
    }
    

    func getSize(view: MTKView) -> (Float, Float) {
        return (Float(view.drawableSize.width), Float(view.drawableSize.height))
    }

    func finishDrawing(commandBuffer: MTLCommandBuffer, drawable: CAMetalDrawable?) {
    }

    // frameGrab, since everything is being drawn to a CAMetalDrawable, it does not
    // appear to be trivial to grab the bytes - it seems like a copy of all commands
    // has to be drawn into an offscreen texture, so for now, this function just returns
    // nil to notify that the frameGrab is impossible
    func frameGrab() -> (width: Int, height: Int, pointer: UnsafeMutablePointer<Float>?) {
        logger.error(component: "mglOnscreenRenderingConfig", details: "Cannot get frame because render target is the screen")
        return (0,0,nil)
    }

}

private class mglOffScreenTextureRenderingConfig : mglColorRenderingConfig {
    private let logger: mglLogger
    let dotsPipelineState: MTLRenderPipelineState
    let arcsPipelineState: MTLRenderPipelineState
    let verticesWithColorPipelineState: MTLRenderPipelineState
    let texturePipelineState: MTLRenderPipelineState

    let colorTexture: MTLTexture
    let depthStencilTexture: MTLTexture
    let renderPassDescriptor: MTLRenderPassDescriptor

    init?(logger: mglLogger, device: MTLDevice, library: MTLLibrary, view: MTKView, texture: MTLTexture) {
        self.logger = logger
        self.colorTexture = texture

        let depthStencilTextureDescriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: view.depthStencilPixelFormat,
            width: texture.width,
            height: texture.height,
            mipmapped: false)
        depthStencilTextureDescriptor.storageMode = .private
        depthStencilTextureDescriptor.usage = .renderTarget
        guard let depthStencilTexture = device.makeTexture(descriptor: depthStencilTextureDescriptor) else {
            logger.error(component: "mglOffScreenTextureRenderingConfig", details: "Could not create offscreen depth-and-stencil texture, got nil!")
            return nil
        }
        self.depthStencilTexture = depthStencilTexture

        renderPassDescriptor = MTLRenderPassDescriptor()
        renderPassDescriptor.colorAttachments[0].texture = texture
        renderPassDescriptor.colorAttachments[0].loadAction = .clear
        renderPassDescriptor.colorAttachments[0].storeAction = .store
        renderPassDescriptor.depthAttachment.loadAction = .clear
        renderPassDescriptor.depthAttachment.storeAction = .dontCare
        renderPassDescriptor.depthAttachment.texture = depthStencilTexture
        renderPassDescriptor.stencilAttachment.texture = depthStencilTexture

        do {
            dotsPipelineState = try device.makeRenderPipelineState(
                descriptor: dotsPipelineStateDescriptor(
                    colorPixelFormat: texture.pixelFormat,
                    depthPixelFormat: view.depthStencilPixelFormat,
                    stencilPixelFormat: view.depthStencilPixelFormat,
                    library: library))
            arcsPipelineState = try device.makeRenderPipelineState(
                descriptor: arcsPipelineStateDescriptor(
                    colorPixelFormat: texture.pixelFormat,
                    depthPixelFormat: view.depthStencilPixelFormat,
                    stencilPixelFormat: view.depthStencilPixelFormat,
                    library: library))
            verticesWithColorPipelineState = try device.makeRenderPipelineState(
                descriptor: drawVerticesPipelineStateDescriptor(
                    colorPixelFormat: texture.pixelFormat,
                    depthPixelFormat: view.depthStencilPixelFormat,
                    stencilPixelFormat: view.depthStencilPixelFormat,
                    library: library))
            texturePipelineState = try device.makeRenderPipelineState(
                descriptor: bltTexturePipelineStateDescriptor(
                    colorPixelFormat: texture.pixelFormat,
                    depthPixelFormat: view.depthStencilPixelFormat,
                    stencilPixelFormat: view.depthStencilPixelFormat,
                    library: library))
        } catch let error {
            logger.error(component: "mglOffScreenTextureRenderingConfig", details: "Could not create offscreen pipeline state: \(String(describing: error))")
            return nil
        }
    }

    func getRenderPassDescriptor(view: MTKView) -> MTLRenderPassDescriptor? {
        renderPassDescriptor.colorAttachments[0].clearColor = view.clearColor
        renderPassDescriptor.depthAttachment.clearDepth = view.clearDepth
        return renderPassDescriptor
    }

    func getSize(view: MTKView) -> (Float, Float) {
        return (Float(colorTexture.width), Float(colorTexture.height))
    }

    func finishDrawing(commandBuffer: MTLCommandBuffer, drawable: CAMetalDrawable?) {
        // Make sure the CPU can read the rendering results when we're done.
        let bltCommandEncoder = commandBuffer.makeBlitCommandEncoder()
        bltCommandEncoder?.synchronize(resource: colorTexture)
        bltCommandEncoder?.endEncoding()
    }

    // frameGrab, this will write the bytes of the texture into an array
    func frameGrab() -> (width: Int, height: Int, pointer: UnsafeMutablePointer<Float>?) {
        // first make sure we have the right MTLTexture format (this should always be the same - it's set in
        // the createTexture function in mglCommandInterface
        if (colorTexture.pixelFormat == MTLPixelFormat.rgba32Float) {
            // compute size needed
            let dataSize = colorTexture.width * colorTexture.height * 4 * MemoryLayout<Float>.stride
            // set the region
            let region = MTLRegionMake2D(0,0,colorTexture.width,colorTexture.height)
            let bytesPerRow = colorTexture.width * 4 * MemoryLayout<Float>.stride
            let destinationBuffer = UnsafeMutablePointer<Float>.allocate(capacity: dataSize)
            // just for debugging, set to a value, to make sure we can retrieve that, if nothing else.
            destinationBuffer.initialize(repeating: 45, count: dataSize)
            // ok, get the bytes
            colorTexture.getBytes(destinationBuffer, bytesPerRow: bytesPerRow, from: region, mipmapLevel: 0)
            // return pointer to frame data
            return (colorTexture.width, colorTexture.height, destinationBuffer)
        }
        else {
            // write log message
            logger.error(component: "mglOffScreenTextureRenderingConfig", details: "Cannot get frame because render target texture is not in rgba32float format")

            // could not get bytes, return 0,0,nil
            return (0,0,nil)
        }
    }
}

// Create the config for drawing with our mgl "dots" shaders.
// This depends on whether we're rendering to screen or to offscreen texture.
private func dotsPipelineStateDescriptor(
    colorPixelFormat:  MTLPixelFormat,
    depthPixelFormat:  MTLPixelFormat,
    stencilPixelFormat:  MTLPixelFormat,
    library: MTLLibrary?
) -> MTLRenderPipelineDescriptor {
    let pipelineDescriptor = MTLRenderPipelineDescriptor()
    pipelineDescriptor.depthAttachmentPixelFormat = depthPixelFormat
    pipelineDescriptor.stencilAttachmentPixelFormat = stencilPixelFormat
    pipelineDescriptor.colorAttachments[0].pixelFormat = colorPixelFormat
    pipelineDescriptor.colorAttachments[0].isBlendingEnabled = true;
    pipelineDescriptor.colorAttachments[0].rgbBlendOperation = MTLBlendOperation.add;
    pipelineDescriptor.colorAttachments[0].alphaBlendOperation = MTLBlendOperation.add;
    pipelineDescriptor.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactor.sourceAlpha;
    pipelineDescriptor.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactor.sourceAlpha;
    pipelineDescriptor.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactor.oneMinusSourceAlpha;
    pipelineDescriptor.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactor.oneMinusSourceAlpha;

    let vertexDescriptor = MTLVertexDescriptor()
    vertexDescriptor.attributes[0].format = .float3
    vertexDescriptor.attributes[0].offset = 0
    vertexDescriptor.attributes[0].bufferIndex = 0
    vertexDescriptor.attributes[1].format = .float4
    vertexDescriptor.attributes[1].offset = 3 * MemoryLayout<Float>.size
    vertexDescriptor.attributes[1].bufferIndex = 0
    vertexDescriptor.attributes[2].format = .float2
    vertexDescriptor.attributes[2].offset = 7 * MemoryLayout<Float>.size
    vertexDescriptor.attributes[2].bufferIndex = 0
    vertexDescriptor.attributes[3].format = .float
    vertexDescriptor.attributes[3].offset = 9 * MemoryLayout<Float>.size
    vertexDescriptor.attributes[3].bufferIndex = 0
    vertexDescriptor.attributes[4].format = .float
    vertexDescriptor.attributes[4].offset = 10 * MemoryLayout<Float>.size
    vertexDescriptor.attributes[4].bufferIndex = 0
    vertexDescriptor.layouts[0].stride = 11 * MemoryLayout<Float>.size
    pipelineDescriptor.vertexDescriptor = vertexDescriptor
    pipelineDescriptor.vertexFunction = library?.makeFunction(name: "vertex_dots")
    pipelineDescriptor.fragmentFunction = library?.makeFunction(name: "fragment_dots")

    return pipelineDescriptor
}

// Create the config for drawing with our mgl "arcs" shaders.
// This depends on whether we're rendering to screen or to offscreen texture.
private func arcsPipelineStateDescriptor(
    colorPixelFormat:  MTLPixelFormat,
    depthPixelFormat:  MTLPixelFormat,
    stencilPixelFormat:  MTLPixelFormat,
    library: MTLLibrary?
) -> MTLRenderPipelineDescriptor {
    let pipelineDescriptor = MTLRenderPipelineDescriptor()
    pipelineDescriptor.depthAttachmentPixelFormat = depthPixelFormat
    pipelineDescriptor.stencilAttachmentPixelFormat = stencilPixelFormat
    pipelineDescriptor.colorAttachments[0].pixelFormat = colorPixelFormat
    pipelineDescriptor.colorAttachments[0].isBlendingEnabled = true;
    pipelineDescriptor.colorAttachments[0].rgbBlendOperation = MTLBlendOperation.add;
    pipelineDescriptor.colorAttachments[0].alphaBlendOperation = MTLBlendOperation.add;
    pipelineDescriptor.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactor.sourceAlpha;
    pipelineDescriptor.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactor.sourceAlpha;
    pipelineDescriptor.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactor.oneMinusSourceAlpha;
    pipelineDescriptor.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactor.oneMinusSourceAlpha;

    let vertexDescriptor = MTLVertexDescriptor()
    // xyz
    vertexDescriptor.attributes[0].format = .float3
    vertexDescriptor.attributes[0].offset = 0
    vertexDescriptor.attributes[0].bufferIndex = 0
    // rgba
    vertexDescriptor.attributes[1].format = .float4
    vertexDescriptor.attributes[1].offset = 3 * MemoryLayout<Float>.stride
    vertexDescriptor.attributes[1].bufferIndex = 0
    // radii
    vertexDescriptor.attributes[2].format = .float4
    vertexDescriptor.attributes[2].offset = 7 * MemoryLayout<Float>.stride
    vertexDescriptor.attributes[2].bufferIndex = 0
    // wedge
    vertexDescriptor.attributes[3].format = .float2
    vertexDescriptor.attributes[3].offset = 11 * MemoryLayout<Float>.stride
    vertexDescriptor.attributes[3].bufferIndex = 0
    // border
    vertexDescriptor.attributes[4].format = .float
    vertexDescriptor.attributes[4].offset = 13 * MemoryLayout<Float>.stride
    vertexDescriptor.attributes[4].bufferIndex = 0
    // center vertex (computed)
    vertexDescriptor.attributes[5].format = .float3
    vertexDescriptor.attributes[5].offset = 14 * MemoryLayout<Float>.stride
    vertexDescriptor.attributes[5].bufferIndex = 0
    // viewport size
    vertexDescriptor.attributes[6].format = .float2
    vertexDescriptor.attributes[6].offset = 17 * MemoryLayout<Float>.stride
    vertexDescriptor.attributes[6].bufferIndex = 0
    vertexDescriptor.layouts[0].stride = 19 * MemoryLayout<Float>.stride
    pipelineDescriptor.vertexDescriptor = vertexDescriptor
    pipelineDescriptor.vertexFunction = library?.makeFunction(name: "vertex_arcs")
    pipelineDescriptor.fragmentFunction = library?.makeFunction(name: "fragment_arcs")

    return pipelineDescriptor
}

// Create the config for drawing with our mgl "textures" shaders.
// This depends on whether we're rendering to screen or to offscreen texture.
private func bltTexturePipelineStateDescriptor(
    colorPixelFormat:  MTLPixelFormat,
    depthPixelFormat:  MTLPixelFormat,
    stencilPixelFormat:  MTLPixelFormat,
    library: MTLLibrary?
) -> MTLRenderPipelineDescriptor {
    let pipelineDescriptor = MTLRenderPipelineDescriptor()
    pipelineDescriptor.depthAttachmentPixelFormat = depthPixelFormat
    pipelineDescriptor.stencilAttachmentPixelFormat = stencilPixelFormat
    pipelineDescriptor.colorAttachments[0].pixelFormat = colorPixelFormat
    pipelineDescriptor.colorAttachments[0].isBlendingEnabled = true;
    pipelineDescriptor.colorAttachments[0].rgbBlendOperation = MTLBlendOperation.add;
    pipelineDescriptor.colorAttachments[0].alphaBlendOperation = MTLBlendOperation.add;
    pipelineDescriptor.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactor.sourceAlpha;
    pipelineDescriptor.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactor.sourceAlpha;
    pipelineDescriptor.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactor.oneMinusSourceAlpha;
    pipelineDescriptor.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactor.oneMinusSourceAlpha;

    let vertexDescriptor = MTLVertexDescriptor()
    vertexDescriptor.attributes[0].format = .float3
    vertexDescriptor.attributes[0].offset = 0
    vertexDescriptor.attributes[0].bufferIndex = 0
    vertexDescriptor.attributes[1].format = .float2
    vertexDescriptor.attributes[1].offset = 3 * MemoryLayout<Float>.size
    vertexDescriptor.attributes[1].bufferIndex = 0
    vertexDescriptor.layouts[0].stride = 5 * MemoryLayout<Float>.size
    pipelineDescriptor.vertexDescriptor = vertexDescriptor
    pipelineDescriptor.vertexFunction = library?.makeFunction(name: "vertex_textures")
    pipelineDescriptor.fragmentFunction = library?.makeFunction(name: "fragment_textures")

    return pipelineDescriptor
}

// Create the config for drawing with our mgl "color vertices" shaders.
// This depends on whether we're rendering to screen or to offscreen texture.
private func drawVerticesPipelineStateDescriptor(
    colorPixelFormat:  MTLPixelFormat,
    depthPixelFormat:  MTLPixelFormat,
    stencilPixelFormat:  MTLPixelFormat,
    library: MTLLibrary?
) -> MTLRenderPipelineDescriptor {
    let pipelineDescriptor = MTLRenderPipelineDescriptor()
    pipelineDescriptor.depthAttachmentPixelFormat = depthPixelFormat
    pipelineDescriptor.stencilAttachmentPixelFormat = stencilPixelFormat
    pipelineDescriptor.colorAttachments[0].pixelFormat = colorPixelFormat
    pipelineDescriptor.colorAttachments[0].isBlendingEnabled = true;
    pipelineDescriptor.colorAttachments[0].rgbBlendOperation = MTLBlendOperation.add;
    pipelineDescriptor.colorAttachments[0].alphaBlendOperation = MTLBlendOperation.add;
    pipelineDescriptor.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactor.sourceAlpha;
    pipelineDescriptor.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactor.sourceAlpha;
    pipelineDescriptor.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactor.oneMinusSourceAlpha;
    pipelineDescriptor.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactor.oneMinusSourceAlpha;

    let vertexDescriptor = MTLVertexDescriptor()
    vertexDescriptor.attributes[0].format = .float3
    vertexDescriptor.attributes[0].offset = 0
    vertexDescriptor.attributes[0].bufferIndex = 0
    vertexDescriptor.attributes[1].format = .float3
    vertexDescriptor.attributes[1].offset = 3 * MemoryLayout<Float>.size
    vertexDescriptor.attributes[1].bufferIndex = 0
    vertexDescriptor.layouts[0].stride = 6 * MemoryLayout<Float>.size
    pipelineDescriptor.vertexDescriptor = vertexDescriptor
    pipelineDescriptor.vertexFunction = library?.makeFunction(name: "vertex_with_color")
    pipelineDescriptor.fragmentFunction = library?.makeFunction(name: "fragment_with_color")

    return pipelineDescriptor
}
