const std = @import("std");
const builtin = @import("builtin");

/// Roc target definitions matching src/cli/target.zig
const RocTarget = enum {
    // x64 (x86_64) targets
    x64mac,
    x64mingw,
    x64musl,
    x64v1musl,

    // arm64 (aarch64) targets
    arm64mac,
    arm64musl,
    arm64v1musl,

    fn toZigTarget(self: RocTarget) std.Target.Query {
        return switch (self) {
            .x64mac => .{ .cpu_arch = .x86_64, .os_tag = .macos },
            .x64mingw => .{ .cpu_arch = .x86_64, .os_tag = .windows, .abi = .gnu },
            .x64musl => .{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .musl },
            .x64v1musl => .{
                .cpu_arch = .x86_64,
                .cpu_model = .{ .explicit = &std.Target.x86.cpu.x86_64 },
                .os_tag = .linux,
                .abi = .musl,
            },
            .arm64mac => .{ .cpu_arch = .aarch64, .os_tag = .macos },
            .arm64musl => .{ .cpu_arch = .aarch64, .os_tag = .linux, .abi = .musl },
            .arm64v1musl => .{
                .cpu_arch = .aarch64,
                .cpu_model = .{ .explicit = &std.Target.aarch64.cpu.generic },
                .os_tag = .linux,
                .abi = .musl,
            },
        };
    }

    fn targetDir(self: RocTarget) []const u8 {
        return switch (self) {
            .x64mac => "x64mac",
            .x64mingw => "x64mingw",
            .x64musl => "x64musl",
            .x64v1musl => "x64v1musl",
            .arm64mac => "arm64mac",
            .arm64musl => "arm64musl",
            .arm64v1musl => "arm64v1musl",
        };
    }

    fn libFilename(self: RocTarget) []const u8 {
        return switch (self) {
            .x64mingw => "host.lib",
            else => "libhost.a",
        };
    }

    fn baselineMuslTarget(self: RocTarget) ?RocTarget {
        return switch (self) {
            .x64musl => .x64v1musl,
            .arm64musl => .arm64v1musl,
            else => null,
        };
    }
};

/// All cross-compilation targets for `zig build`
/// Windows is x64mingw: bifrost_host compiles SQLite's C source, which needs libc
/// headers Zig ships for the gnu ABI and not for msvc (docs/DECISIONS.md).
const all_targets = [_]RocTarget{
    .x64mac,
    .x64musl,
    .x64v1musl,
    .arm64mac,
    .arm64musl,
    .arm64v1musl,
    .x64mingw,
};

pub fn build(b: *std.Build) void {
    const optimize = b.standardOptimizeOption(.{});
    const ledger = b.option(std.Build.LazyPath, "ledger", "Elm invoicing site.zig with prebuilt assets");

    // The linker-input tool runs on the build host, so `zig build` needs no Python.
    const link_inputs = b.addExecutable(.{
        .name = "link_inputs",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/link_inputs.zig"),
            .target = b.graph.host,
            .optimize = .ReleaseSafe,
        }),
    });
    const runtime_stage = linkInputsRun(b, link_inputs, "stage");

    const fetch_step = b.step("fetch-link-inputs", "Download and verify the locked linker inputs");
    fetch_step.dependOn(&linkInputsRun(b, link_inputs, "fetch").step);
    const check_step = b.step("check-link-inputs", "Verify the cached linker inputs match the lock");
    check_step.dependOn(&linkInputsRun(b, link_inputs, "check").step);

    // Default step: build for all targets
    const all_step = b.getInstallStep();

    // Create copy step for all targets
    const copy_all = b.addUpdateSourceFiles();
    all_step.dependOn(&copy_all.step);
    copy_all.step.dependOn(&runtime_stage.step);

    const mingw = b.addExecutable(.{
        .name = "mingw_inputs",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/mingw_inputs.zig"),
            .target = b.graph.host,
            .optimize = .ReleaseSafe,
        }),
    });
    const stage_mingw = b.addRunArtifact(mingw);
    stage_mingw.setCwd(b.path(".."));
    stage_mingw.addArgs(&.{ b.graph.zig_exe, ".zig-cache/mingw", "platform/targets/x64mingw" });
    stage_mingw.has_side_effects = true;
    all_step.dependOn(&stage_mingw.step);

    // Build for each Roc target
    for (all_targets) |roc_target| {
        const target = b.resolveTargetQuery(roc_target.toZigTarget());
        const host_lib = buildHostLib(b, target, optimize, null);

        // Copy to platform/targets/{target}/libhost.a (or host.lib for Windows)
        const blank = b.addRunArtifact(mingw);
        blank.addArg("blank");
        blank.addFileArg(host_lib.getEmittedBin());
        copy_all.addCopyFileToSource(
            blank.addOutputFileArg(roc_target.libFilename()),
            b.pathJoin(&.{ "..", "platform", "targets", roc_target.targetDir(), roc_target.libFilename() }),
        );
    }

    // Native step: build only for the current platform
    const native_step = b.step("native", "Build host library for native platform only");

    const native_target = b.standardTargetOptions(.{});

    // Detect native RocTarget and copy to proper targets folder
    const native_roc_target = detectNativeRocTarget(native_target.result) orelse {
        std.debug.print("Unsupported native platform\n", .{});
        return;
    };

    const native_lib = buildHostLib(b, b.resolveTargetQuery(native_roc_target.toZigTarget()), optimize, ledger);
    b.installArtifact(native_lib);

    const copy_native = b.addUpdateSourceFiles();
    copy_native.addCopyFileToSource(
        native_lib.getEmittedBin(),
        b.pathJoin(&.{ "..", "platform", "targets", native_roc_target.targetDir(), native_roc_target.libFilename() }),
    );
    // Every target links against its staged linker inputs, not only musl.
    copy_native.step.dependOn(&runtime_stage.step);

    if (native_roc_target == .x64mingw) native_step.dependOn(&stage_mingw.step);

    if (native_roc_target.baselineMuslTarget()) |baseline_roc_target| {
        const baseline_lib = buildHostLib(b, b.resolveTargetQuery(baseline_roc_target.toZigTarget()), optimize, ledger);
        copy_native.addCopyFileToSource(
            baseline_lib.getEmittedBin(),
            b.pathJoin(&.{ "..", "platform", "targets", baseline_roc_target.targetDir(), baseline_roc_target.libFilename() }),
        );
        native_step.dependOn(&baseline_lib.step);
    }
    native_step.dependOn(&copy_native.step);
    native_step.dependOn(&native_lib.step);

    // Host unit tests. Roc `expect` tests and the examples run from the justfile.
    const test_step = b.step("test", "Run host unit tests");
    const host_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/host.zig"),
            .target = native_target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "bifrost_host", .module = b.dependency("bifrost", .{ .target = native_target, .optimize = optimize }).module("bifrost_host") },
                .{ .name = "norn", .module = b.dependency("norn", .{ .target = native_target, .optimize = optimize }).module("norn") },
            },
        }),
    });
    host_tests.root_module.addOptions("ledger", b.addOptions());
    test_step.dependOn(&b.addRunArtifact(host_tests).step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = mingw.root_module })).step);
}

/// Run the linker-input tool from the repository root (the parent of host/): it reads
/// link-inputs.lock.json there and stages into platform/targets.
fn linkInputsRun(b: *std.Build, tool: *std.Build.Step.Compile, command: []const u8) *std.Build.Step.Run {
    const run = b.addRunArtifact(tool);
    run.setCwd(b.path(".."));
    run.addArg(command);
    run.has_side_effects = true;
    return run;
}

/// Detect which RocTarget matches the native platform
fn detectNativeRocTarget(target: std.Target) ?RocTarget {
    return switch (target.os.tag) {
        .macos => switch (target.cpu.arch) {
            .x86_64 => .x64mac,
            .aarch64 => .arm64mac,
            else => null,
        },
        .linux => switch (target.cpu.arch) {
            .x86_64 => .x64musl,
            .aarch64 => .arm64musl,
            else => null,
        },
        .windows => switch (target.cpu.arch) {
            .x86_64 => .x64mingw,
            .aarch64 => null,
            else => null,
        },
        else => null,
    };
}

fn buildHostLib(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    ledger: ?std.Build.LazyPath,
) *std.Build.Step.Compile {
    const bifrost_host = b.dependency("bifrost", .{ .target = target, .optimize = optimize }).module("bifrost_host");
    const host_lib = b.addLibrary(.{
        .name = "host",
        .linkage = .static,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/host.zig"),
            .target = target,
            .optimize = optimize,
            .strip = optimize != .debug,
            .pic = true,
            .imports = &.{
                .{ .name = "bifrost_host", .module = bifrost_host },
                .{ .name = "norn", .module = b.dependency("norn", .{ .target = target, .optimize = optimize }).module("norn") },
            },
        }),
    });
    if (ledger) |site| {
        host_lib.root_module.addAnonymousImport("ledger", .{ .root_source_file = site });
    } else {
        host_lib.root_module.addOptions("ledger", b.addOptions());
    }
    // Linux gets compiler-rt from the verified runtime; other targets embed it.
    host_lib.bundle_compiler_rt = target.result.os.tag != .linux;

    return host_lib;
}
