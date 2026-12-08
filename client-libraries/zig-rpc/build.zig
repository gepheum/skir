const std = @import("std");

fn configureNativeDeps(b: *std.Build, mod: *std.Build.Module) void {
    mod.link_libc = true;

    const candidate_prefixes = [_][]const u8{
        "/opt/homebrew/opt/openssl",
        "/opt/homebrew/opt/openssl@3",
        "/opt/homebrew/opt/openssl@4",
        "/usr/local/opt/openssl",
        "/usr/local/opt/openssl@3",
        "/usr/local/opt/openssl@4",
    };

    for (candidate_prefixes) |prefix| {
        const inc_dir = std.fmt.allocPrint(b.allocator, "{s}/include", .{prefix}) catch continue;
        const lib_dir = std.fmt.allocPrint(b.allocator, "{s}/lib", .{prefix}) catch continue;
        const ssl_hdr = std.fmt.allocPrint(b.allocator, "{s}/openssl/ssl.h", .{inc_dir}) catch continue;
        if (std.fs.cwd().access(ssl_hdr, .{})) |_| {
            mod.addIncludePath(.{ .cwd_relative = inc_dir });
            mod.addLibraryPath(.{ .cwd_relative = lib_dir });
            break;
        } else |_| {}
    }

    const zlib_prefixes = [_][]const u8{
        "/opt/homebrew/opt/zlib",
        "/usr/local/opt/zlib",
    };
    for (zlib_prefixes) |prefix| {
        const inc_dir = std.fmt.allocPrint(b.allocator, "{s}/include", .{prefix}) catch continue;
        const lib_dir = std.fmt.allocPrint(b.allocator, "{s}/lib", .{prefix}) catch continue;
        const z_hdr = std.fmt.allocPrint(b.allocator, "{s}/zlib.h", .{inc_dir}) catch continue;
        if (std.fs.cwd().access(z_hdr, .{})) |_| {
            mod.addIncludePath(.{ .cwd_relative = inc_dir });
            mod.addLibraryPath(.{ .cwd_relative = lib_dir });
            break;
        } else |_| {}
    }

    mod.linkSystemLibrary("ssl", .{});
    mod.linkSystemLibrary("crypto", .{});
    mod.linkSystemLibrary("z", .{});
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const skir_client_dep = b.dependency("skir_client", .{
        .target = target,
        .optimize = optimize,
    });
    const skir_client_mod = skir_client_dep.module("skir_client");

    const skir_rpc_mod = b.addModule("skir_rpc", .{
        .root_source_file = b.path("src/skir_rpc.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "skir_client", .module = skir_client_mod },
        },
    });
    configureNativeDeps(b, skir_rpc_mod);

    const lib_mod = b.createModule(.{
        .root_source_file = b.path("src/skir_rpc.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "skir_client", .module = skir_client_mod },
        },
    });
    configureNativeDeps(b, lib_mod);

    const lib = b.addLibrary(.{
        .name = "skir_rpc",
        .root_module = lib_mod,
        .linkage = .static,
    });
    b.installArtifact(lib);

    const test_mod = b.createModule(.{
        .root_source_file = b.path("src/skir_rpc.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "skir_client", .module = skir_client_mod },
        },
    });
    configureNativeDeps(b, test_mod);

    const unit_tests = b.addTest(.{
        .root_module = test_mod,
    });
    const run_unit_tests = b.addRunArtifact(unit_tests);
    const test_step = b.step("test", "Run SkirRPC unit and interop tests");
    test_step.dependOn(&run_unit_tests.step);
}
