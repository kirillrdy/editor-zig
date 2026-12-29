const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const exe = b.addExecutable(.{
        .name = "editor",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    if (target.result.os.tag == .macos) {
        const mod = exe.root_module;
        if (b.graph.environ_map.get("SDKROOT")) |sdk| {
            mod.addSystemFrameworkPath(.{ .cwd_relative = b.fmt("{s}/System/Library/Frameworks", .{sdk}) });
            mod.addLibraryPath(.{ .cwd_relative = b.fmt("{s}/usr/lib", .{sdk}) });
        }
        mod.link_libc = true;
        mod.linkSystemLibrary("objc", .{});
        for ([_][]const u8{ "AppKit", "Carbon", "CoreFoundation", "CoreGraphics", "IOSurface", "QuartzCore" }) |name| mod.linkFramework(name, .{});
    }
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    b.step("run", "Run the editor").dependOn(&run_cmd.step);

    const check = b.addExecutable(.{ .name = "editor", .root_module = exe.root_module });
    b.step("check", "Look for compile errors only").dependOn(&check.step);

    const tests = b.addTest(.{ .root_module = exe.root_module });
    b.step("test", "Run tests").dependOn(&b.addRunArtifact(tests).step);
}
