/// Headless GPU device helper for integration tests.
///
/// Creates a wgpu device without a window/surface — works on any system
/// with a Vulkan-capable GPU (or lavapipe software renderer in CI).
///
/// ⚠ **A test wants `shared()`, not `init()`.** `init` builds a real
/// driver-level device, and a suite that opens enough of them crashes inside
/// the vendor DLL long before any engine code runs (docs/TESTING.md); `shared` wears these helpers over the one device the
/// binary already has. `gpu/shared_device_scan_tests.zig` is the scan that
/// keeps it that way.
const std = @import("std");
const wgpu = @import("wgpu");
const headless = @import("headless.zig");
const compute = @import("compute.zig");

/// A headless GPU device for testing (no window/surface required).
pub const GpuTestDevice = struct {
    instance: wgpu.WGPUInstance,
    adapter: wgpu.WGPUAdapter,
    device: wgpu.WGPUDevice,
    queue: wgpu.WGPUQueue,
    /// Whether `deinit` releases the four handles. False for `shared()`: the
    /// device belongs to the process, outlives every test, and is deliberately
    /// never released.
    owns_device: bool = true,

    /// Create a headless wgpu device. Returns error if no GPU adapter is available.
    pub fn init() !GpuTestDevice {
        // Create instance
        const instance_desc = wgpu.WGPUInstanceDescriptor{
            .nextInChain = null,
            .requiredFeatureCount = 0,
            .requiredFeatures = null,
            .requiredLimits = null,
        };
        const instance = wgpu.wgpuCreateInstance(&instance_desc) orelse
            return error.FailedToCreateInstance;

        // Request adapter — no surface (headless)
        var adapter: wgpu.WGPUAdapter = null;
        const adapter_opts = wgpu.WGPURequestAdapterOptions{
            .nextInChain = null,
            .compatibleSurface = null, // headless — no surface needed
            .powerPreference = wgpu.WGPUPowerPreference_LowPower,
            .backendType = wgpu.WGPUBackendType_Vulkan,
            .forceFallbackAdapter = @intFromBool(false),
        };

        _ = wgpu.wgpuInstanceRequestAdapter(instance, &adapter_opts, .{
            .nextInChain = null,
            .mode = wgpu.WGPUCallbackMode_AllowProcessEvents,
            .callback = &struct {
                fn cb(
                    _: wgpu.WGPURequestAdapterStatus,
                    received_adapter: wgpu.WGPUAdapter,
                    _: wgpu.WGPUStringView,
                    userdata1: ?*anyopaque,
                    _: ?*anyopaque,
                ) callconv(.c) void {
                    const ptr: *wgpu.WGPUAdapter = @ptrCast(@alignCast(userdata1));
                    ptr.* = received_adapter;
                }
            }.cb,
            .userdata1 = @ptrCast(&adapter),
            .userdata2 = null,
        });

        // Poll until callback fires
        var polls: u32 = 0;
        while (adapter == null and polls < 1000) : (polls += 1) {
            wgpu.wgpuInstanceProcessEvents(instance);
        }
        if (adapter == null) return error.NoGpuAdapter;

        // Request device
        var device_handle: wgpu.WGPUDevice = null;
        const device_desc = wgpu.WGPUDeviceDescriptor{
            .nextInChain = null,
            .label = wgpu.WGPUStringView{ .data = "test_device", .length = 11 },
            .requiredFeatureCount = 0,
            .requiredFeatures = null,
            .requiredLimits = null,
            .defaultQueue = .{
                .nextInChain = null,
                .label = wgpu.WGPUStringView{ .data = "test_queue", .length = 10 },
            },
            .deviceLostCallbackInfo = .{
                .nextInChain = null,
                .mode = wgpu.WGPUCallbackMode_AllowSpontaneous,
                .callback = null,
                .userdata1 = null,
                .userdata2 = null,
            },
            .uncapturedErrorCallbackInfo = .{
                .nextInChain = null,
                .callback = null,
                .userdata1 = null,
                .userdata2 = null,
            },
        };

        _ = wgpu.wgpuAdapterRequestDevice(adapter, &device_desc, .{
            .nextInChain = null,
            .mode = wgpu.WGPUCallbackMode_AllowProcessEvents,
            .callback = &struct {
                fn cb(
                    _: wgpu.WGPURequestDeviceStatus,
                    received_device: wgpu.WGPUDevice,
                    _: wgpu.WGPUStringView,
                    userdata1: ?*anyopaque,
                    _: ?*anyopaque,
                ) callconv(.c) void {
                    const ptr: *wgpu.WGPUDevice = @ptrCast(@alignCast(userdata1));
                    ptr.* = received_device;
                }
            }.cb,
            .userdata1 = @ptrCast(&device_handle),
            .userdata2 = null,
        });

        polls = 0;
        while (device_handle == null and polls < 1000) : (polls += 1) {
            wgpu.wgpuInstanceProcessEvents(instance);
        }
        if (device_handle == null) return error.FailedToGetDevice;

        const queue = wgpu.wgpuDeviceGetQueue(device_handle);

        return GpuTestDevice{
            .instance = instance,
            .adapter = adapter,
            .device = device_handle,
            .queue = queue,
        };
    }

    /// **The one device the test binary shares** (`gpu/headless.sharedDevice`),
    /// wearing this type's helpers — and `error.SkipZigTest` on a machine with
    /// no adapter, the courtesy every render test extends to a runner without
    /// one.
    ///
    /// Every `init` above is a real driver-level Vulkan/D3D device; a suite that
    /// opens dozens crashes inside `nvoglv64.dll` (from
    /// `wgpuAdapterRequestDevice`) and kills a DIFFERENT, innocent test each
    /// run. `deinit` on the result releases nothing: the shared device is the
    /// process's, and it outlives every test that draws on it.
    pub fn shared() !GpuTestDevice {
        const device = try headless.sharedDevice();
        return .{
            .instance = device.instance,
            .adapter = device.adapter,
            .device = device.device,
            .queue = device.queue,
            .owns_device = false,
        };
    }

    pub fn deinit(self: *GpuTestDevice) void {
        if (!self.owns_device) return;
        wgpu.wgpuQueueRelease(self.queue);
        wgpu.wgpuDeviceRelease(self.device);
        wgpu.wgpuAdapterRelease(self.adapter);
        wgpu.wgpuInstanceRelease(self.instance);
    }

    /// Create an offscreen render target texture (BGRA8UnormSrgb).
    pub fn createRenderTarget(self: *GpuTestDevice, width: u32, height: u32) wgpu.WGPUTexture {
        const desc = wgpu.WGPUTextureDescriptor{
            .nextInChain = null,
            .label = wgpu.WGPUStringView{ .data = "test_target", .length = 11 },
            .usage = wgpu.WGPUTextureUsage_RenderAttachment | wgpu.WGPUTextureUsage_CopySrc,
            .dimension = wgpu.WGPUTextureDimension_2D,
            .size = .{ .width = width, .height = height, .depthOrArrayLayers = 1 },
            .format = wgpu.WGPUTextureFormat_BGRA8UnormSrgb,
            .mipLevelCount = 1,
            .sampleCount = 1,
            .viewFormatCount = 0,
            .viewFormats = null,
        };
        return wgpu.wgpuDeviceCreateTexture(self.device, &desc);
    }

    /// Create a command encoder.
    pub fn createEncoder(self: *GpuTestDevice) wgpu.WGPUCommandEncoder {
        const desc = wgpu.WGPUCommandEncoderDescriptor{
            .nextInChain = null,
            .label = wgpu.WGPUStringView{ .data = "test", .length = 4 },
        };
        return wgpu.wgpuDeviceCreateCommandEncoder(self.device, &desc);
    }

    /// Submit a command encoder.
    pub fn submit(self: *GpuTestDevice, encoder: wgpu.WGPUCommandEncoder) void {
        const desc = wgpu.WGPUCommandBufferDescriptor{
            .nextInChain = null,
            .label = wgpu.WGPUStringView{ .data = "test_cmd", .length = 8 },
        };
        const cmd_buf = wgpu.wgpuCommandEncoderFinish(encoder, &desc);
        wgpu.wgpuQueueSubmit(self.queue, 1, &cmd_buf);
    }
};

/// **Every wgpu validation error raised between `push` and `pop`, counted** —
/// the bracket that turns an aborted process into a red test.
///
/// It lives in `gpu/compute.zig` because production needs it too (a user's SDF
/// shader is a string that can be wrong, and wgpu's default handler ABORTS on
/// an uncaptured error); this is the door the tests already reach for.
pub const ErrorScope = compute.ErrorScope;
