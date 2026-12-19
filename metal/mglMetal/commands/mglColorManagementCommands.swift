//
//  mglColorManagementCommands.swift
//  mglMetal
//
//  Commands that control color management: whether macOS (ColorSync) color
//  matches what we draw, and the conversion of textures and movies whose
//  values are in a source color space (such as sRGB images or Rec.709 movies)
//  to the values to draw on a calibrated display. The conversion runs in the
//  texture fragment shader (fragment_textures in mglShaders.metal).
//
//  Copyright © 2026 GRU. All rights reserved.
//

import Foundation
import MetalKit

// Read a 3x3 matrix sent as 9 floats in row order.
private func readMatrix3x3(commandInterface: mglCommandInterface) -> simd_float3x3? {
    guard let m = commandInterface.readFloats(count: 9) else { return nil }
    return simd_float3x3(rows: [simd_float3(m[0], m[1], m[2]), simd_float3(m[3], m[4], m[5]), simd_float3(m[6], m[7], m[8])])
}

//\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/
// mglSetColorManagement
//\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/
// Sets whether macOS color matches what we draw. Reads one uint32:
//   0 (system, the default): the view's layer is tagged sRGB, so macOS converts
//     every frame from sRGB to the profile of the display the window is on.
//   1 (none): the layer has no colorspace and drawn values go to the display
//     unchanged, apart from the gamma table.
// The info command reports the result as view.colorSpace.
class mglSetColorManagementCommand : mglCommand {
    private let mode: mglColorManagementMode

    init(mode: mglColorManagementMode) {
        self.mode = mode
        super.init()
    }

    init?(commandInterface: mglCommandInterface) {
        guard let modeValue = commandInterface.readUInt32() else {
            return nil
        }
        mode = mglColorManagementMode(rawValue: modeValue) ?? .system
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
        return colorRenderingState.setColorManagement(view: view, mode: mode)
    }
}

//\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/
// mglSetDisplayColorConversion
//\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/
// Sets the display side of the conversion of textures and movies. Reads:
//   uint32 enabled (0 draws textures and movies with their values unchanged)
//   9 floats: matrix from CIE XYZ to linear display rgb, in row order
//   uint32 n: number of entries of the encode lookup table (0 when disabled)
//   3*n floats: interleaved r,g,b of the value to draw for linear values
//     0, 1/(n-1), ... 1 of each primary. It inverts what the gamma table in
//     use and the display's native response do.
// The client computes these from the display calibration. The XYZ units are
// those of the source color spaces (see mglSetSourceColorSpace), so the matrix
// also sets the luminance that a source white is shown at.
class mglSetDisplayColorConversionCommand : mglCommand {
    private let enabled: Bool
    private let fromXYZ: simd_float3x3
    private let lut: [Float]

    init?(commandInterface: mglCommandInterface) {
        guard let enabledValue = commandInterface.readUInt32(),
              let fromXYZ = readMatrix3x3(commandInterface: commandInterface),
              let n = commandInterface.readUInt32(),
              let lut = commandInterface.readFloats(count: Int(n) * 3) else {
            return nil
        }
        self.enabled = enabledValue != 0
        self.fromXYZ = fromXYZ
        self.lut = lut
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
        guard let device = view.device else { return false }
        return colorRenderingState.setDisplayColorConversion(device: device, enabled: enabled, fromXYZ: fromXYZ, lut: lut)
    }
}

//\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/
// mglSetDisplayColorTable
//\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/
// Sets an n x n x n table from linear display rgb (after the matrix of
// mglSetDisplayColorConversion) to the values to draw, used instead of the
// encode table. Unlike the per-channel encode table, it can account for a
// display whose primaries change color with level. Reads:
//   uint32 n: table size (2-129), or 0 to stop using a table (then nothing else)
//   3 floats: lowest linear r, g, b of the table (0 or a little below)
//   3 floats: highest linear r, g, b of the table (1 or a little above)
//   3*n^3 floats: interleaved r,g,b values to draw for each grid point, with
//     red fastest, then green, then blue. The table is indexed by the signed
//     cube root: grid point i of a channel is at linear value
//     (cbrt(low) + i/(n-1) * (cbrt(high) - cbrt(low)))^3.
class mglSetDisplayColorTableCommand : mglCommand {
    private let size: Int
    private let low: [Float]
    private let high: [Float]
    private let values: [Float]

    init?(commandInterface: mglCommandInterface) {
        guard let n = commandInterface.readUInt32(), n <= 129 else { return nil }
        if n == 0 {
            self.size = 0
            self.low = [0, 0, 0]
            self.high = [1, 1, 1]
            self.values = []
        } else {
            guard let low = commandInterface.readFloats(count: 3),
                  let high = commandInterface.readFloats(count: 3),
                  let values = commandInterface.readFloats(count: Int(n) * Int(n) * Int(n) * 3) else {
                return nil
            }
            self.size = Int(n)
            self.low = low
            self.high = high
            self.values = values
        }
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
        guard let device = view.device else { return false }
        return colorRenderingState.setDisplayColorTable(device: device, size: size, low: low, high: high, values: values)
    }
}

//\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/
// mglSetSourceColorSpace
//\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/
// Sets the color space that a texture's or movie's values are encoded in.
// Reads:
//   uint32 target: 0 for a texture, 1 for a movie
//   uint32 number: the texture or movie number
//   uint32 enabled: 0 for values to draw unchanged (the default for every
//     texture and movie), 1 for values in the source color space below
//   9 floats: matrix from linear source rgb to CIE XYZ, in row order
//   7 floats: source tone curve g, a, b, c, d, e, f (ICC parametric curve):
//     linear = (a*v+b)^g + e for v >= d, else c*v + f
class mglSetSourceColorSpaceCommand : mglCommand {
    private let target: UInt32
    private let number: UInt32
    private let colorSpace: mglSourceColorSpace?

    init?(commandInterface: mglCommandInterface) {
        guard let target = commandInterface.readUInt32(),
              let number = commandInterface.readUInt32(),
              let enabledValue = commandInterface.readUInt32(),
              let toXYZ = readMatrix3x3(commandInterface: commandInterface),
              let curve = commandInterface.readFloats(count: 7) else {
            return nil
        }
        self.target = target
        self.number = number
        if enabledValue != 0 {
            colorSpace = mglSourceColorSpace(
                toXYZ: toXYZ,
                curve0: simd_float4(curve[0], curve[1], curve[2], curve[3]),
                curve1: simd_float4(curve[4], curve[5], curve[6], 0))
        } else {
            colorSpace = nil
        }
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
        switch target {
        case 0:
            return colorRenderingState.setTextureColorSpace(textureNumber: number, colorSpace: colorSpace)
        case 1:
            guard let movie = colorRenderingState.getMovie(movieNumber: number) else { return false }
            movie.colorSpace = colorSpace
            return true
        default:
            logger.error(component: "mglSetSourceColorSpaceCommand", details: "Unknown target \(target), use 0 for a texture or 1 for a movie")
            return false
        }
    }
}
