const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const skir_client_dep = b.dependency("skir_client", .{
        .target = target,
        .optimize = optimize,
    });
    const skir_client_mod = skir_client_dep.module("skir_client");

    const skir_rpc_dep = b.dependency("skir_rpc", .{
        .target = target,
        .optimize = optimize,
    });
    const skir_rpc_mod = skir_rpc_dep.module("skir_rpc");

    const httpz_dep = b.dependency("httpz", .{
        .target = target,
        .optimize = optimize,
    });
    const httpz_mod = httpz_dep.module("httpz");

    const snippets_root_module = b.createModule(.{
        .root_source_file = b.path("src/snippets.zig"),
        .target = target,
        .optimize = optimize,
    });
    snippets_root_module.addImport("skir_client", skir_client_mod);

    const snippets_exe = b.addExecutable(.{
        .name = "snippets",
        .root_module = snippets_root_module,
    });

    const start_service_root_module = b.createModule(.{
        .root_source_file = b.path("src/start_service.zig"),
        .target = target,
        .optimize = optimize,
    });
    start_service_root_module.addImport("skir_client", skir_client_mod);
    start_service_root_module.addImport("httpz", httpz_mod);

    const start_service_exe = b.addExecutable(.{
        .name = "start-service",
        .root_module = start_service_root_module,
    });

    const standalone_server_root_module = b.createModule(.{
        .root_source_file = b.path("src/standalone_server.zig"),
        .target = target,
        .optimize = optimize,
    });
    standalone_server_root_module.addImport("skir_client", skir_client_mod);
    standalone_server_root_module.addImport("skir_rpc", skir_rpc_mod);

    const standalone_server_exe = b.addExecutable(.{
        .name = "standalone-server",
        .root_module = standalone_server_root_module,
    });

    const simple_client_root_module = b.createModule(.{
        .root_source_file = b.path("src/simple_client.zig"),
        .target = target,
        .optimize = optimize,
    });
    simple_client_root_module.addImport("skir_client", skir_client_mod);

    const simple_client_exe = b.addExecutable(.{
        .name = "simple-client",
        .root_module = simple_client_root_module,
    });

    const streaming_client_root_module = b.createModule(.{
        .root_source_file = b.path("src/streaming_client.zig"),
        .target = target,
        .optimize = optimize,
    });
    streaming_client_root_module.addImport("skir_client", skir_client_mod);
    streaming_client_root_module.addImport("skir_rpc", skir_rpc_mod);

    const streaming_client_exe = b.addExecutable(.{
        .name = "streaming-client",
        .root_module = streaming_client_root_module,
    });

    b.installArtifact(snippets_exe);
    b.installArtifact(start_service_exe);
    b.installArtifact(standalone_server_exe);
    b.installArtifact(simple_client_exe);
    b.installArtifact(streaming_client_exe);

    const run_snippets_cmd = b.addRunArtifact(snippets_exe);
    run_snippets_cmd.step.dependOn(b.getInstallStep());

    if (b.args) |args| {
        run_snippets_cmd.addArgs(args);
    }

    const run_step = b.step("run", "Run the snippets example");
    run_step.dependOn(&run_snippets_cmd.step);

    const run_start_service = b.addRunArtifact(start_service_exe);
    run_start_service.step.dependOn(b.getInstallStep());
    const run_start_service_step = b.step("run-start-service", "Run the embedded HTTP/1.1 SkirRPC service example");
    run_start_service_step.dependOn(&run_start_service.step);

    const run_standalone_server = b.addRunArtifact(standalone_server_exe);
    run_standalone_server.step.dependOn(b.getInstallStep());
    const run_standalone_server_step = b.step("run-standalone-server", "Run the standalone HTTP/2 RpcServer example");
    run_standalone_server_step.dependOn(&run_standalone_server.step);

    const run_simple_client = b.addRunArtifact(simple_client_exe);
    run_simple_client.step.dependOn(b.getInstallStep());
    const run_simple_client_step = b.step("run-simple-client", "Run the HTTP/1.1 SimpleRpcClient example");
    run_simple_client_step.dependOn(&run_simple_client.step);

    const run_streaming_client = b.addRunArtifact(streaming_client_exe);
    run_streaming_client.step.dependOn(b.getInstallStep());
    const run_streaming_client_step = b.step("run-streaming-client", "Run the HTTP/2 StreamingRpcClient example");
    run_streaming_client_step.dependOn(&run_streaming_client.step);

    const snippets_tests_root_module = b.createModule(.{
        .root_source_file = b.path("src/snippets.zig"),
        .target = target,
        .optimize = optimize,
    });
    snippets_tests_root_module.addImport("skir_client", skir_client_mod);
    const snippets_tests = b.addTest(.{ .root_module = snippets_tests_root_module });
    const run_snippets_tests = b.addRunArtifact(snippets_tests);

    const rpc_tests_root_module = b.createModule(.{
        .root_source_file = b.path("src/rpc_test.zig"),
        .target = target,
        .optimize = optimize,
    });
    rpc_tests_root_module.addImport("skir_client", skir_client_mod);
    rpc_tests_root_module.addImport("skir_rpc", skir_rpc_mod);
    const rpc_tests = b.addTest(.{ .root_module = rpc_tests_root_module });
    const run_rpc_tests = b.addRunArtifact(rpc_tests);

    const test_step = b.step("test", "Run unit and end-to-end RPC tests");
    test_step.dependOn(&run_snippets_tests.step);
    test_step.dependOn(&run_rpc_tests.step);
}
