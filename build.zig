const std = @import("std");
const manifest = @import("build.zig.zon");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const build_options = b.addOptions();
    build_options.addOption([]const u8, "version", manifest.version);

    const root_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    root_module.addOptions("build_options", build_options);
    const vaxis = b.dependency("vaxis", .{ .target = target, .optimize = optimize });
    root_module.addImport("vaxis", vaxis.module("vaxis"));

    const exe = b.addExecutable(.{ .name = "woofx3", .root_module = root_module });
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    b.step("run", "Run the command-line tool").dependOn(&run.step);

    const tests = b.addTest(.{ .root_module = root_module });
    b.step("test", "Run the unit tests").dependOn(&b.addRunArtifact(tests).step);

    const integration = b.addSystemCommand(&.{"bash"});
    integration.addFileArg(b.path("test/integration.sh"));
    integration.addArtifactArg(exe);
    // The script talks to a live server, so a cached pass proves nothing.
    integration.has_side_effects = true;
    b.step("integration", "Run the built tool against the fake engine").dependOn(&integration.step);
}
