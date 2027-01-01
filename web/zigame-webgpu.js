// The WebGPU bridge: every `wgpu*` function the engine (and dvui's wgpu render backend) calls,
// implemented over the browser's WebGPU as wasm imports under module "wgpu"
// (docs/WEB.md -> "The WebGPU bridge").
//
//   const gpu = await acquireGpu();                        // the page, BEFORE the module starts
//   const bridge = createWebGpuBridge(gpu);
//   const module = await WebAssembly.compileStreaming(fetch("game.wasm"));
//   const instance = await WebAssembly.instantiate(module, { wgpu: bridge.importsFor(module), ... });
//   bridge.attach(instance);                               // memory, table, heap, layout handshake
//
// The rules it keeps:
// - Handles are indices into one table of JS objects; 0 is null. Release drops the handle when
//   its count reaches zero; only wgpu*Destroy destroys a GPU object (a view may outlive the
//   handle of the texture it was made from, exactly as in wgpu-native).
// - Every descriptor is read through web/wgpu-layout.js — the offsets the compiler gave the
//   wasm32 module — and the bridge refuses a module whose zigame_wgpu_layout_hash() differs.
//   A field the table does not have throws at once instead of reading garbage.
// - The adapter and device are acquired by the page before the module runs, so
//   wgpuInstanceRequestAdapter / wgpuAdapterRequestDevice call their callback before they
//   return and the engine's synchronous init is unchanged. Every other async answer
//   (MapAsync, PopErrorScope, OnSubmittedWorkDone, device lost) calls back from a later task,
//   through the module's exported function table: a busy-wait on one from inside a frame
//   never completes in a browser.
// - Bytes the C side reads (adapter strings, capability lists, mapped buffer contents, callback
//   messages) are written into memory the module hands out (zigame_wgpu_alloc/free).
// - The surface is a <canvas>: wgpuInstanceCreateSurface takes Emscripten's canvas-selector
//   chain; GetCurrentTexture is the context's texture for this frame (owned by the surface:
//   the engine never releases it); Present is a no-op — the browser presents after the task.
import { structs as rawStructs, constants as rawConstants, layoutHash } from "./wgpu-layout.js";

/** The layout table with a guard: naming a struct or field it does not have throws. */
const layout = new Proxy(rawStructs, {
  get(target, name) {
    if (typeof name === "symbol") return undefined;
    const struct = target[name];
    if (!struct) throw new Error(`web/wgpu-layout.js has no struct ${name} (regenerate: node tools/web/gen-wgpu.mjs)`);
    return new Proxy(struct, {
      get(fields, field) {
        if (typeof field === "symbol") return undefined;
        if (!(field in fields)) throw new Error(`web/wgpu-layout.js: ${name} has no field ${field}`);
        return fields[field];
      },
    });
  },
});

/** The constants with the same guard. */
const K = new Proxy(rawConstants, {
  get(target, name) {
    if (typeof name === "symbol") return undefined;
    if (!(name in target)) throw new Error(`web/wgpu-layout.js has no constant ${name}`);
    return target[name];
  },
});

const WHOLE_SIZE = BigInt(K.WGPU_WHOLE_SIZE);
const WHOLE_MAP_SIZE = K.WGPU_WHOLE_MAP_SIZE;
const STRLEN = K.WGPU_STRLEN;
const COPY_STRIDE_UNDEFINED = K.WGPU_COPY_STRIDE_UNDEFINED;
const DEPTH_SLICE_UNDEFINED = K.WGPU_DEPTH_SLICE_UNDEFINED;
const MIP_LEVEL_COUNT_UNDEFINED = K.WGPU_MIP_LEVEL_COUNT_UNDEFINED;
const ARRAY_LAYER_COUNT_UNDEFINED = K.WGPU_ARRAY_LAYER_COUNT_UNDEFINED;

// ---- enums: C value <-> WebGPU string -------------------------------------------------------

/** `{ C suffix: JS string }` for enum `prefix` -> `{ toJs: Map, toC: Map }`. 0 (Undefined) maps to undefined. */
function enumTable(prefix, names) {
  const toJs = new Map();
  const toC = new Map();
  for (const [suffix, js] of Object.entries(names)) {
    const value = K[`${prefix}_${suffix}`];
    toJs.set(value, js);
    toC.set(js, value);
  }
  return { prefix, toJs, toC };
}

/** The WebGPU string for C enum `value`; undefined for 0 unless the table names 0. */
function js(table, value) {
  const name = table.toJs.get(value);
  if (name !== undefined) return name;
  if (value === 0) return undefined;
  throw new Error(`${table.prefix}: the bridge does not know value ${value}`);
}

const astc = ["4x4", "5x4", "5x5", "6x5", "6x6", "8x5", "8x6", "8x8", "10x5", "10x6", "10x8", "10x10", "12x10", "12x12"];
const E = {
  textureFormat: enumTable("WGPUTextureFormat", {
    R8Unorm: "r8unorm", R8Snorm: "r8snorm", R8Uint: "r8uint", R8Sint: "r8sint",
    R16Unorm: "r16unorm", R16Snorm: "r16snorm", R16Uint: "r16uint", R16Sint: "r16sint", R16Float: "r16float",
    RG8Unorm: "rg8unorm", RG8Snorm: "rg8snorm", RG8Uint: "rg8uint", RG8Sint: "rg8sint",
    R32Float: "r32float", R32Uint: "r32uint", R32Sint: "r32sint",
    RG16Unorm: "rg16unorm", RG16Snorm: "rg16snorm", RG16Uint: "rg16uint", RG16Sint: "rg16sint", RG16Float: "rg16float",
    RGBA8Unorm: "rgba8unorm", RGBA8UnormSrgb: "rgba8unorm-srgb", RGBA8Snorm: "rgba8snorm", RGBA8Uint: "rgba8uint", RGBA8Sint: "rgba8sint",
    BGRA8Unorm: "bgra8unorm", BGRA8UnormSrgb: "bgra8unorm-srgb",
    RGB10A2Uint: "rgb10a2uint", RGB10A2Unorm: "rgb10a2unorm", RG11B10Ufloat: "rg11b10ufloat", RGB9E5Ufloat: "rgb9e5ufloat",
    RG32Float: "rg32float", RG32Uint: "rg32uint", RG32Sint: "rg32sint",
    RGBA16Unorm: "rgba16unorm", RGBA16Snorm: "rgba16snorm", RGBA16Uint: "rgba16uint", RGBA16Sint: "rgba16sint", RGBA16Float: "rgba16float",
    RGBA32Float: "rgba32float", RGBA32Uint: "rgba32uint", RGBA32Sint: "rgba32sint",
    Stencil8: "stencil8", Depth16Unorm: "depth16unorm", Depth24Plus: "depth24plus", Depth24PlusStencil8: "depth24plus-stencil8",
    Depth32Float: "depth32float", Depth32FloatStencil8: "depth32float-stencil8",
    BC1RGBAUnorm: "bc1-rgba-unorm", BC1RGBAUnormSrgb: "bc1-rgba-unorm-srgb", BC2RGBAUnorm: "bc2-rgba-unorm", BC2RGBAUnormSrgb: "bc2-rgba-unorm-srgb",
    BC3RGBAUnorm: "bc3-rgba-unorm", BC3RGBAUnormSrgb: "bc3-rgba-unorm-srgb", BC4RUnorm: "bc4-r-unorm", BC4RSnorm: "bc4-r-snorm",
    BC5RGUnorm: "bc5-rg-unorm", BC5RGSnorm: "bc5-rg-snorm", BC6HRGBUfloat: "bc6h-rgb-ufloat", BC6HRGBFloat: "bc6h-rgb-float",
    BC7RGBAUnorm: "bc7-rgba-unorm", BC7RGBAUnormSrgb: "bc7-rgba-unorm-srgb",
    ETC2RGB8Unorm: "etc2-rgb8unorm", ETC2RGB8UnormSrgb: "etc2-rgb8unorm-srgb", ETC2RGB8A1Unorm: "etc2-rgb8a1unorm", ETC2RGB8A1UnormSrgb: "etc2-rgb8a1unorm-srgb",
    ETC2RGBA8Unorm: "etc2-rgba8unorm", ETC2RGBA8UnormSrgb: "etc2-rgba8unorm-srgb",
    EACR11Unorm: "eac-r11unorm", EACR11Snorm: "eac-r11snorm", EACRG11Unorm: "eac-rg11unorm", EACRG11Snorm: "eac-rg11snorm",
    ...Object.fromEntries(astc.flatMap((size) => [[`ASTC${size}Unorm`, `astc-${size}-unorm`], [`ASTC${size}UnormSrgb`, `astc-${size}-unorm-srgb`]])),
  }),
  vertexFormat: enumTable("WGPUVertexFormat", Object.fromEntries([
    "Uint8", "Uint8x2", "Uint8x4", "Sint8", "Sint8x2", "Sint8x4", "Unorm8", "Unorm8x2", "Unorm8x4", "Snorm8", "Snorm8x2", "Snorm8x4",
    "Uint16", "Uint16x2", "Uint16x4", "Sint16", "Sint16x2", "Sint16x4", "Unorm16", "Unorm16x2", "Unorm16x4", "Snorm16", "Snorm16x2", "Snorm16x4",
    "Float16", "Float16x2", "Float16x4", "Float32", "Float32x2", "Float32x3", "Float32x4",
    "Uint32", "Uint32x2", "Uint32x3", "Uint32x4", "Sint32", "Sint32x2", "Sint32x3", "Sint32x4",
  ].map((name) => [name, name.toLowerCase()]).concat([["Unorm8x4BGRA", "unorm8x4-bgra"]]))),
  addressMode: enumTable("WGPUAddressMode", { ClampToEdge: "clamp-to-edge", Repeat: "repeat", MirrorRepeat: "mirror-repeat" }),
  filterMode: enumTable("WGPUFilterMode", { Nearest: "nearest", Linear: "linear" }),
  mipmapFilterMode: enumTable("WGPUMipmapFilterMode", { Nearest: "nearest", Linear: "linear" }),
  compareFunction: enumTable("WGPUCompareFunction", {
    Never: "never", Less: "less", Equal: "equal", LessEqual: "less-equal", Greater: "greater", NotEqual: "not-equal", GreaterEqual: "greater-equal", Always: "always",
  }),
  blendOperation: enumTable("WGPUBlendOperation", { Add: "add", Subtract: "subtract", ReverseSubtract: "reverse-subtract", Min: "min", Max: "max" }),
  blendFactor: enumTable("WGPUBlendFactor", {
    Zero: "zero", One: "one", Src: "src", OneMinusSrc: "one-minus-src", SrcAlpha: "src-alpha", OneMinusSrcAlpha: "one-minus-src-alpha",
    Dst: "dst", OneMinusDst: "one-minus-dst", DstAlpha: "dst-alpha", OneMinusDstAlpha: "one-minus-dst-alpha", SrcAlphaSaturated: "src-alpha-saturated",
    Constant: "constant", OneMinusConstant: "one-minus-constant", Src1: "src1", OneMinusSrc1: "one-minus-src1", Src1Alpha: "src1-alpha", OneMinusSrc1Alpha: "one-minus-src1-alpha",
  }),
  topology: enumTable("WGPUPrimitiveTopology", { PointList: "point-list", LineList: "line-list", LineStrip: "line-strip", TriangleList: "triangle-list", TriangleStrip: "triangle-strip" }),
  indexFormat: enumTable("WGPUIndexFormat", { Uint16: "uint16", Uint32: "uint32" }),
  frontFace: enumTable("WGPUFrontFace", { CCW: "ccw", CW: "cw" }),
  cullMode: enumTable("WGPUCullMode", { None: "none", Front: "front", Back: "back" }),
  stepMode: enumTable("WGPUVertexStepMode", { Vertex: "vertex", Instance: "instance" }),
  loadOp: enumTable("WGPULoadOp", { Load: "load", Clear: "clear" }),
  storeOp: enumTable("WGPUStoreOp", { Store: "store", Discard: "discard" }),
  aspect: enumTable("WGPUTextureAspect", { All: "all", StencilOnly: "stencil-only", DepthOnly: "depth-only" }),
  textureDimension: enumTable("WGPUTextureDimension", { "1D": "1d", "2D": "2d", "3D": "3d" }),
  viewDimension: enumTable("WGPUTextureViewDimension", { "1D": "1d", "2D": "2d", "2DArray": "2d-array", Cube: "cube", CubeArray: "cube-array", "3D": "3d" }),
  sampleType: enumTable("WGPUTextureSampleType", { Float: "float", UnfilterableFloat: "unfilterable-float", Depth: "depth", Sint: "sint", Uint: "uint" }),
  samplerType: enumTable("WGPUSamplerBindingType", { Filtering: "filtering", NonFiltering: "non-filtering", Comparison: "comparison" }),
  bufferType: enumTable("WGPUBufferBindingType", { Uniform: "uniform", Storage: "storage", ReadOnlyStorage: "read-only-storage" }),
  storageAccess: enumTable("WGPUStorageTextureAccess", { WriteOnly: "write-only", ReadOnly: "read-only", ReadWrite: "read-write" }),
  stencilOperation: enumTable("WGPUStencilOperation", {
    Keep: "keep", Zero: "zero", Replace: "replace", Invert: "invert",
    IncrementClamp: "increment-clamp", DecrementClamp: "decrement-clamp", IncrementWrap: "increment-wrap", DecrementWrap: "decrement-wrap",
  }),
  errorFilter: enumTable("WGPUErrorFilter", { Validation: "validation", OutOfMemory: "out-of-memory", Internal: "internal" }),
  feature: enumTable("WGPUFeatureName", {
    CoreFeaturesAndLimits: "core-features-and-limits", DepthClipControl: "depth-clip-control", Depth32FloatStencil8: "depth32float-stencil8",
    TextureCompressionBC: "texture-compression-bc", TextureCompressionBCSliced3D: "texture-compression-bc-sliced-3d",
    TextureCompressionETC2: "texture-compression-etc2", TextureCompressionASTC: "texture-compression-astc",
    TextureCompressionASTCSliced3D: "texture-compression-astc-sliced-3d", TimestampQuery: "timestamp-query",
    IndirectFirstInstance: "indirect-first-instance", ShaderF16: "shader-f16", RG11B10UfloatRenderable: "rg11b10ufloat-renderable",
    BGRA8UnormStorage: "bgra8unorm-storage", Float32Filterable: "float32-filterable", Float32Blendable: "float32-blendable",
    ClipDistances: "clip-distances", DualSourceBlending: "dual-source-blending", Subgroups: "subgroups",
    TextureFormatsTier1: "texture-formats-tier1", TextureFormatsTier2: "texture-formats-tier2", PrimitiveIndex: "primitive-index",
    TextureComponentSwizzle: "texture-component-swizzle",
  }),
};

/** The WebGPU flag bits the bridge passes through unchanged, checked against the C values once. */
function checkFlagBits() {
  if (typeof GPUBufferUsage === "undefined") return; // Node, loading the module for the import check
  const pairs = [
    [K.WGPUBufferUsage_MapRead, GPUBufferUsage.MAP_READ], [K.WGPUBufferUsage_MapWrite, GPUBufferUsage.MAP_WRITE],
    [K.WGPUBufferUsage_CopySrc, GPUBufferUsage.COPY_SRC], [K.WGPUBufferUsage_CopyDst, GPUBufferUsage.COPY_DST],
    [K.WGPUBufferUsage_Index, GPUBufferUsage.INDEX], [K.WGPUBufferUsage_Vertex, GPUBufferUsage.VERTEX],
    [K.WGPUBufferUsage_Uniform, GPUBufferUsage.UNIFORM], [K.WGPUBufferUsage_Storage, GPUBufferUsage.STORAGE],
    [K.WGPUBufferUsage_Indirect, GPUBufferUsage.INDIRECT], [K.WGPUBufferUsage_QueryResolve, GPUBufferUsage.QUERY_RESOLVE],
    [K.WGPUTextureUsage_CopySrc, GPUTextureUsage.COPY_SRC], [K.WGPUTextureUsage_CopyDst, GPUTextureUsage.COPY_DST],
    [K.WGPUTextureUsage_TextureBinding, GPUTextureUsage.TEXTURE_BINDING], [K.WGPUTextureUsage_StorageBinding, GPUTextureUsage.STORAGE_BINDING],
    [K.WGPUTextureUsage_RenderAttachment, GPUTextureUsage.RENDER_ATTACHMENT],
    [K.WGPUShaderStage_Vertex, GPUShaderStage.VERTEX], [K.WGPUShaderStage_Fragment, GPUShaderStage.FRAGMENT], [K.WGPUShaderStage_Compute, GPUShaderStage.COMPUTE],
    [K.WGPUColorWriteMask_All, GPUColorWrite.ALL], [K.WGPUMapMode_Read, GPUMapMode.READ], [K.WGPUMapMode_Write, GPUMapMode.WRITE],
  ];
  for (const [cValue, jsValue] of pairs) {
    if (Number(cValue) !== jsValue) throw new Error(`a WebGPU flag bit differs from webgpu.h (${cValue} vs ${jsValue})`);
  }
}

// ---- acquiring the GPU (the page, before the module) -----------------------------------------

/**
 * The adapter and device, acquired before the module starts so the engine's synchronous
 * wgpuInstanceRequestAdapter / wgpuAdapterRequestDevice can answer at once. Throws a sentence
 * when the browser has no WebGPU.
 */
export async function acquireGpu({ powerPreference = "high-performance", requiredLimits, requiredFeatures } = {}) {
  if (typeof navigator === "undefined" || !navigator.gpu) {
    throw new Error("This browser has no WebGPU (navigator.gpu is missing): use a current Chrome, Edge or Firefox, or Safari 26 or later, or enable WebGPU.");
  }
  const adapter = await navigator.gpu.requestAdapter({ powerPreference });
  if (!adapter) throw new Error("WebGPU is present but offered no adapter (a blocklisted GPU or driver?).");
  const device = await adapter.requestDevice({ label: "zigame", requiredLimits, requiredFeatures });
  return { adapter, device };
}

// ---- the bridge -------------------------------------------------------------------------------

/** Handle kinds, for wgpuGenerateReport's census. */
const kinds = [
  "instance", "adapter", "device", "queue", "surface", "pipelineLayout", "shaderModule", "bindGroupLayout", "bindGroup",
  "commandEncoder", "commandBuffer", "renderPassEncoder", "computePassEncoder", "renderPipeline", "computePipeline",
  "buffer", "texture", "textureView", "sampler", "querySet", "renderBundle",
];

/**
 * The canvas that the module puts the pictures of 3D models on the screens into, one after the
 * other (`src/web/model_canvas.zig`, docs/WEB.md -> "3D models on the screens"). It is in no
 * document: the bridge makes it when the module first asks for it.
 */
export const modelCanvasName = "#zigame-models";

/** The limits that are a uint64_t in webgpu.h; the others are a uint32_t. */
const wideLimits = new Set(["maxUniformBufferBindingSize", "maxStorageBufferBindingSize", "maxBufferSize"]);

/**
 * A bridge over one adapter and device. `canvas` overrides the canvas the surface selector would
 * find (an OffscreenCanvas, a test's own canvas). `surfaceFormats` is what
 * wgpuSurfaceGetCapabilities offers, in order (default: only the browser's preferred canvas
 * format). `log` receives every error and warning the bridge sees.
 */
export function createWebGpuBridge({ adapter, device, canvas = null, surfaceFormats = null, log = console } = {}) {
  checkFlagBits();
  const objects = [null];
  const counts = [0];
  const handleKinds = [null];
  const free = [];
  const surfaceOwned = new Set();
  const bufferState = new WeakMap();
  const errors = [];
  const warnings = [];
  let memory = null;
  let table = null;
  let heapAlloc = null;
  let heapFree = null;
  let view = null;
  let bytes = null;
  let nextFuture = 1n;
  const decoder = new TextDecoder();
  const encoder = new TextEncoder();

  // ---- memory ---------------------------------------------------------------------------------
  function mem() {
    if (view === null || view.buffer !== memory.buffer) {
      view = new DataView(memory.buffer);
      bytes = new Uint8Array(memory.buffer);
    }
    return view;
  }
  const u8s = () => (mem(), bytes);
  const u32 = (address) => mem().getUint32(address, true);
  const i32 = (address) => mem().getInt32(address, true);
  const u16 = (address) => mem().getUint16(address, true);
  const f32 = (address) => mem().getFloat32(address, true);
  const f64 = (address) => mem().getFloat64(address, true);
  const u64 = (address) => mem().getBigUint64(address, true);
  const u64n = (address) => Number(u64(address));
  const setU32 = (address, value) => mem().setUint32(address, value >>> 0, true);
  const setU64 = (address, value) => mem().setBigUint64(address, BigInt(value), true);

  function alloc(size) {
    const address = heapAlloc(Math.max(size, 1)) >>> 0;
    if (address === 0) throw new Error(`zigame_wgpu_alloc(${size}) failed: out of memory`);
    return address;
  }

  /** A WGPUStringView at `address`: undefined for {NULL, WGPU_STRLEN}, a string otherwise. */
  function stringView(address) {
    const data = u32(address);
    const length = u32(address + 4);
    if (data === 0) return length === STRLEN ? undefined : "";
    if (length === STRLEN) {
      const all = u8s();
      let end = data;
      while (all[end] !== 0) end++;
      return decoder.decode(all.subarray(data, end));
    }
    return decoder.decode(u8s().subarray(data, data + length));
  }

  /** UTF-8 bytes of `text` in module memory (NUL-terminated, so both C conventions read it). */
  function writeString(text) {
    const encoded = encoder.encode(text);
    const address = alloc(encoded.length + 1);
    u8s().set(encoded, address);
    u8s()[address + encoded.length] = 0;
    return { address, length: encoded.length };
  }

  /** Call `fn(pointerToStringView)` with `text` as a temporary WGPUStringView, then free it. */
  function withStringView(text, fn) {
    const string = writeString(text ?? "");
    const sv = alloc(8);
    setU32(sv, string.address);
    setU32(sv + 4, string.length);
    try {
      return fn(sv);
    } finally {
      heapFree(sv);
      heapFree(string.address);
    }
  }

  function callback(pointer, ...args) {
    if (!pointer) return;
    const target = table.get(pointer);
    if (typeof target !== "function") throw new Error(`callback ${pointer} is not in the module's function table`);
    target(...args);
  }

  /** Read a callback-info struct (passed by value = by pointer on wasm32). */
  function callbackInfo(address, struct) {
    const L = layout[struct];
    return { callback: u32(address + L.callback), userdata1: u32(address + L.userdata1), userdata2: u32(address + L.userdata2) };
  }

  /** Every chained struct under a `nextInChain` pointer at `address`: [{ sType, address }]. */
  function chain(address) {
    const found = [];
    let next = u32(address);
    while (next !== 0) {
      found.push({ sType: u32(next + layout.WGPUChainedStruct.sType), address: next });
      next = u32(next + layout.WGPUChainedStruct.next);
    }
    return found;
  }

  // ---- handles --------------------------------------------------------------------------------
  function register(object, kind) {
    if (object === null || object === undefined) return 0;
    const handle = free.length > 0 ? free.pop() : objects.length;
    objects[handle] = object;
    counts[handle] = 1;
    handleKinds[handle] = kind;
    return handle;
  }
  function get(handle) {
    handle >>>= 0;
    if (handle === 0) return null;
    const object = objects[handle];
    if (object === undefined || object === null) throw new Error(`wgpu handle ${handle} was already released`);
    return object;
  }
  const opt = (handle) => (handle >>> 0 === 0 ? undefined : get(handle));
  function addRef(handle) {
    if (handle >>> 0 !== 0) counts[handle >>> 0] += 1;
  }
  function release(handle) {
    handle >>>= 0;
    if (handle === 0 || surfaceOwned.has(handle)) return;
    if (objects[handle] === undefined || objects[handle] === null) throw new Error(`wgpu handle ${handle} released twice`);
    counts[handle] -= 1;
    if (counts[handle] === 0) {
      objects[handle] = null;
      handleKinds[handle] = null;
      free.push(handle);
    }
  }
  function census(kind) {
    let live = 0;
    for (const each of handleKinds) if (each === kind) live += 1;
    return live;
  }

  const label = (address) => stringView(address);
  const handles = (address, count) => Array.from({ length: count >>> 0 }, (_, index) => get(u32(address + index * 4)));

  function constantsOf(address, count) {
    if (count === 0) return undefined;
    const L = layout.WGPUConstantEntry;
    const record = {};
    for (let index = 0; index < count; index++) {
      const entry = address + index * L.$size;
      record[stringView(entry + L.key)] = f64(entry + L.value);
    }
    return record;
  }

  function extent3d(address) {
    const L = layout.WGPUExtent3D;
    return { width: u32(address + L.width), height: u32(address + L.height), depthOrArrayLayers: u32(address + L.depthOrArrayLayers) };
  }
  function origin3d(address) {
    const L = layout.WGPUOrigin3D;
    return { x: u32(address + L.x), y: u32(address + L.y), z: u32(address + L.z) };
  }
  function texelCopyTexture(address) {
    const L = layout.WGPUTexelCopyTextureInfo;
    return { texture: get(u32(address + L.texture)), mipLevel: u32(address + L.mipLevel), origin: origin3d(address + L.origin), aspect: js(E.aspect, u32(address + L.aspect)) };
  }
  function texelCopyLayout(address, base = 0) {
    const L = layout.WGPUTexelCopyBufferLayout;
    const bytesPerRow = u32(address + L.bytesPerRow);
    const rowsPerImage = u32(address + L.rowsPerImage);
    return {
      offset: base + u64n(address + L.offset),
      bytesPerRow: bytesPerRow === COPY_STRIDE_UNDEFINED ? undefined : bytesPerRow,
      rowsPerImage: rowsPerImage === COPY_STRIDE_UNDEFINED ? undefined : rowsPerImage,
    };
  }
  function texelCopyBuffer(address) {
    const L = layout.WGPUTexelCopyBufferInfo;
    return { buffer: get(u32(address + L.buffer)), ...texelCopyLayout(address + L.layout) };
  }
  // A `uint64_t` PARAMETER arrives as a SIGNED BigInt (wasm's i64): WGPU_WHOLE_SIZE is -1n
  // until it is read back as unsigned.
  const u64Param = (value) => BigInt.asUintN(64, BigInt(value));
  const offset64 = (value) => Number(u64Param(value));
  const size64 = (value) => {
    const unsigned = u64Param(value);
    return unsigned === WHOLE_SIZE ? undefined : Number(unsigned);
  };

  function blendComponent(address) {
    const L = layout.WGPUBlendComponent;
    return {
      operation: js(E.blendOperation, u32(address + L.operation)),
      srcFactor: js(E.blendFactor, u32(address + L.srcFactor)),
      dstFactor: js(E.blendFactor, u32(address + L.dstFactor)),
    };
  }
  function stencilFace(address) {
    const L = layout.WGPUStencilFaceState;
    return {
      compare: js(E.compareFunction, u32(address + L.compare)),
      failOp: js(E.stencilOperation, u32(address + L.failOp)),
      depthFailOp: js(E.stencilOperation, u32(address + L.depthFailOp)),
      passOp: js(E.stencilOperation, u32(address + L.passOp)),
    };
  }
  function optionalBool(value) {
    if (value === K.WGPUOptionalBool_True) return true;
    if (value === K.WGPUOptionalBool_False) return false;
    return undefined;
  }

  function renderPipelineDescriptor(address) {
    const L = layout.WGPURenderPipelineDescriptor;
    const V = layout.WGPUVertexState;
    const B = layout.WGPUVertexBufferLayout;
    const A = layout.WGPUVertexAttribute;
    const vertex = address + L.vertex;
    const buffers = [];
    for (let index = 0; index < u32(vertex + V.bufferCount); index++) {
      const entry = u32(vertex + V.buffers) + index * B.$size;
      const stepMode = u32(entry + B.stepMode);
      const attributeCount = u32(entry + B.attributeCount);
      if (stepMode === 0 && attributeCount === 0) {
        buffers.push(null); // an unused slot
        continue;
      }
      const attributes = [];
      for (let at = 0; at < attributeCount; at++) {
        const attribute = u32(entry + B.attributes) + at * A.$size;
        attributes.push({ format: js(E.vertexFormat, u32(attribute + A.format)), offset: u64n(attribute + A.offset), shaderLocation: u32(attribute + A.shaderLocation) });
      }
      buffers.push({ arrayStride: u64n(entry + B.arrayStride), stepMode: js(E.stepMode, stepMode), attributes });
    }
    const P = layout.WGPUPrimitiveState;
    const primitive = address + L.primitive;
    const M = layout.WGPUMultisampleState;
    const multisample = address + L.multisample;
    const descriptor = {
      label: label(address + L.label),
      layout: u32(address + L.layout) === 0 ? "auto" : get(u32(address + L.layout)),
      vertex: {
        module: get(u32(vertex + V.module)),
        entryPoint: stringView(vertex + V.entryPoint),
        constants: constantsOf(u32(vertex + V.constants), u32(vertex + V.constantCount)),
        buffers,
      },
      primitive: {
        topology: js(E.topology, u32(primitive + P.topology)),
        stripIndexFormat: js(E.indexFormat, u32(primitive + P.stripIndexFormat)),
        frontFace: js(E.frontFace, u32(primitive + P.frontFace)),
        cullMode: js(E.cullMode, u32(primitive + P.cullMode)),
        unclippedDepth: u32(primitive + P.unclippedDepth) !== 0 ? true : undefined,
      },
      multisample: {
        count: u32(multisample + M.count) || undefined,
        mask: u32(multisample + M.mask),
        alphaToCoverageEnabled: u32(multisample + M.alphaToCoverageEnabled) !== 0,
      },
    };
    const depthStencil = u32(address + L.depthStencil);
    if (depthStencil !== 0) {
      const D = layout.WGPUDepthStencilState;
      descriptor.depthStencil = {
        format: js(E.textureFormat, u32(depthStencil + D.format)),
        depthWriteEnabled: optionalBool(u32(depthStencil + D.depthWriteEnabled)),
        depthCompare: js(E.compareFunction, u32(depthStencil + D.depthCompare)),
        stencilFront: stencilFace(depthStencil + D.stencilFront),
        stencilBack: stencilFace(depthStencil + D.stencilBack),
        stencilReadMask: u32(depthStencil + D.stencilReadMask),
        stencilWriteMask: u32(depthStencil + D.stencilWriteMask),
        depthBias: i32(depthStencil + D.depthBias),
        depthBiasSlopeScale: f32(depthStencil + D.depthBiasSlopeScale),
        depthBiasClamp: f32(depthStencil + D.depthBiasClamp),
      };
    }
    const fragment = u32(address + L.fragment);
    if (fragment !== 0) {
      const F = layout.WGPUFragmentState;
      const T = layout.WGPUColorTargetState;
      const targets = [];
      for (let index = 0; index < u32(fragment + F.targetCount); index++) {
        const target = u32(fragment + F.targets) + index * T.$size;
        const format = u32(target + T.format);
        if (format === 0) {
          targets.push(null);
          continue;
        }
        const blend = u32(target + T.blend);
        targets.push({
          format: js(E.textureFormat, format),
          blend: blend === 0 ? undefined : { color: blendComponent(blend + layout.WGPUBlendState.color), alpha: blendComponent(blend + layout.WGPUBlendState.alpha) },
          writeMask: u64n(target + T.writeMask),
        });
      }
      descriptor.fragment = {
        module: get(u32(fragment + F.module)),
        entryPoint: stringView(fragment + F.entryPoint),
        constants: constantsOf(u32(fragment + F.constants), u32(fragment + F.constantCount)),
        targets,
      };
    }
    return descriptor;
  }

  function bindGroupLayoutEntries(address, count) {
    const L = layout.WGPUBindGroupLayoutEntry;
    const entries = [];
    for (let index = 0; index < count; index++) {
      const entry = address + index * L.$size;
      const out = { binding: u32(entry + L.binding), visibility: u64n(entry + L.visibility) };
      const buffer = entry + L.buffer;
      const bufferType = u32(buffer + layout.WGPUBufferBindingLayout.type);
      if (bufferType !== K.WGPUBufferBindingType_BindingNotUsed) {
        out.buffer = {
          type: js(E.bufferType, bufferType === K.WGPUBufferBindingType_Undefined ? 0 : bufferType),
          hasDynamicOffset: u32(buffer + layout.WGPUBufferBindingLayout.hasDynamicOffset) !== 0,
          minBindingSize: u64n(buffer + layout.WGPUBufferBindingLayout.minBindingSize),
        };
      }
      const sampler = entry + L.sampler;
      const samplerType = u32(sampler + layout.WGPUSamplerBindingLayout.type);
      if (samplerType !== K.WGPUSamplerBindingType_BindingNotUsed) {
        out.sampler = { type: js(E.samplerType, samplerType === K.WGPUSamplerBindingType_Undefined ? 0 : samplerType) };
      }
      const texture = entry + L.texture;
      const sampleType = u32(texture + layout.WGPUTextureBindingLayout.sampleType);
      if (sampleType !== K.WGPUTextureSampleType_BindingNotUsed) {
        out.texture = {
          sampleType: js(E.sampleType, sampleType === K.WGPUTextureSampleType_Undefined ? 0 : sampleType),
          viewDimension: js(E.viewDimension, u32(texture + layout.WGPUTextureBindingLayout.viewDimension)),
          multisampled: u32(texture + layout.WGPUTextureBindingLayout.multisampled) !== 0,
        };
      }
      const storage = entry + L.storageTexture;
      const access = u32(storage + layout.WGPUStorageTextureBindingLayout.access);
      if (access !== K.WGPUStorageTextureAccess_BindingNotUsed) {
        out.storageTexture = {
          access: js(E.storageAccess, access === K.WGPUStorageTextureAccess_Undefined ? 0 : access),
          format: js(E.textureFormat, u32(storage + layout.WGPUStorageTextureBindingLayout.format)),
          viewDimension: js(E.viewDimension, u32(storage + layout.WGPUStorageTextureBindingLayout.viewDimension)),
        };
      }
      entries.push(out);
    }
    return entries;
  }

  function bindGroupEntries(address, count) {
    const L = layout.WGPUBindGroupEntry;
    const entries = [];
    for (let index = 0; index < count; index++) {
      const entry = address + index * L.$size;
      const binding = u32(entry + L.binding);
      const buffer = u32(entry + L.buffer);
      const sampler = u32(entry + L.sampler);
      const textureView = u32(entry + L.textureView);
      let resource;
      if (buffer !== 0) resource = { buffer: get(buffer), offset: u64n(entry + L.offset), size: size64(u64(entry + L.size)) };
      else if (sampler !== 0) resource = get(sampler);
      else if (textureView !== 0) resource = get(textureView);
      else throw new Error(`bind group entry ${binding} names no buffer, sampler or texture view`);
      entries.push({ binding, resource });
    }
    return entries;
  }

  function trackShader(module, what) {
    if (typeof module.getCompilationInfo !== "function") return;
    module.getCompilationInfo().then((info) => {
      for (const message of info.messages) {
        const line = `${what}: ${message.type} at ${message.lineNum}:${message.linePos}: ${message.message}`;
        if (message.type === "error") {
          errors.push(line);
          log.error(line);
        } else if (message.type === "warning") {
          warnings.push(line);
        }
      }
    });
  }

  let modelCanvas = null;

  function surfaceCanvas(selector) {
    if (selector === modelCanvasName) {
      modelCanvas ??= typeof OffscreenCanvas === "function" ? new OffscreenCanvas(1, 1) : document.createElement("canvas");
      return modelCanvas;
    }
    if (canvas) return canvas;
    if (typeof document === "undefined") throw new Error("wgpuInstanceCreateSurface: no document to find a canvas in (pass `canvas`)");
    const found = document.querySelector(selector);
    if (!found) throw new Error(`wgpuInstanceCreateSurface: no element matches ${selector}`);
    return found;
  }

  // Only the browser's preferred canvas format: offered the other 8-bit one too, the engine took
  // RGBA8 straight in on a browser that prefers BGRA, and Firefox's software compositor (headless,
  // or any Firefox on software WebRender) aborts the whole browser on an rgba8unorm canvas
  // ("Unhandled external image format", Firefox 156). With one format the engine draws through
  // its present pass wherever BGRA is preferred (docs/WEB.md -> "Browsers").
  function offeredFormats() {
    if (surfaceFormats) return surfaceFormats;
    return [typeof navigator !== "undefined" && navigator.gpu ? navigator.gpu.getPreferredCanvasFormat() : "bgra8unorm"];
  }

  const future = () => nextFuture++;

  function mapStatus(error) {
    if (error && error.name === "AbortError") return K.WGPUMapAsyncStatus_Aborted;
    return K.WGPUMapAsyncStatus_Error;
  }

  function errorType(error) {
    if (!error) return K.WGPUErrorType_NoError;
    if (typeof GPUValidationError !== "undefined" && error instanceof GPUValidationError) return K.WGPUErrorType_Validation;
    if (typeof GPUOutOfMemoryError !== "undefined" && error instanceof GPUOutOfMemoryError) return K.WGPUErrorType_OutOfMemory;
    if (typeof GPUInternalError !== "undefined" && error instanceof GPUInternalError) return K.WGPUErrorType_Internal;
    return K.WGPUErrorType_Unknown;
  }

  function deviceEvents(deviceHandle, descriptor) {
    const D = layout.WGPUDeviceDescriptor;
    const uncaptured = callbackInfo(descriptor + D.uncapturedErrorCallbackInfo, "WGPUUncapturedErrorCallbackInfo");
    const lost = callbackInfo(descriptor + D.deviceLostCallbackInfo, "WGPUDeviceLostCallbackInfo");
    if (uncaptured.callback) {
      device.addEventListener("uncapturederror", (event) => {
        const slot = alloc(4);
        setU32(slot, deviceHandle);
        try {
          withStringView(event.error.message, (message) => callback(uncaptured.callback, slot, errorType(event.error), message, uncaptured.userdata1, uncaptured.userdata2));
        } finally {
          heapFree(slot);
        }
      });
    }
    if (lost.callback) {
      device.lost.then((info) => {
        const slot = alloc(4);
        setU32(slot, deviceHandle);
        const reason = info.reason === "destroyed" ? K.WGPUDeviceLostReason_Destroyed : K.WGPUDeviceLostReason_Unknown;
        try {
          withStringView(info.message, (message) => callback(lost.callback, slot, reason, message, lost.userdata1, lost.userdata2));
        } finally {
          heapFree(slot);
        }
      });
    }
  }

  // Every uncaptured error is recorded whether or not the engine installed a callback: in a
  // browser a validation error does not abort, so a test must be able to ask for them.
  device.addEventListener("uncapturederror", (event) => {
    errors.push(event.error.message);
    log.error(`WebGPU: ${event.error.message}`);
  });

  let pipelinesAsked = 0;

  // ---- the imports ----------------------------------------------------------------------------
  const wgpu = {
    // instance, adapter, device
    wgpuCreateInstance(descriptor) {
      return register({ instance: true }, "instance");
    },
    wgpuInstanceAddRef: addRef,
    wgpuInstanceRelease: release,
    wgpuInstanceProcessEvents(instance) {},
    wgpuInstanceRequestAdapter(instance, options, callbackInfoAddress) {
      const info = callbackInfo(callbackInfoAddress, "WGPURequestAdapterCallbackInfo");
      const handle = register(adapter, "adapter");
      withStringView("", (message) => callback(info.callback, K.WGPURequestAdapterStatus_Success, handle, message, info.userdata1, info.userdata2));
      return future();
    },
    wgpuInstanceCreateSurface(instance, descriptor) {
      const selector = chain(descriptor + layout.WGPUSurfaceDescriptor.nextInChain)
        .find((link) => link.sType === K.WGPUSType_EmscriptenSurfaceSourceCanvasHTMLSelector);
      if (!selector) throw new Error("wgpuInstanceCreateSurface: the web needs a WGPUEmscriptenSurfaceSourceCanvasHTMLSelector chained on (docs/WEB.md)");
      const element = surfaceCanvas(stringView(selector.address + layout.WGPUEmscriptenSurfaceSourceCanvasHTMLSelector.selector));
      const context = element.getContext("webgpu");
      if (!context) throw new Error("wgpuInstanceCreateSurface: the canvas gave no webgpu context");
      return register({ canvas: element, context, current: 0, configured: null }, "surface");
    },
    wgpuAdapterAddRef: addRef,
    wgpuAdapterRelease: release,
    wgpuAdapterGetInfo(adapterHandle, info) {
      const L = layout.WGPUAdapterInfo;
      const adapter = get(adapterHandle);
      const source = adapter.info ?? {};
      for (const field of ["vendor", "architecture", "device", "description"]) {
        const string = writeString(source[field] ?? "");
        setU32(info + L[field], string.address);
        setU32(info + L[field] + 4, string.length);
      }
      setU32(info + L.backendType, K.WGPUBackendType_WebGPU);
      setU32(info + L.adapterType, source.isFallbackAdapter ?? adapter.isFallbackAdapter ? K.WGPUAdapterType_CPU : K.WGPUAdapterType_Unknown);
      setU32(info + L.vendorID, 0);
      setU32(info + L.deviceID, 0);
      setU32(info + L.subgroupMinSize, source.subgroupMinSize ?? 0);
      setU32(info + L.subgroupMaxSize, source.subgroupMaxSize ?? 0);
      return K.WGPUStatus_Success;
    },
    wgpuAdapterInfoFreeMembers(info) {
      const L = layout.WGPUAdapterInfo;
      for (const field of ["vendor", "architecture", "device", "description"]) heapFree(u32(info + L[field]));
    },
    wgpuAdapterHasFeature(adapterHandle, feature) {
      const name = E.feature.toJs.get(feature);
      return name !== undefined && get(adapterHandle).features.has(name) ? 1 : 0;
    },
    wgpuAdapterRequestDevice(adapterHandle, descriptor, callbackInfoAddress) {
      const info = callbackInfo(callbackInfoAddress, "WGPURequestDeviceCallbackInfo");
      const handle = register(device, "device");
      if (descriptor !== 0) deviceEvents(handle, descriptor);
      withStringView("", (message) => callback(info.callback, K.WGPURequestDeviceStatus_Success, handle, message, info.userdata1, info.userdata2));
      return future();
    },
    wgpuDeviceAddRef: addRef,
    wgpuDeviceRelease: release,
    wgpuDeviceDestroy(deviceHandle) {
      get(deviceHandle).destroy();
    },
    wgpuDeviceGetQueue(deviceHandle) {
      return register(get(deviceHandle).queue, "queue");
    },
    wgpuDeviceGetLimits(deviceHandle, limits) {
      const source = get(deviceHandle).limits;
      for (const [field, offset] of Object.entries(layout.WGPULimits)) {
        if (field.startsWith("$") || field === "nextInChain") continue;
        // 0 for what this browser has no word of.
        (wideLimits.has(field) ? setU64 : setU32)(limits + offset, source[field] ?? 0);
      }
      return K.WGPUStatus_Success;
    },
    wgpuDeviceHasFeature(deviceHandle, feature) {
      const name = E.feature.toJs.get(feature);
      return name !== undefined && get(deviceHandle).features.has(name) ? 1 : 0;
    },
    wgpuDevicePoll(deviceHandle, wait, submissionIndex) {
      return 1; // the browser runs the queue; there is nothing to pump
    },
    wgpuDevicePushErrorScope(deviceHandle, filter) {
      get(deviceHandle).pushErrorScope(js(E.errorFilter, filter));
    },
    wgpuDevicePopErrorScope(deviceHandle, callbackInfoAddress) {
      const info = callbackInfo(callbackInfoAddress, "WGPUPopErrorScopeCallbackInfo");
      get(deviceHandle).popErrorScope().then(
        (error) => withStringView(error ? error.message : "", (message) => callback(info.callback, K.WGPUPopErrorScopeStatus_Success, errorType(error), message, info.userdata1, info.userdata2)),
        (error) => withStringView(String(error), (message) => callback(info.callback, K.WGPUPopErrorScopeStatus_Error, K.WGPUErrorType_Unknown, message, info.userdata1, info.userdata2)),
      );
      return future();
    },
    wgpuGenerateReport(instance, report) {
      const G = layout.WGPUGlobalReport;
      const H = layout.WGPUHubReport;
      const R = layout.WGPURegistryReport;
      const lanes = {
        adapters: "adapter", devices: "device", queues: "queue", pipelineLayouts: "pipelineLayout", shaderModules: "shaderModule",
        bindGroupLayouts: "bindGroupLayout", bindGroups: "bindGroup", commandBuffers: "commandBuffer", renderBundles: "renderBundle",
        renderPipelines: "renderPipeline", computePipelines: "computePipeline", querySets: "querySet", buffers: "buffer",
        textures: "texture", textureViews: "textureView", samplers: "sampler",
      };
      for (const [field, kind] of Object.entries(lanes)) setU32(report + G.hub + H[field] + R.numAllocated, census(kind));
      setU32(report + G.surfaces + R.numAllocated, census("surface"));
    },

    // surface
    wgpuSurfaceAddRef: addRef,
    wgpuSurfaceRelease(surface) {
      const record = objects[surface >>> 0];
      if (record && counts[surface >>> 0] === 1 && record.current) {
        surfaceOwned.delete(record.current);
        release(record.current);
        record.current = 0;
      }
      release(surface);
    },
    wgpuSurfaceGetCapabilities(surface, adapterHandle, capabilities) {
      const L = layout.WGPUSurfaceCapabilities;
      const formats = offeredFormats().map((name) => E.textureFormat.toC.get(name));
      const list = (values) => {
        const address = alloc(values.length * 4);
        values.forEach((value, index) => setU32(address + index * 4, value));
        return address;
      };
      setU64(capabilities + L.usages, K.WGPUTextureUsage_RenderAttachment | K.WGPUTextureUsage_CopySrc | K.WGPUTextureUsage_CopyDst | K.WGPUTextureUsage_TextureBinding);
      setU32(capabilities + L.formatCount, formats.length);
      setU32(capabilities + L.formats, list(formats));
      setU32(capabilities + L.presentModeCount, 1);
      setU32(capabilities + L.presentModes, list([K.WGPUPresentMode_Fifo]));
      setU32(capabilities + L.alphaModeCount, 2);
      setU32(capabilities + L.alphaModes, list([K.WGPUCompositeAlphaMode_Opaque, K.WGPUCompositeAlphaMode_Premultiplied]));
      return K.WGPUStatus_Success;
    },
    wgpuSurfaceCapabilitiesFreeMembers(capabilities) {
      const L = layout.WGPUSurfaceCapabilities;
      heapFree(u32(capabilities + L.formats));
      heapFree(u32(capabilities + L.presentModes));
      heapFree(u32(capabilities + L.alphaModes));
    },
    wgpuSurfaceConfigure(surface, config) {
      const L = layout.WGPUSurfaceConfiguration;
      const record = get(surface);
      const width = u32(config + L.width);
      const height = u32(config + L.height);
      if (record.canvas.width !== width) record.canvas.width = width;
      if (record.canvas.height !== height) record.canvas.height = height;
      const alpha = u32(config + L.alphaMode);
      const viewFormats = [];
      for (let index = 0; index < u32(config + L.viewFormatCount); index++) viewFormats.push(js(E.textureFormat, u32(u32(config + L.viewFormats) + index * 4)));
      record.configured = {
        device: get(u32(config + L.device)),
        format: js(E.textureFormat, u32(config + L.format)),
        usage: u64n(config + L.usage),
        alphaMode: alpha === K.WGPUCompositeAlphaMode_Premultiplied ? "premultiplied" : "opaque",
        viewFormats,
      };
      record.context.configure(record.configured);
    },
    wgpuSurfaceUnconfigure(surface) {
      get(surface).context.unconfigure();
    },
    wgpuSurfaceGetCurrentTexture(surface, surfaceTexture) {
      const L = layout.WGPUSurfaceTexture;
      const record = get(surface);
      const texture = record.context.getCurrentTexture();
      // One texture per frame, owned by the surface: the engine never releases it.
      if (!record.current || objects[record.current] !== texture) {
        if (record.current) {
          surfaceOwned.delete(record.current);
          release(record.current);
        }
        record.current = register(texture, "texture");
        surfaceOwned.add(record.current);
      }
      setU32(surfaceTexture + L.texture, record.current);
      setU32(surfaceTexture + L.status, K.WGPUSurfaceGetCurrentTextureStatus_SuccessOptimal);
    },
    wgpuSurfacePresent(surface) {
      return K.WGPUStatus_Success; // the browser presents the canvas when this task ends
    },

    // queue
    wgpuQueueAddRef: addRef,
    wgpuQueueRelease: release,
    wgpuQueueSubmit(queue, commandCount, commands) {
      get(queue).submit(handles(commands, commandCount));
    },
    wgpuQueueWriteBuffer(queue, buffer, bufferOffset, data, size) {
      get(queue).writeBuffer(get(buffer), offset64(bufferOffset), memory.buffer, data >>> 0, size >>> 0);
    },
    wgpuQueueWriteTexture(queue, destination, data, dataSize, dataLayout, writeSize) {
      const source = new Uint8Array(memory.buffer, data >>> 0, dataSize >>> 0);
      get(queue).writeTexture(texelCopyTexture(destination), source, texelCopyLayout(dataLayout), extent3d(writeSize));
    },
    wgpuQueueOnSubmittedWorkDone(queue, callbackInfoAddress) {
      const info = callbackInfo(callbackInfoAddress, "WGPUQueueWorkDoneCallbackInfo");
      get(queue).onSubmittedWorkDone().then(
        () => withStringView("", (message) => callback(info.callback, K.WGPUQueueWorkDoneStatus_Success, message, info.userdata1, info.userdata2)),
        (error) => withStringView(String(error), (message) => callback(info.callback, K.WGPUQueueWorkDoneStatus_Error, message, info.userdata1, info.userdata2)),
      );
      return future();
    },

    // buffers
    wgpuDeviceCreateBuffer(deviceHandle, descriptor) {
      const L = layout.WGPUBufferDescriptor;
      const mappedAtCreation = u32(descriptor + L.mappedAtCreation) !== 0;
      const buffer = get(deviceHandle).createBuffer({
        label: label(descriptor + L.label),
        usage: u64n(descriptor + L.usage),
        size: u64n(descriptor + L.size),
        mappedAtCreation,
      });
      bufferState.set(buffer, { writable: mappedAtCreation, ranges: [] });
      return register(buffer, "buffer");
    },
    wgpuBufferAddRef: addRef,
    wgpuBufferRelease: release,
    wgpuBufferDestroy(buffer) {
      get(buffer).destroy();
    },
    wgpuBufferGetSize(buffer) {
      return BigInt(get(buffer).size);
    },
    wgpuBufferGetUsage(buffer) {
      return BigInt(get(buffer).usage);
    },
    wgpuBufferGetMapState(buffer) {
      const state = get(buffer).mapState;
      if (state === "mapped") return K.WGPUBufferMapState_Mapped;
      if (state === "pending") return K.WGPUBufferMapState_Pending;
      return K.WGPUBufferMapState_Unmapped;
    },
    wgpuBufferMapAsync(buffer, mode, offset, size, callbackInfoAddress) {
      const info = callbackInfo(callbackInfoAddress, "WGPUBufferMapCallbackInfo");
      const target = get(buffer);
      const length = size >>> 0 === WHOLE_MAP_SIZE ? undefined : size >>> 0;
      target.mapAsync(offset64(mode), offset >>> 0, length).then(
        () => {
          bufferState.get(target).writable = (offset64(mode) & K.WGPUMapMode_Write) !== 0;
          withStringView("", (message) => callback(info.callback, K.WGPUMapAsyncStatus_Success, message, info.userdata1, info.userdata2));
        },
        (error) => withStringView(String(error.message ?? error), (message) => callback(info.callback, mapStatus(error), message, info.userdata1, info.userdata2)),
      );
      return future();
    },
    wgpuBufferGetMappedRange(buffer, offset, size) {
      return mappedRange(buffer, offset, size, true);
    },
    wgpuBufferGetConstMappedRange(buffer, offset, size) {
      return mappedRange(buffer, offset, size, false);
    },
    wgpuBufferUnmap(buffer) {
      const target = get(buffer);
      const state = bufferState.get(target);
      for (const range of state.ranges) {
        if (range.writable) new Uint8Array(range.arrayBuffer).set(u8s().subarray(range.address, range.address + range.length));
        heapFree(range.address);
      }
      state.ranges = [];
      state.writable = false;
      target.unmap();
    },

    // textures, views, samplers
    wgpuDeviceCreateTexture(deviceHandle, descriptor) {
      const L = layout.WGPUTextureDescriptor;
      const viewFormats = [];
      for (let index = 0; index < u32(descriptor + L.viewFormatCount); index++) viewFormats.push(js(E.textureFormat, u32(u32(descriptor + L.viewFormats) + index * 4)));
      return register(get(deviceHandle).createTexture({
        label: label(descriptor + L.label),
        usage: u64n(descriptor + L.usage),
        dimension: js(E.textureDimension, u32(descriptor + L.dimension)),
        size: extent3d(descriptor + L.size),
        format: js(E.textureFormat, u32(descriptor + L.format)),
        mipLevelCount: u32(descriptor + L.mipLevelCount),
        sampleCount: u32(descriptor + L.sampleCount),
        viewFormats,
      }), "texture");
    },
    wgpuTextureAddRef: addRef,
    wgpuTextureRelease: release,
    wgpuTextureDestroy(texture) {
      get(texture).destroy();
    },
    wgpuTextureCreateView(texture, descriptor) {
      if (descriptor === 0) return register(get(texture).createView(), "textureView");
      const L = layout.WGPUTextureViewDescriptor;
      const mipLevelCount = u32(descriptor + L.mipLevelCount);
      const arrayLayerCount = u32(descriptor + L.arrayLayerCount);
      const usage = u64n(descriptor + L.usage);
      return register(get(texture).createView({
        label: label(descriptor + L.label),
        format: js(E.textureFormat, u32(descriptor + L.format)),
        dimension: js(E.viewDimension, u32(descriptor + L.dimension)),
        baseMipLevel: u32(descriptor + L.baseMipLevel),
        mipLevelCount: mipLevelCount === MIP_LEVEL_COUNT_UNDEFINED ? undefined : mipLevelCount,
        baseArrayLayer: u32(descriptor + L.baseArrayLayer),
        arrayLayerCount: arrayLayerCount === ARRAY_LAYER_COUNT_UNDEFINED ? undefined : arrayLayerCount,
        aspect: js(E.aspect, u32(descriptor + L.aspect)),
        usage: usage === 0 ? undefined : usage,
      }), "textureView");
    },
    wgpuTextureGetFormat(texture) {
      return E.textureFormat.toC.get(get(texture).format) ?? 0;
    },
    wgpuTextureGetWidth(texture) {
      return get(texture).width;
    },
    wgpuTextureGetHeight(texture) {
      return get(texture).height;
    },
    wgpuTextureGetDepthOrArrayLayers(texture) {
      return get(texture).depthOrArrayLayers;
    },
    wgpuTextureGetMipLevelCount(texture) {
      return get(texture).mipLevelCount;
    },
    wgpuTextureGetSampleCount(texture) {
      return get(texture).sampleCount;
    },
    wgpuTextureGetUsage(texture) {
      return BigInt(get(texture).usage);
    },
    wgpuTextureViewAddRef: addRef,
    wgpuTextureViewRelease: release,
    wgpuDeviceCreateSampler(deviceHandle, descriptor) {
      if (descriptor === 0) return register(get(deviceHandle).createSampler(), "sampler");
      const L = layout.WGPUSamplerDescriptor;
      return register(get(deviceHandle).createSampler({
        label: label(descriptor + L.label),
        addressModeU: js(E.addressMode, u32(descriptor + L.addressModeU)),
        addressModeV: js(E.addressMode, u32(descriptor + L.addressModeV)),
        addressModeW: js(E.addressMode, u32(descriptor + L.addressModeW)),
        magFilter: js(E.filterMode, u32(descriptor + L.magFilter)),
        minFilter: js(E.filterMode, u32(descriptor + L.minFilter)),
        mipmapFilter: js(E.mipmapFilterMode, u32(descriptor + L.mipmapFilter)),
        lodMinClamp: f32(descriptor + L.lodMinClamp),
        lodMaxClamp: f32(descriptor + L.lodMaxClamp),
        compare: js(E.compareFunction, u32(descriptor + L.compare)),
        maxAnisotropy: u16(descriptor + L.maxAnisotropy) || undefined,
      }), "sampler");
    },
    wgpuSamplerAddRef: addRef,
    wgpuSamplerRelease: release,

    // shaders, layouts, pipelines
    wgpuDeviceCreateShaderModule(deviceHandle, descriptor) {
      const L = layout.WGPUShaderModuleDescriptor;
      const wgsl = chain(descriptor + L.nextInChain).find((link) => link.sType === K.WGPUSType_ShaderSourceWGSL);
      if (!wgsl) throw new Error("wgpuDeviceCreateShaderModule: only WGSL shaders run in a browser (no WGPUShaderSourceWGSL in the chain)");
      const name = label(descriptor + L.label);
      const module = get(deviceHandle).createShaderModule({ label: name, code: stringView(wgsl.address + layout.WGPUShaderSourceWGSL.code) });
      trackShader(module, name ?? "shader");
      return register(module, "shaderModule");
    },
    wgpuShaderModuleAddRef: addRef,
    wgpuShaderModuleRelease: release,
    wgpuDeviceCreateBindGroupLayout(deviceHandle, descriptor) {
      const L = layout.WGPUBindGroupLayoutDescriptor;
      return register(get(deviceHandle).createBindGroupLayout({
        label: label(descriptor + L.label),
        entries: bindGroupLayoutEntries(u32(descriptor + L.entries), u32(descriptor + L.entryCount)),
      }), "bindGroupLayout");
    },
    wgpuBindGroupLayoutAddRef: addRef,
    wgpuBindGroupLayoutRelease: release,
    wgpuDeviceCreateBindGroup(deviceHandle, descriptor) {
      const L = layout.WGPUBindGroupDescriptor;
      return register(get(deviceHandle).createBindGroup({
        label: label(descriptor + L.label),
        layout: get(u32(descriptor + L.layout)),
        entries: bindGroupEntries(u32(descriptor + L.entries), u32(descriptor + L.entryCount)),
      }), "bindGroup");
    },
    wgpuBindGroupAddRef: addRef,
    wgpuBindGroupRelease: release,
    wgpuDeviceCreatePipelineLayout(deviceHandle, descriptor) {
      const L = layout.WGPUPipelineLayoutDescriptor;
      return register(get(deviceHandle).createPipelineLayout({
        label: label(descriptor + L.label),
        bindGroupLayouts: handles(u32(descriptor + L.bindGroupLayouts), u32(descriptor + L.bindGroupLayoutCount)),
      }), "pipelineLayout");
    },
    wgpuPipelineLayoutAddRef: addRef,
    wgpuPipelineLayoutRelease: release,
    wgpuDeviceCreateRenderPipeline(deviceHandle, descriptor) {
      pipelinesAsked++;
      return register(get(deviceHandle).createRenderPipeline(renderPipelineDescriptor(descriptor)), "renderPipeline");
    },
    wgpuRenderPipelineAddRef: addRef,
    wgpuRenderPipelineRelease: release,
    wgpuRenderPipelineGetBindGroupLayout(pipeline, groupIndex) {
      return register(get(pipeline).getBindGroupLayout(groupIndex >>> 0), "bindGroupLayout");
    },
    wgpuDeviceCreateComputePipeline(deviceHandle, descriptor) {
      pipelinesAsked++;
      const L = layout.WGPUComputePipelineDescriptor;
      const C = layout.WGPUComputeState;
      const compute = descriptor + L.compute;
      return register(get(deviceHandle).createComputePipeline({
        label: label(descriptor + L.label),
        layout: u32(descriptor + L.layout) === 0 ? "auto" : get(u32(descriptor + L.layout)),
        compute: {
          module: get(u32(compute + C.module)),
          entryPoint: stringView(compute + C.entryPoint),
          constants: constantsOf(u32(compute + C.constants), u32(compute + C.constantCount)),
        },
      }), "computePipeline");
    },
    wgpuComputePipelineAddRef: addRef,
    wgpuComputePipelineRelease: release,
    wgpuComputePipelineGetBindGroupLayout(pipeline, groupIndex) {
      return register(get(pipeline).getBindGroupLayout(groupIndex >>> 0), "bindGroupLayout");
    },

    // command encoding
    wgpuDeviceCreateCommandEncoder(deviceHandle, descriptor) {
      const name = descriptor === 0 ? undefined : label(descriptor + layout.WGPUCommandEncoderDescriptor.label);
      return register(get(deviceHandle).createCommandEncoder({ label: name }), "commandEncoder");
    },
    wgpuCommandEncoderAddRef: addRef,
    wgpuCommandEncoderRelease: release,
    wgpuCommandEncoderFinish(encoderHandle, descriptor) {
      const name = descriptor === 0 ? undefined : label(descriptor + layout.WGPUCommandBufferDescriptor.label);
      return register(get(encoderHandle).finish({ label: name }), "commandBuffer");
    },
    wgpuCommandBufferAddRef: addRef,
    wgpuCommandBufferRelease: release,
    wgpuCommandEncoderBeginRenderPass(encoderHandle, descriptor) {
      const L = layout.WGPURenderPassDescriptor;
      const C = layout.WGPURenderPassColorAttachment;
      const colorAttachments = [];
      for (let index = 0; index < u32(descriptor + L.colorAttachmentCount); index++) {
        const attachment = u32(descriptor + L.colorAttachments) + index * C.$size;
        const target = u32(attachment + C.view);
        if (target === 0) {
          colorAttachments.push(null);
          continue;
        }
        const depthSlice = u32(attachment + C.depthSlice);
        const clear = attachment + C.clearValue;
        const W = layout.WGPUColor;
        colorAttachments.push({
          view: get(target),
          depthSlice: depthSlice === DEPTH_SLICE_UNDEFINED ? undefined : depthSlice,
          resolveTarget: opt(u32(attachment + C.resolveTarget)),
          loadOp: js(E.loadOp, u32(attachment + C.loadOp)),
          storeOp: js(E.storeOp, u32(attachment + C.storeOp)),
          clearValue: { r: f64(clear + W.r), g: f64(clear + W.g), b: f64(clear + W.b), a: f64(clear + W.a) },
        });
      }
      const pass = { label: label(descriptor + L.label), colorAttachments };
      const depth = u32(descriptor + L.depthStencilAttachment);
      if (depth !== 0) {
        const D = layout.WGPURenderPassDepthStencilAttachment;
        const clearDepth = f32(depth + D.depthClearValue);
        pass.depthStencilAttachment = {
          view: get(u32(depth + D.view)),
          depthLoadOp: js(E.loadOp, u32(depth + D.depthLoadOp)),
          depthStoreOp: js(E.storeOp, u32(depth + D.depthStoreOp)),
          depthClearValue: Number.isNaN(clearDepth) ? undefined : clearDepth,
          depthReadOnly: u32(depth + D.depthReadOnly) !== 0,
          stencilLoadOp: js(E.loadOp, u32(depth + D.stencilLoadOp)),
          stencilStoreOp: js(E.storeOp, u32(depth + D.stencilStoreOp)),
          stencilClearValue: u32(depth + D.stencilClearValue),
          stencilReadOnly: u32(depth + D.stencilReadOnly) !== 0,
        };
      }
      const querySet = u32(descriptor + L.occlusionQuerySet);
      if (querySet !== 0) pass.occlusionQuerySet = get(querySet);
      return register(get(encoderHandle).beginRenderPass(pass), "renderPassEncoder");
    },
    wgpuCommandEncoderBeginComputePass(encoderHandle, descriptor) {
      const name = descriptor === 0 ? undefined : label(descriptor + layout.WGPUComputePassDescriptor.label);
      return register(get(encoderHandle).beginComputePass({ label: name }), "computePassEncoder");
    },
    wgpuCommandEncoderCopyBufferToBuffer(encoderHandle, source, sourceOffset, destination, destinationOffset, size) {
      get(encoderHandle).copyBufferToBuffer(get(source), offset64(sourceOffset), get(destination), offset64(destinationOffset), size64(size));
    },
    wgpuCommandEncoderCopyBufferToTexture(encoderHandle, source, destination, copySize) {
      get(encoderHandle).copyBufferToTexture(texelCopyBuffer(source), texelCopyTexture(destination), extent3d(copySize));
    },
    wgpuCommandEncoderCopyTextureToBuffer(encoderHandle, source, destination, copySize) {
      get(encoderHandle).copyTextureToBuffer(texelCopyTexture(source), texelCopyBuffer(destination), extent3d(copySize));
    },
    wgpuCommandEncoderCopyTextureToTexture(encoderHandle, source, destination, copySize) {
      get(encoderHandle).copyTextureToTexture(texelCopyTexture(source), texelCopyTexture(destination), extent3d(copySize));
    },
    wgpuCommandEncoderClearBuffer(encoderHandle, buffer, offset, size) {
      get(encoderHandle).clearBuffer(get(buffer), offset64(offset), size64(size));
    },

    // render pass
    wgpuRenderPassEncoderAddRef: addRef,
    wgpuRenderPassEncoderRelease: release,
    wgpuRenderPassEncoderEnd(pass) {
      get(pass).end();
    },
    wgpuRenderPassEncoderSetPipeline(pass, pipeline) {
      get(pass).setPipeline(get(pipeline));
    },
    wgpuRenderPassEncoderSetBindGroup(pass, groupIndex, group, dynamicOffsetCount, dynamicOffsets) {
      const offsets = dynamicOffsetCount >>> 0 === 0 ? undefined : Array.from({ length: dynamicOffsetCount >>> 0 }, (_, index) => u32(dynamicOffsets + index * 4));
      get(pass).setBindGroup(groupIndex >>> 0, opt(group) ?? null, offsets);
    },
    wgpuRenderPassEncoderSetVertexBuffer(pass, slot, buffer, offset, size) {
      get(pass).setVertexBuffer(slot >>> 0, opt(buffer) ?? null, offset64(offset), size64(size));
    },
    wgpuRenderPassEncoderSetIndexBuffer(pass, buffer, format, offset, size) {
      get(pass).setIndexBuffer(get(buffer), js(E.indexFormat, format), offset64(offset), size64(size));
    },
    wgpuRenderPassEncoderDraw(pass, vertexCount, instanceCount, firstVertex, firstInstance) {
      get(pass).draw(vertexCount >>> 0, instanceCount >>> 0, firstVertex >>> 0, firstInstance >>> 0);
    },
    wgpuRenderPassEncoderDrawIndexed(pass, indexCount, instanceCount, firstIndex, baseVertex, firstInstance) {
      get(pass).drawIndexed(indexCount >>> 0, instanceCount >>> 0, firstIndex >>> 0, baseVertex, firstInstance >>> 0);
    },
    // A crowd's GPU-driven draws (docs/SCALE.md -> "Drawing"): the counts a cull pass wrote.
    wgpuRenderPassEncoderDrawIndirect(pass, indirectBuffer, indirectOffset) {
      get(pass).drawIndirect(get(indirectBuffer), offset64(indirectOffset));
    },
    wgpuRenderPassEncoderDrawIndexedIndirect(pass, indirectBuffer, indirectOffset) {
      get(pass).drawIndexedIndirect(get(indirectBuffer), offset64(indirectOffset));
    },
    wgpuRenderPassEncoderSetScissorRect(pass, x, y, width, height) {
      get(pass).setScissorRect(x >>> 0, y >>> 0, width >>> 0, height >>> 0);
    },
    wgpuRenderPassEncoderSetViewport(pass, x, y, width, height, minDepth, maxDepth) {
      get(pass).setViewport(x, y, width, height, minDepth, maxDepth);
    },
    wgpuRenderPassEncoderSetBlendConstant(pass, color) {
      const W = layout.WGPUColor;
      get(pass).setBlendConstant({ r: f64(color + W.r), g: f64(color + W.g), b: f64(color + W.b), a: f64(color + W.a) });
    },
    wgpuRenderPassEncoderSetStencilReference(pass, reference) {
      get(pass).setStencilReference(reference >>> 0);
    },

    // compute pass
    wgpuComputePassEncoderAddRef: addRef,
    wgpuComputePassEncoderRelease: release,
    wgpuComputePassEncoderEnd(pass) {
      get(pass).end();
    },
    wgpuComputePassEncoderSetPipeline(pass, pipeline) {
      get(pass).setPipeline(get(pipeline));
    },
    wgpuComputePassEncoderSetBindGroup(pass, groupIndex, group, dynamicOffsetCount, dynamicOffsets) {
      const offsets = dynamicOffsetCount >>> 0 === 0 ? undefined : Array.from({ length: dynamicOffsetCount >>> 0 }, (_, index) => u32(dynamicOffsets + index * 4));
      get(pass).setBindGroup(groupIndex >>> 0, opt(group) ?? null, offsets);
    },
    wgpuComputePassEncoderDispatchWorkgroups(pass, x, y, z) {
      get(pass).dispatchWorkgroups(x >>> 0, y >>> 0, z >>> 0);
    },
    wgpuComputePassEncoderDispatchWorkgroupsIndirect(pass, indirectBuffer, indirectOffset) {
      get(pass).dispatchWorkgroupsIndirect(get(indirectBuffer), offset64(indirectOffset));
    },
  };

  /** A mapped range, copied into module memory (and back at Unmap when it may be written). */
  function mappedRange(buffer, offset, size, writable) {
    const target = get(buffer);
    const state = bufferState.get(target);
    const start = offset >>> 0;
    const length = size >>> 0 === WHOLE_MAP_SIZE ? target.size - start : size >>> 0;
    let arrayBuffer;
    try {
      arrayBuffer = target.getMappedRange(start, length);
    } catch (error) {
      log.error(`wgpuBufferGetMappedRange: ${error.message}`);
      return 0;
    }
    const address = alloc(length);
    u8s().set(new Uint8Array(arrayBuffer), address);
    state.ranges.push({ address, length, arrayBuffer, writable: writable && state.writable });
    return address;
  }

  const implemented = new Set(Object.keys(wgpu));

  return {
    /** The canvas `modelCanvasName` names; null until the module has asked for it. */
    modelCanvas: () => modelCanvas,
    /** The functions this bridge implements, by name. */
    implemented,
    /** Every uncaptured WebGPU error and WGSL compilation error seen so far. */
    errors,
    /** WGSL compilation warnings seen so far. */
    warnings,
    /** How many pipelines the module has asked for so far (`pipelinesReady` in zigame.js waits for them). */
    pipelinesAsked: () => pipelinesAsked,
    /** Imports the bridge stubbed for `module` because it does not implement them. */
    missing: [],
    /**
     * The `wgpu` import object for `module`: every "wgpu" import it names, the unimplemented
     * ones as functions that throw a sentence naming the function.
     */
    importsFor(module) {
      const imports = {};
      for (const entry of WebAssembly.Module.imports(module)) {
        if (entry.module !== "wgpu" || entry.kind !== "function") continue;
        if (implemented.has(entry.name)) {
          imports[entry.name] = wgpu[entry.name];
        } else {
          this.missing.push(entry.name);
          imports[entry.name] = () => {
            throw new Error(`${entry.name} is not implemented by the WebGPU bridge (web/zigame-webgpu.js)`);
          };
        }
      }
      return imports;
    },
    /** Every implemented function (the import object for any module). */
    imports: wgpu,
    /** Bind to an instantiated module: memory, table, heap exports, and the layout handshake. */
    attach(instance) {
      const exports = instance.exports;
      for (const name of ["memory", "__indirect_function_table", "zigame_wgpu_alloc", "zigame_wgpu_free", "zigame_wgpu_layout_hash"]) {
        if (!(name in exports)) {
          throw new Error(`the module does not export ${name}: link it with --export-table and -rdynamic against src/web/wgpu.zig (docs/WEB.md)`);
        }
      }
      const moduleHash = exports.zigame_wgpu_layout_hash() >>> 0;
      if (moduleHash !== layoutHash >>> 0) {
        throw new Error(`the module's wgpu layout (hash ${moduleHash.toString(16)}) is not the one web/wgpu-layout.js describes (${(layoutHash >>> 0).toString(16)}): rebuild the module and the page from the same tree (node tools/web/gen-wgpu.mjs)`);
      }
      memory = exports.memory;
      table = exports.__indirect_function_table;
      heapAlloc = exports.zigame_wgpu_alloc;
      heapFree = exports.zigame_wgpu_free;
      view = null;
    },
    /** The JS object behind a handle (tests read textures back through it). */
    lookup: get,
    /** Register a JS object and return its handle (tests hand the module objects). */
    handleFor: register,
    /** How many live handles of `kind` there are. */
    census,
  };
}

/** The layout hash this bridge was generated with. */
export { layoutHash };
