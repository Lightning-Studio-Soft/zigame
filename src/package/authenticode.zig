//! **Whose Authenticode signature a Windows executable carries** — what the
//! Connect itch.io install asks of every executable in butler's archive before
//! it keeps any of it (docs/PACKAGING.md → "Connect itch.io").
//!
//! One question, answered by Windows itself: `WinVerifyTrust` with the generic
//! Authenticode policy (`WINTRUST_ACTION_GENERIC_VERIFY_V2`) checks that the
//! file's embedded signature is intact (the file hash matches) and chains to a
//! root this machine trusts; then the signer's certificate is read out of the
//! same verification state (`WTHelperProvDataFromStateData` → the first signer
//! → its leaf certificate) and its subject's common name and organisation are
//! returned, so the caller decides WHOSE signature is acceptable.
//!
//! No network: revocation is not checked (`WTD_REVOKE_NONE`) and URL retrieval
//! is cache-only, so a verification is the same offline as online and takes
//! milliseconds. A signature made with a timestamp stays valid after its
//! certificate expires (Authenticode's own rule).
//!
//! A catalog-signed file (most of `C:\Windows\System32`) has no EMBEDDED
//! signature and answers `unsigned` here: butler's files are signed in the
//! file itself (`Get-AuthenticodeSignature` says `SignatureType Authenticode`
//! for all three), which is what this reads.
//!
//! Windows only; elsewhere `verify` answers `error.NotSupported` and the
//! install checks a pinned SHA-256 instead (`butler_install.zig`).
const std = @import("std");
const builtin = @import("builtin");

const Allocator = std.mem.Allocator;

/// A signer, as the certificate's subject names it.
pub const Signer = struct {
    common_name_buffer: [max_name_bytes]u8 = undefined,
    common_name_len: usize = 0,
    organization_buffer: [max_name_bytes]u8 = undefined,
    organization_len: usize = 0,

    /// The subject's CN (`itch corp.`).
    pub fn commonName(self: *const Signer) []const u8 {
        return self.common_name_buffer[0..self.common_name_len];
    }

    /// The subject's O (`itch corp.`); "" when the certificate names none.
    pub fn organization(self: *const Signer) []const u8 {
        return self.organization_buffer[0..self.organization_len];
    }

    /// A signer with these names (tests, and the fake verifiers they hand in).
    pub fn named(common_name: []const u8, organization_name: []const u8) Signer {
        var signer = Signer{};
        signer.common_name_len = @min(common_name.len, max_name_bytes);
        @memcpy(signer.common_name_buffer[0..signer.common_name_len], common_name[0..signer.common_name_len]);
        signer.organization_len = @min(organization_name.len, max_name_bytes);
        @memcpy(signer.organization_buffer[0..signer.organization_len], organization_name[0..signer.organization_len]);
        return signer;
    }
};

/// Longest name kept from a certificate subject.
pub const max_name_bytes = 128;

/// What Windows says about one file.
pub const Verdict = union(enum) {
    /// An intact signature chaining to a trusted root, by this signer.
    trusted: Signer,
    /// No embedded signature (or not a file Authenticode can sign at all: a
    /// script, a text file).
    unsigned,
    /// A signature Windows does not trust: `WinVerifyTrust`'s HRESULT
    /// (`TRUST_E_BAD_DIGEST` for a file changed after signing,
    /// `CERT_E_UNTRUSTEDROOT` for a self-made certificate, …).
    untrusted: u32,
};

/// `WinVerifyTrust`'s answer for an unsigned file.
pub const trust_e_nosignature: u32 = 0x800B0100;
/// …for a file whose form Authenticode cannot sign (a script, text).
pub const trust_e_subject_form_unknown: u32 = 0x800B0003;
/// …when no trust provider handles this kind of file.
pub const trust_e_provider_unknown: u32 = 0x800B0001;
/// …for a file changed after it was signed.
pub const trust_e_bad_digest: u32 = 0x80096010;
/// …for a chain that ends at a root this machine does not trust.
pub const cert_e_untrustedroot: u32 = 0x800B0109;

/// The words for an untrusted verdict's code.
pub fn describe(code: u32) []const u8 {
    return switch (code) {
        trust_e_bad_digest => "the file was changed after it was signed",
        cert_e_untrustedroot => "the signature chains to a certificate this machine does not trust",
        0x800B0101 => "the signing certificate has expired and the signature has no timestamp",
        0x800B0111 => "the signing certificate is explicitly distrusted on this machine",
        0x800B0110 => "the signing certificate is not valid for code signing",
        0x8009310B => "the signature is malformed",
        else => "Windows does not trust the signature",
    };
}

pub const Error = error{
    OutOfMemory,
    /// Not Windows: there is no Authenticode here.
    NotSupported,
    /// The path is not valid UTF-8/WTF-8.
    BadPath,
};

/// Verify `path`'s embedded Authenticode signature (see the file comment).
pub fn verify(allocator: Allocator, path: []const u8) Error!Verdict {
    if (builtin.os.tag != .windows) return error.NotSupported;
    return win.verify(allocator, path);
}

const win = if (builtin.os.tag == .windows) struct {
    const windows = std.os.windows;
    const DWORD = windows.DWORD;
    const GUID = windows.GUID;

    const WINTRUST_FILE_INFO = extern struct {
        cbStruct: DWORD,
        pcwszFilePath: [*:0]const u16,
        hFile: ?windows.HANDLE,
        pgKnownSubject: ?*const GUID,
    };

    const WINTRUST_DATA = extern struct {
        cbStruct: DWORD,
        pPolicyCallbackData: ?*anyopaque,
        pSIPClientData: ?*anyopaque,
        dwUIChoice: DWORD,
        fdwRevocationChecks: DWORD,
        dwUnionChoice: DWORD,
        pFile: ?*WINTRUST_FILE_INFO,
        dwStateAction: DWORD,
        hWVTStateData: ?windows.HANDLE,
        pwszURLReference: ?[*:0]u16,
        dwProvFlags: DWORD,
        dwUIContext: DWORD,
        pSignatureSettings: ?*anyopaque,
    };

    /// The two leading fields of `CRYPT_PROVIDER_CERT`: all this reads.
    const CRYPT_PROVIDER_CERT = extern struct {
        cbStruct: DWORD,
        pCert: ?*const anyopaque,
    };

    const WTD_UI_NONE: DWORD = 2;
    const WTD_REVOKE_NONE: DWORD = 0;
    const WTD_CHOICE_FILE: DWORD = 1;
    const WTD_STATEACTION_VERIFY: DWORD = 1;
    const WTD_STATEACTION_CLOSE: DWORD = 2;
    const WTD_REVOCATION_CHECK_NONE: DWORD = 0x10;
    const WTD_CACHE_ONLY_URL_RETRIEVAL: DWORD = 0x1000;
    const CERT_NAME_ATTR_TYPE: DWORD = 3;
    const oid_common_name: [*:0]const u8 = "2.5.4.3";
    const oid_organization: [*:0]const u8 = "2.5.4.10";

    /// `WINTRUST_ACTION_GENERIC_VERIFY_V2`: the Authenticode policy.
    const generic_verify_v2 = GUID{
        .Data1 = 0x00aac56b,
        .Data2 = 0xcd44,
        .Data3 = 0x11d0,
        .Data4 = .{ 0x8c, 0xc2, 0x00, 0xc0, 0x4f, 0xc2, 0x95, 0xee },
    };

    extern "wintrust" fn WinVerifyTrust(hwnd: ?windows.HANDLE, action: *const GUID, data: *anyopaque) callconv(.winapi) windows.LONG;
    extern "wintrust" fn WTHelperProvDataFromStateData(state: windows.HANDLE) callconv(.winapi) ?*anyopaque;
    extern "wintrust" fn WTHelperGetProvSignerFromChain(provider_data: *anyopaque, signer_index: DWORD, counter_signer: windows.BOOL, counter_signer_index: DWORD) callconv(.winapi) ?*anyopaque;
    extern "wintrust" fn WTHelperGetProvCertFromChain(signer: *anyopaque, certificate_index: DWORD) callconv(.winapi) ?*CRYPT_PROVIDER_CERT;
    extern "crypt32" fn CertGetNameStringW(certificate: *const anyopaque, name_type: DWORD, flags: DWORD, type_parameter: ?*const anyopaque, name: ?[*]u16, name_capacity: DWORD) callconv(.winapi) DWORD;

    fn verify(allocator: Allocator, path: []const u8) Error!Verdict {
        const wide = std.unicode.wtf8ToWtf16LeAllocZ(allocator, path) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidWtf8 => return error.BadPath,
        };
        defer allocator.free(wide);
        var file_info = WINTRUST_FILE_INFO{
            .cbStruct = @sizeOf(WINTRUST_FILE_INFO),
            .pcwszFilePath = wide.ptr,
            .hFile = null,
            .pgKnownSubject = null,
        };
        var data = WINTRUST_DATA{
            .cbStruct = @sizeOf(WINTRUST_DATA),
            .pPolicyCallbackData = null,
            .pSIPClientData = null,
            .dwUIChoice = WTD_UI_NONE,
            .fdwRevocationChecks = WTD_REVOKE_NONE,
            .dwUnionChoice = WTD_CHOICE_FILE,
            .pFile = &file_info,
            .dwStateAction = WTD_STATEACTION_VERIFY,
            .hWVTStateData = null,
            .pwszURLReference = null,
            .dwProvFlags = WTD_REVOCATION_CHECK_NONE | WTD_CACHE_ONLY_URL_RETRIEVAL,
            .dwUIContext = 0,
            .pSignatureSettings = null,
        };
        const status: u32 = @bitCast(WinVerifyTrust(null, &generic_verify_v2, &data));
        // The verification state is released whatever the answer was.
        defer {
            data.dwStateAction = WTD_STATEACTION_CLOSE;
            _ = WinVerifyTrust(null, &generic_verify_v2, &data);
        }
        switch (status) {
            0 => {},
            trust_e_nosignature, trust_e_subject_form_unknown, trust_e_provider_unknown => return .unsigned,
            else => return .{ .untrusted = status },
        }
        var signer = Signer{};
        const state = data.hWVTStateData orelse return .{ .trusted = signer };
        const provider = WTHelperProvDataFromStateData(state) orelse return .{ .trusted = signer };
        const first = WTHelperGetProvSignerFromChain(provider, 0, .FALSE, 0) orelse return .{ .trusted = signer };
        const leaf = WTHelperGetProvCertFromChain(first, 0) orelse return .{ .trusted = signer };
        const certificate = leaf.pCert orelse return .{ .trusted = signer };
        signer.common_name_len = attribute(certificate, oid_common_name, &signer.common_name_buffer);
        signer.organization_len = attribute(certificate, oid_organization, &signer.organization_buffer);
        return .{ .trusted = signer };
    }

    /// One subject attribute as UTF-8 into `out`; its length (0 when absent).
    fn attribute(certificate: *const anyopaque, oid: [*:0]const u8, out: []u8) usize {
        var wide: [max_name_bytes]u16 = undefined;
        const written = CertGetNameStringW(certificate, CERT_NAME_ATTR_TYPE, 0, oid, &wide, wide.len);
        // The count includes the terminating zero; 1 is an empty name.
        if (written <= 1) return 0;
        const units = wide[0 .. @min(written, wide.len) - 1];
        // Up to three UTF-8 bytes per UTF-16 unit; `out` keeps what fits.
        var utf8: [max_name_bytes * 3]u8 = undefined;
        const length = std.unicode.utf16LeToUtf8(&utf8, units) catch return 0;
        const kept = @min(length, out.len);
        @memcpy(out[0..kept], utf8[0..kept]);
        return kept;
    }
} else struct {};

test {
    _ = @import("authenticode_tests.zig");
}
