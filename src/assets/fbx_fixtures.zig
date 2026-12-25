//! FBX and OBJ files written by hand for the importer's tests: ASCII text, so
//! what each holds can be read here. Sizes are what an artist would see in the
//! file's own unit.
const std = @import("std");

const Allocator = std.mem.Allocator;

/// One second in FBX's clock.
pub const second: u64 = 46186158000;

pub const Box = struct {
    name: []const u8 = "Crate",
    /// Width, height and depth in the file's unit, standing on the ground.
    size: [3]f64 = .{ 100, 200, 50 },
    /// Centimetres per unit: FBX's own default is 1.
    unit: f64 = 1,
    /// 3ds Max and Unreal call Z up.
    z_up: bool = false,
    color: [3]f64 = .{ 0.5, 0.25, 0.125 },
    /// Painted corners: the whole box in this sRGB colour.
    painted: ?[3]f64 = null,
    /// A picture on the base colour, by the path an exporter would write.
    texture: ?[]const u8 = null,
    /// The picture's own bytes, held in the file.
    embedded: ?[]const u8 = null,
    /// The picture's size in UV, each way: at 0.5 it is half as big and repeats twice.
    tile: [2]f64 = .{ 1, 1 },
    /// One on the normal map besides.
    normal_map: ?[]const u8 = null,
    /// A morph target, `Grow`, that lifts the top by a quarter of the height.
    morph: bool = false,
    /// A clip, `Swell`, that brings `Grow` from none of it to all in a second.
    morph_clip: bool = false,
    /// So many morph targets after `Grow` (with `morph`), `Lift002` and on, each
    /// lifting the top a centimetre further than the one before.
    lifts: usize = 0,
    /// The clip drives the last of them, not `Grow`.
    clip_lifts: bool = false,
    /// The file wears the last of them.
    wears_lift: bool = false,
    /// A light, a camera and an Unreal collision box beside it.
    extras: bool = false,
};

const header =
    \\; FBX 7.4.0 project file
    \\FBXHeaderExtension:  {
    \\  FBXHeaderVersion: 1003
    \\  FBXVersion: 7400
    \\  Creator: "a zigame test"
    \\}
    \\
;

fn settings(out: *std.Io.Writer, unit: f64, z_up: bool) !void {
    const up: [5]i32 = if (z_up) .{ 2, 1, 1, -1, 0 } else .{ 1, 1, 2, 1, 0 };
    try out.print(
        \\GlobalSettings:  {{
        \\  Version: 1000
        \\  Properties70:  {{
        \\    P: "UpAxis", "int", "Integer", "",{d}
        \\    P: "UpAxisSign", "int", "Integer", "",{d}
        \\    P: "FrontAxis", "int", "Integer", "",{d}
        \\    P: "FrontAxisSign", "int", "Integer", "",{d}
        \\    P: "CoordAxis", "int", "Integer", "",{d}
        \\    P: "CoordAxisSign", "int", "Integer", "",1
        \\    P: "UnitScaleFactor", "double", "Number", "",{d}
        \\  }}
        \\}}
        \\
    , .{ up[0], up[1], up[2], up[3], up[4], unit });
}

/// Eight corners, six faces, 12 triangles.
pub fn box(allocator: Allocator, options: Box) ![]u8 {
    var text: std.Io.Writer.Allocating = .init(allocator);
    errdefer text.deinit();
    const out = &text.writer;
    try out.writeAll(header);
    try settings(out, options.unit, options.z_up);
    try out.writeAll("Objects:  {\n");

    const half = [2]f64{ options.size[0] / 2, options.size[2] / 2 };
    const height = options.size[1];
    try out.print("  Geometry: 100, \"Geometry::{s}\", \"Mesh\" {{\n    Vertices: *24 {{\n      a: ", .{options.name});
    for (0..8) |index| {
        const x: f64 = if (index % 4 == 1 or index % 4 == 2) half[0] else -half[0];
        const y: f64 = if (index % 4 >= 2) height else 0;
        const z: f64 = if (index >= 4) half[1] else -half[1];
        // Standing on Z instead: what was depth points the other way.
        const point: [3]f64 = if (options.z_up) .{ x, -z, y } else .{ x, y, z };
        try out.print("{s}{d},{d},{d}", .{ if (index > 0) "," else "", point[0], point[1], point[2] });
    }
    try out.writeAll("\n    }\n    PolygonVertexIndex: *24 {\n      a: 0,3,2,-2,4,5,6,-8,0,4,7,-4,1,2,6,-6,0,1,5,-5,3,7,6,-3\n    }\n");
    try out.writeAll(
        \\    LayerElementUV: 0 {
        \\      Version: 101
        \\      Name: "UVMap"
        \\      MappingInformationType: "ByPolygonVertex"
        \\      ReferenceInformationType: "IndexToDirect"
        \\      UV: *8 {
        \\        a: 0,0,1,0,1,1,0,1
        \\      }
        \\      UVIndex: *24 {
        \\        a: 0,1,2,3,0,1,2,3,0,1,2,3,0,1,2,3,0,1,2,3,0,1,2,3
        \\      }
        \\    }
        \\    LayerElementMaterial: 0 {
        \\      Version: 101
        \\      Name: ""
        \\      MappingInformationType: "AllSame"
        \\      ReferenceInformationType: "IndexToDirect"
        \\      Materials: *1 {
        \\        a: 0
        \\      }
        \\    }
        \\
    );
    if (options.painted) |color| {
        try out.print(
            \\    LayerElementColor: 0 {{
            \\      Version: 101
            \\      Name: "Col"
            \\      MappingInformationType: "AllSame"
            \\      ReferenceInformationType: "Direct"
            \\      Colors: *4 {{
            \\        a: {d},{d},{d},1
            \\      }}
            \\    }}
            \\
        , .{ color[0], color[1], color[2] });
    }
    try out.writeAll(
        \\    Layer: 0 {
        \\      Version: 100
        \\      LayerElement:  {
        \\        Type: "LayerElementUV"
        \\        TypedIndex: 0
        \\      }
        \\      LayerElement:  {
        \\        Type: "LayerElementMaterial"
        \\        TypedIndex: 0
        \\      }
        \\
    );
    if (options.painted != null) try out.writeAll("      LayerElement:  {\n        Type: \"LayerElementColor\"\n        TypedIndex: 0\n      }\n");
    try out.writeAll("    }\n  }\n");
    try out.print("  Model: 200, \"Model::{s}\", \"Mesh\" {{\n    Version: 232\n  }}\n", .{options.name});
    try out.print(
        \\  Material: 300, "Material::Wood", "" {{
        \\    Version: 102
        \\    ShadingModel: "phong"
        \\    Properties70:  {{
        \\      P: "DiffuseColor", "Color", "", "A",{d},{d},{d}
        \\      P: "DiffuseFactor", "Number", "", "A",1
        \\    }}
        \\  }}
        \\
    , .{ options.color[0], options.color[1], options.color[2] });
    for ([_]?[]const u8{ options.texture, options.normal_map }, 0..) |picture, index| {
        const path = picture orelse continue;
        try out.print("  Texture: {d}, \"Texture::T{d}\", \"\" {{\n    Type: \"TextureVideoClip\"\n    FileName: \"C:/Users/Artist/{s}\"\n    RelativeFilename: \"{s}\"\n    Properties70:  {{\n      P: \"Scaling\", \"Vector\", \"\", \"A\",{d},{d},1\n    }}\n  }}\n", .{ 400 + index, index, path, path, options.tile[0], options.tile[1] });
    }
    if (options.morph_clip) try out.print(
        \\  AnimationStack: 500, "AnimStack::Swell", "" {{
        \\    Properties70:  {{
        \\      P: "LocalStop", "KTime", "Time", "",{d}
        \\    }}
        \\  }}
        \\  AnimationLayer: 501, "AnimLayer::BaseLayer", "" {{
        \\  }}
        \\  AnimationCurveNode: 502, "AnimCurveNode::DeformPercent", "" {{
        \\    Properties70:  {{
        \\      P: "d|DeformPercent", "Number", "", "A",0
        \\    }}
        \\  }}
        \\  AnimationCurve: 503, "AnimCurve::", "" {{
        \\    Default: 0
        \\    KeyVer: 4008
        \\    KeyTime: *2 {{
        \\      a: 0,{d}
        \\    }}
        \\    KeyValueFloat: *2 {{
        \\      a: 0,100
        \\    }}
        \\    KeyAttrFlags: *1 {{
        \\      a: 4
        \\    }}
        \\    KeyAttrDataFloat: *4 {{
        \\      a: 0,0,0,0
        \\    }}
        \\    KeyAttrRefCount: *1 {{
        \\      a: 2
        \\    }}
        \\  }}
        \\
    , .{ second, second });
    if (options.embedded) |bytes| {
        const encoded = try allocator.alloc(u8, std.base64.standard.Encoder.calcSize(bytes.len));
        defer allocator.free(encoded);
        try out.print("  Video: 410, \"Video::T0\", \"Clip\" {{\n    Type: \"Clip\"\n    FileName: \"C:/Users/Artist/{s}\"\n    RelativeFilename: \"{s}\"\n    Content: , \"{s}\"\n  }}\n", .{ options.texture.?, options.texture.?, std.base64.standard.Encoder.encode(encoded, bytes) });
    }
    if (options.morph) {
        const lift = height / 4;
        try out.print(
            \\  Geometry: 110, "Geometry::Grow", "Shape" {{
            \\    Version: 100
            \\    Indexes: *4 {{
            \\      a: 2,3,6,7
            \\    }}
            \\    Vertices: *12 {{
            \\      a: 0,{d},0,0,{d},0,0,{d},0,0,{d},0
            \\    }}
            \\  }}
            \\  Deformer: 111, "Deformer::Keys", "BlendShape" {{
            \\    Version: 100
            \\  }}
            \\  Deformer: 112, "SubDeformer::Keys.Grow", "BlendShapeChannel" {{
            \\    Version: 100
            \\    DeformPercent: 0
            \\    FullWeights: *1 {{
            \\      a: 100
            \\    }}
            \\  }}
            \\
        , .{ lift, lift, lift, lift });
        for (0..options.lifts) |index| {
            const by = @as(f64, @floatFromInt(index + 1)) / options.unit;
            const id = 2000 + index * 2;
            try out.print(
                \\  Geometry: {d}, "Geometry::Lift{d:0>3}", "Shape" {{
                \\    Version: 100
                \\    Indexes: *4 {{
                \\      a: 2,3,6,7
                \\    }}
                \\    Vertices: *12 {{
                \\      a: 0,{d},0,0,{d},0,0,{d},0,0,{d},0
                \\    }}
                \\  }}
                \\  Deformer: {d}, "SubDeformer::Keys.Lift{d:0>3}", "BlendShapeChannel" {{
                \\    Version: 100
                \\    DeformPercent: {d}
                \\    FullWeights: *1 {{
                \\      a: 100
                \\    }}
                \\  }}
                \\
            , .{ id, index + 2, by, by, by, by, id + 1, index + 2, @as(u8, if (options.wears_lift and index + 1 == options.lifts) 100 else 0) });
        }
    }
    if (options.extras) try out.writeAll(
        \\  NodeAttribute: 600, "NodeAttribute::Sun", "Light" {
        \\    TypeFlags: "Light"
        \\  }
        \\  Model: 601, "Model::Sun", "Light" {
        \\    Version: 232
        \\  }
        \\  NodeAttribute: 610, "NodeAttribute::View", "Camera" {
        \\    TypeFlags: "Camera"
        \\  }
        \\  Model: 611, "Model::View", "Camera" {
        \\    Version: 232
        \\  }
        \\  Model: 620, "Model::UCX_Crate", "Mesh" {
        \\    Version: 232
        \\  }
        \\
    );
    try out.writeAll("}\nConnections:  {\n  C: \"OO\",200,0\n  C: \"OO\",100,200\n  C: \"OO\",300,200\n");
    if (options.texture != null) try out.writeAll("  C: \"OP\",400,300, \"DiffuseColor\"\n");
    if (options.normal_map != null) try out.writeAll("  C: \"OP\",401,300, \"NormalMap\"\n");
    if (options.embedded != null) try out.writeAll("  C: \"OO\",410,400\n");
    if (options.morph) try out.writeAll("  C: \"OO\",111,100\n  C: \"OO\",112,111\n  C: \"OO\",110,112\n");
    for (0..options.lifts) |index| try out.print("  C: \"OO\",{d},111\n  C: \"OO\",{d},{d}\n", .{ 2001 + index * 2, 2000 + index * 2, 2001 + index * 2 });
    if (options.morph_clip) try out.print("  C: \"OO\",501,500\n  C: \"OO\",502,501\n  C: \"OP\",502,{d}, \"DeformPercent\"\n  C: \"OP\",503,502, \"d|DeformPercent\"\n", .{if (options.clip_lifts) 1999 + options.lifts * 2 else 112});
    if (options.extras) try out.writeAll("  C: \"OO\",601,0\n  C: \"OO\",600,601\n  C: \"OO\",611,0\n  C: \"OO\",610,611\n  C: \"OO\",620,0\n  C: \"OO\",100,620\n");
    try out.writeAll("}\n");
    return text.toOwnedSlice();
}

/// A pole 20 x 200 x 20 cm on two bones, `Root` at its foot and `Tip` halfway
/// up, whose clip `Armature|Bend` turns `Tip` from upright to 90 degrees about
/// Z in one second. 20 triangles.
pub fn pole(allocator: Allocator) ![]u8 {
    return poleWith(allocator, &.{.{ .name = "Armature|Bend" }});
}

pub const Clip = struct { name: []const u8, degrees: i32 = 90 };

/// `pole` with the clips it is given, each `Tip` turning so far in one second.
pub fn poleWith(allocator: Allocator, clips: []const Clip) ![]u8 {
    var text: std.Io.Writer.Allocating = .init(allocator);
    errdefer text.deinit();
    const out = &text.writer;
    try out.writeAll(header);
    try settings(out, 1, false);
    try out.writeAll("Objects:  {\n  Geometry: 100, \"Geometry::Pole\", \"Mesh\" {\n    Vertices: *36 {\n      a: ");
    for (0..3) |ring| {
        for ([_][2]i32{ .{ -10, -10 }, .{ 10, -10 }, .{ 10, 10 }, .{ -10, 10 } }, 0..) |corner, index| {
            try out.print("{s}{d},{d},{d}", .{ if (ring + index > 0) "," else "", corner[0], ring * 100, corner[1] });
        }
    }
    try out.writeAll("\n    }\n    PolygonVertexIndex: *40 {\n      a: 0,1,2,-4,11,10,9,-9");
    for (0..2) |ring| {
        for (0..4) |a| {
            const b = (a + 1) % 4;
            // FBX ends a face with the index's bitwise complement.
            try out.print(",{d},{d},{d},{d}", .{ ring * 4 + b, ring * 4 + a, (ring + 1) * 4 + a, -@as(i64, @intCast((ring + 1) * 4 + b)) - 1 });
        }
    }
    try out.writeAll(
        \\
        \\    }
        \\  }
        \\  Model: 200, "Model::Pole", "Mesh" {
        \\    Version: 232
        \\  }
        \\  Model: 210, "Model::Root", "LimbNode" {
        \\    Version: 232
        \\  }
        \\  Model: 211, "Model::Tip", "LimbNode" {
        \\    Version: 232
        \\    Properties70:  {
        \\      P: "Lcl Translation", "Lcl Translation", "", "A",0,100,0
        \\    }
        \\  }
        \\  Deformer: 220, "Deformer::Skin", "Skin" {
        \\    Version: 101
        \\  }
        \\  Deformer: 221, "SubDeformer::Root", "Cluster" {
        \\    Version: 100
        \\    Indexes: *4 {
        \\      a: 0,1,2,3
        \\    }
        \\    Weights: *4 {
        \\      a: 1,1,1,1
        \\    }
        \\    Transform: *16 {
        \\      a: 1,0,0,0,0,1,0,0,0,0,1,0,0,0,0,1
        \\    }
        \\    TransformLink: *16 {
        \\      a: 1,0,0,0,0,1,0,0,0,0,1,0,0,0,0,1
        \\    }
        \\  }
        \\  Deformer: 222, "SubDeformer::Tip", "Cluster" {
        \\    Version: 100
        \\    Indexes: *8 {
        \\      a: 4,5,6,7,8,9,10,11
        \\    }
        \\    Weights: *8 {
        \\      a: 1,1,1,1,1,1,1,1
        \\    }
        \\    Transform: *16 {
        \\      a: 1,0,0,0,0,1,0,0,0,0,1,0,0,-100,0,1
        \\    }
        \\    TransformLink: *16 {
        \\      a: 1,0,0,0,0,1,0,0,0,0,1,0,0,100,0,1
        \\    }
        \\  }
        \\
    );
    for (clips, 0..) |clip, index| try out.print(
        \\  AnimationStack: 5{d}0, "AnimStack::{s}", "" {{
        \\    Properties70:  {{
        \\      P: "LocalStart", "KTime", "Time", "",0
        \\      P: "LocalStop", "KTime", "Time", "",{d}
        \\    }}
        \\  }}
        \\  AnimationLayer: 5{d}1, "AnimLayer::BaseLayer", "" {{
        \\  }}
        \\  AnimationCurveNode: 5{d}2, "AnimCurveNode::R", "" {{
        \\    Properties70:  {{
        \\      P: "d|X", "Number", "", "A",0
        \\      P: "d|Y", "Number", "", "A",0
        \\      P: "d|Z", "Number", "", "A",0
        \\    }}
        \\  }}
        \\  AnimationCurve: 5{d}3, "AnimCurve::", "" {{
        \\    Default: 0
        \\    KeyVer: 4008
        \\    KeyTime: *2 {{
        \\      a: 0,{d}
        \\    }}
        \\    KeyValueFloat: *2 {{
        \\      a: 0,{d}
        \\    }}
        \\    KeyAttrFlags: *1 {{
        \\      a: 4
        \\    }}
        \\    KeyAttrDataFloat: *4 {{
        \\      a: 0,0,0,0
        \\    }}
        \\    KeyAttrRefCount: *1 {{
        \\      a: 2
        \\    }}
        \\  }}
        \\
    , .{ index, clip.name, second, index, index, index, second, clip.degrees });
    try out.writeAll(
        \\}
        \\Connections:  {
        \\  C: "OO",200,0
        \\  C: "OO",210,0
        \\  C: "OO",211,210
        \\  C: "OO",100,200
        \\  C: "OO",220,100
        \\  C: "OO",221,220
        \\  C: "OO",222,220
        \\  C: "OO",210,221
        \\  C: "OO",211,222
        \\
    );
    for (0..clips.len) |index| try out.print(
        \\  C: "OO",5{0d}1,5{0d}0
        \\  C: "OO",5{0d}2,5{0d}1
        \\  C: "OP",5{0d}2,211, "Lcl Rotation"
        \\  C: "OP",5{0d}3,5{0d}2, "d|Z"
        \\
    , .{index});
    try out.writeAll("}\n");
    return text.toOwnedSlice();
}

/// A unit square, two metres up, in the material `Red` of `square.mtl`.
pub const square_obj =
    \\# a zigame test
    \\mtllib square.mtl
    \\o Sign
    \\v 0 2 0
    \\v 1 2 0
    \\v 1 3 0
    \\v 0 3 0
    \\vt 0 0
    \\vt 1 0
    \\vt 1 1
    \\vt 0 1
    \\vn 0 0 1
    \\usemtl Red
    \\f 1/1/1 2/2/1 3/3/1 4/4/1
    \\
;

pub const square_mtl =
    \\newmtl Red
    \\Kd 0.8 0.1 0.1
    \\Ks 0.5 0.5 0.5
    \\Ns 250
    \\d 1
    \\
;
