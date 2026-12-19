//\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/
//
//  mglShaders.metal
//  mglMetal
//
//  Created by justin gardner on 12/28/2019.
//  Copyright © 2019 GRU. All rights reserved.
//
//\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/

//\/\/\/\/\/\/\/\/\/\/\/\/\/\/
// Include section
//\/\/\/\/\/\/\/\/\/\/\/\/\/\/
#include <metal_stdlib>
using namespace metal;

//\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/
// Dots
//\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/

struct VertexDotsIn {
    float4 position [[ attribute(0) ]];
    float4 color [[ attribute(1) ]];
    float2 size [[ attribute(2) ]];
    float is_round [[ attribute(3) ]];
    float border_pixels [[ attribute(4) ]];
};

struct VertexDotsOut {
    float4 position [[position]];
    float4 color;
    float2 half_size;
    float point_size [[point_size]];
    bool is_round;
    float half_border;
};

vertex VertexDotsOut vertex_dots(const VertexDotsIn vertexIn [[ stage_in ]],
                                 constant float4x4 &deg2metal [[buffer(1)]])
{
    float point_size = max(vertexIn.size[0], vertexIn.size[1]);
    VertexDotsOut vertex_out {
        .position = deg2metal * vertexIn.position,
        .color = vertexIn.color,
        .half_size = vertexIn.size / point_size / 2.0,
        .point_size = point_size,
        .is_round = bool(vertexIn.is_round),
        .half_border = vertexIn.border_pixels / point_size / 2.0
    };
    return(vertex_out);
}

fragment float4 fragment_dots(const VertexDotsOut in [[stage_in]],
                              const float2 point_coord [[point_coord]]) {

    float2 centered_coord = abs(point_coord - 0.5);
    if (in.is_round) {
        // Make a rounded ellipse within the point.
        float radius = (centered_coord[0] * centered_coord[0]) / (in.half_size[0] * in.half_size[0])
        + (centered_coord[1] * centered_coord[1]) / (in.half_size[1] * in.half_size[1]);
        float a_r = 1.0 - smoothstep(1.0 - in.half_border, 1.0 + in.half_border, radius);
        float a = in.color[3] * a_r;
        if (a == 0) {
            // Discard invisible fragment so it won't show up in stencil operations.
            discard_fragment();
        }
        return float4(in.color[0], in.color[1], in.color[2], a);
    } else {
        // Make a rectangle within the point.
        float a_x = 1.0 - smoothstep(in.half_size[0], in.half_size[0], centered_coord[0]);
        float a_y = 1.0 - smoothstep(in.half_size[1], in.half_size[1], centered_coord[1]);
        float a = in.color[3] * a_x * a_y;
        if (a == 0) {
            // Discard invisible fragment so it won't show up in stencil operations.
            discard_fragment();
        }
        return float4(in.color[0], in.color[1], in.color[2], a);
    }
}

//\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/
// Arcs
//\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/
struct VertexArcsIn {
    float3 position [[ attribute(0) ]];
    float4 color [[ attribute(1) ]];
    float4 radii [[ attribute(2) ]];
    float2 wedge [[ attribute(3) ]];
    float border [[ attribute(4) ]];
    float3 centerPosition [[ attribute(5) ]];
    float2 viewportSize [[attribute(6)]];
};

struct VertexArcsOut {
    float4 position [[position]];
    float4 color;
    float point_size [[point_size]];
    float start_angle;
    float half_sweep;
    float4 centerPosition;
    float2 outerRadius;
    float2 innerRadius;
    float2 halfBorderOuterRadiusRatio;
};

vertex VertexArcsOut vertex_arcs(const VertexArcsIn vertexIn [[ stage_in ]],
                                 constant float4x4 &deg2metal [[buffer(1)]])
{
    VertexArcsOut vertex_out {
        .position = deg2metal * float4(vertexIn.position, 1.0),
        .color = vertexIn.color,
        .point_size = 0,
        .start_angle = vertexIn.wedge[0],
        .half_sweep = vertexIn.wedge[1] / 2.0,
        .centerPosition = deg2metal * float4(vertexIn.centerPosition, 1.0),
        // compute the outerRadius in pixel coordinates. Note that the x and y
        // dimensions of the screen may be different (and the outer radius can be
        // different in x/y), so we are taking the projection
        // along the x any y axis separately and computing the appropriate normalized
        // vector accounting for potential difference in the scaling of x and y. In
        // the end this value should be 1 if the pixel is at the outside radius, < 1
        // if it is inside that radius and > 1 if it is outside the radius
        .outerRadius = float2((deg2metal[0][0] * vertexIn.radii[1] / 2.0) * vertexIn.viewportSize[0],(deg2metal[1][1] * vertexIn.radii[3] / 2.0) * vertexIn.viewportSize[1]),
        .innerRadius = float2((deg2metal[0][0] * vertexIn.radii[0] / 2.0) * vertexIn.viewportSize[0],(deg2metal[1][1] * vertexIn.radii[2] / 2.0) * vertexIn.viewportSize[1]),
        .halfBorderOuterRadiusRatio = float2((vertexIn.border/vertexIn.radii[1]) / 2.0,(vertexIn.border/vertexIn.radii[3]) / 2.0)
    };
    // convert the centerPosition into pixels
    // divide by homogenous component - probably not necessary, but doesn't hurt
    vertex_out.centerPosition /= vertex_out.centerPosition.w;
    // convert to pixels
    vertex_out.centerPosition.xy = (vertex_out.centerPosition.xy * 0.5 + 0.5) * vertexIn.viewportSize;
    // return the vertex
    return(vertex_out);
}

fragment float4 fragment_arcs(const VertexArcsOut in [[stage_in]]) {
    
    // get the pixel centered on the center of the arc
    float2 centeredPoint = in.position.xy-in.centerPosition.xy;
    
    // compute the polar angle of the point
    float angle = atan2(-centeredPoint[1], centeredPoint[0]);

    // compute the distance from the center position of this pixel
    float distanceToCenter = length(centeredPoint);

    // compute normalized radius. It's normalized differently in X and Y because the pixels may not be square
    // and also now this function handles ellipses with different X and Y
    // This value should be 1 at the outside radius and 0 at the center
    float outerRadius = sqrt(pow(abs(cos(angle) * distanceToCenter) / in.outerRadius[0],2.0) + pow(abs(sin(angle) * distanceToCenter) / in.outerRadius[1],2.0));
    float innerRadius = sqrt(pow(abs(cos(angle) * distanceToCenter) / in.innerRadius[0],2.0) + pow(abs(sin(angle) * distanceToCenter) / in.innerRadius[1],2.0));
    float halfBorderOuterRadiusRatio = sqrt(pow(cos(angle)*in.halfBorderOuterRadiusRatio[0],2.0)+pow(sin(angle)*in.halfBorderOuterRadiusRatio[1],2.0));
    float innerOuterRadiusRatio = outerRadius / innerRadius;
    
    // get the alpha value for the outer. This will be 1 up until the outer border
    // plus will smoothly ramp (using the builtin smoothstep function) from 1 to 0 alpha
    // over the border piexles
    float a_outer = 1.0 - smoothstep(1.0 - halfBorderOuterRadiusRatio, 1.0 + halfBorderOuterRadiusRatio, outerRadius);
    // now get the alpha for the inner, this will be 0 up until the inner border and 1 after +
    // blending over border pixesl
    float a_inner = smoothstep(innerOuterRadiusRatio - halfBorderOuterRadiusRatio, innerOuterRadiusRatio + halfBorderOuterRadiusRatio, outerRadius);
    
    // Now compute the alpha based on how much of a wedge angle is asked for
    float positive_center = in.start_angle + in.half_sweep;
    float angle_to_positive_center = abs(angle - positive_center);
    float a_positive = 1.0 - smoothstep(in.half_sweep, in.half_sweep, angle_to_positive_center);
    float negative_center = in.start_angle - 2.0 * M_PI_F + in.half_sweep;
    float angle_to_negative_center = abs(angle - negative_center);
    float a_negative = 1.0 - smoothstep(in.half_sweep, in.half_sweep, angle_to_negative_center);
    float a_wedge = a_positive + a_negative;

    // combine the alpha values for whether the pixel is between the inner and outer
    // borders and inside the wedge x the alpha that the user set.
    float a = in.color[3] * a_inner * a_outer * a_wedge;
    if (a == 0) {
        // Discard invisible fragment so it won't show up in stencil operations.
        discard_fragment();
    }
    // return the computed color
    return float4(in.color[0], in.color[1], in.color[2], a);
}

//\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/
// Textures
//\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/

struct VertexTextureIn {
    float4 position [[ attribute(0) ]];
    float2 texCoords [[ attribute(1) ]];
};

struct VertexTextureOut {
    float4 position [[position]];
    float2 texCoords;
};

vertex VertexTextureOut vertex_textures(const VertexTextureIn vertexIn [[ stage_in ]],
                                        constant float4x4 &deg2metal [[buffer(1)]]) {
    VertexTextureOut vertex_out {
        .position = deg2metal * vertexIn.position,
        .texCoords = vertexIn.texCoords
    };
    return(vertex_out);
}

//\/\/\/\/\/\/\/\/\/\/\/\/\/\/
// Color conversion of textures and movies
//\/\/\/\/\/\/\/\/\/\/\/\/\/\/
// Converts texture values encoded in a source color space (such as sRGB
// images or Rec.709 movies) to the values to draw on the display:
//   1) decode the source tone curve to linear source rgb
//   2) multiply by matrix (source linear rgb -> XYZ -> display linear rgb)
//   3) clip to the display gamut (0-1)
//   4) encode with the display's lookup table, which inverts what the
//      loaded gamma table and the display's native response do
// When enabled is 0 (a texture in display values, or no conversion set),
// texture values are drawn unchanged. Must match mglColorConversion in
// mglColorRenderingConfig.swift.
struct mglColorConversion {
    float3x3 matrix;     // source linear rgb -> display linear rgb
    float4 curve0;       // source tone curve parameters g, a, b, c
    float4 curve1;       // source tone curve parameters d, e, f (and unused)
    float4 tableLow;     // cube root of the lowest display linear rgb in the color table (xyz used)
    float4 tableHigh;    // cube root of the highest display linear rgb in the color table (xyz used)
    uint enabled;        // 0 to draw texture values unchanged
    uint lutLength;      // number of entries in the encode lookup table
    uint tableSize;      // size n of the n x n x n color table, used instead of the encode table if > 1
};

// Source tone curve (the ICC parametric curve): linear = (a*v+b)^g + e for v >= d, else c*v + f.
// sRGB is g=2.4 a=1/1.055 b=0.055/1.055 c=1/12.92 d=0.04045 e=f=0; a pure gamma is a=1 and the rest 0.
static float decodeChannel(float v, constant mglColorConversion &cc) {
    v = clamp(v, 0.0, 1.0);
    if (v >= cc.curve1[0]) return pow(max(cc.curve0[1] * v + cc.curve0[2], 0.0), cc.curve0[0]) + cc.curve1[1];
    return cc.curve0[3] * v + cc.curve1[2];
}

// Look up a linear display value (0-1) in one channel of the encode table, interpolating linearly.
static float encodeChannel(float x, uint channel, texture2d<float, access::read> lut, uint n) {
    float position = clamp(x, 0.0, 1.0) * float(n - 1);
    uint i0 = min(uint(position), n - 1);
    uint i1 = min(i0 + 1, n - 1);
    float t = position - float(i0);
    return mix(lut.read(uint2(i0, 0))[channel], lut.read(uint2(i1, 0))[channel], t);
}

// Look up linear display rgb (0-1) in the n x n x n color table, interpolating trilinearly. The
// table is indexed by the cube root of each linear value (spreading out the dark colors, which
// linear light crowds together) and holds the values to draw, so it can account for anything
// the display does, such as primaries whose color changes with level.
// Color table lookup: grid point i of each channel is at linear (low + i/(n-1) * (high - low))^3,
// with low and high the (signed) cube roots of the table's range, which can extend a little
// beyond 0..1 to cover colors the display can show at levels where its primaries differ.
// Trilinear interpolation between the 8 surrounding grid points.
static float3 lookupColorTable(float3 x, constant mglColorConversion &cc, texture3d<float, access::read> table) {
    uint n = cc.tableSize;
    float3 root = sign(x) * pow(abs(x), 1.0 / 3.0);
    float3 position = clamp((root - cc.tableLow.xyz) / (cc.tableHigh.xyz - cc.tableLow.xyz), 0.0, 1.0) * float(n - 1);
    uint3 i0 = min(uint3(position), uint3(n - 1));
    uint3 i1 = min(i0 + 1, uint3(n - 1));
    float3 t = position - float3(i0);
    float3 c00 = mix(table.read(uint3(i0.x, i0.y, i0.z)).rgb, table.read(uint3(i1.x, i0.y, i0.z)).rgb, t.x);
    float3 c10 = mix(table.read(uint3(i0.x, i1.y, i0.z)).rgb, table.read(uint3(i1.x, i1.y, i0.z)).rgb, t.x);
    float3 c01 = mix(table.read(uint3(i0.x, i0.y, i1.z)).rgb, table.read(uint3(i1.x, i0.y, i1.z)).rgb, t.x);
    float3 c11 = mix(table.read(uint3(i0.x, i1.y, i1.z)).rgb, table.read(uint3(i1.x, i1.y, i1.z)).rgb, t.x);
    return mix(mix(c00, c10, t.y), mix(c01, c11, t.y), t.z);
}

static float3 convertColor(float3 c, constant mglColorConversion &cc, texture2d<float, access::read> lut, texture3d<float, access::read> table) {
    if (cc.enabled == 0) return c;
    float3 linearSource = float3(decodeChannel(c[0], cc), decodeChannel(c[1], cc), decodeChannel(c[2], cc));
    float3 linearDisplay = cc.matrix * linearSource;
    if (cc.tableSize > 1) return lookupColorTable(linearDisplay, cc, table);
    linearDisplay = clamp(linearDisplay, 0.0, 1.0);
    return float3(encodeChannel(linearDisplay[0], 0, lut, cc.lutLength),
                  encodeChannel(linearDisplay[1], 1, lut, cc.lutLength),
                  encodeChannel(linearDisplay[2], 2, lut, cc.lutLength));
}

fragment float4 fragment_textures(VertexTextureOut in [[stage_in]],
                                  texture2d<float> myTexture [[texture(0)]],
                                  sampler mySampler [[sampler(0)]] ,
                                  constant float &phase [[buffer(2)]],
                                  constant mglColorConversion &colorConversion [[buffer(3)]],
                                  texture2d<float, access::read> encodeLUT [[texture(1)]],
                                  texture3d<float, access::read> colorTable [[texture(2)]]) {
    float4 c = myTexture.sample(mySampler, in.texCoords+phase);
    float4 calpha = myTexture.sample(mySampler, in.texCoords);
    float3 rgb = convertColor(float3(c[0], c[1], c[2]), colorConversion, encodeLUT, colorTable);
    return(float4(rgb, calpha[3]));
}

//\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/
// Vertex with color
//\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/\/

struct VertexWithColorIn {
    float4 position [[ attribute(0) ]];
    float3 c [[ attribute(1) ]];
};

struct VertexWithColorOut {
    float4 position [[position]];
    float3 c;
};

vertex VertexWithColorOut vertex_with_color(const VertexWithColorIn vertexIn [[ stage_in ]],
                                            constant float4x4 &deg2metal [[buffer(1)]]) {
    VertexWithColorOut vertex_out {
        .position = deg2metal * vertexIn.position,
        .c = vertexIn.c
    };
    return(vertex_out);
}

fragment float4 fragment_with_color(VertexWithColorOut in [[stage_in]]) {
    return(float4(in.c, 1));
}
