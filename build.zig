const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Add sanitizer option
    const sanitize = b.option(
        []const u8,
        "sanitize",
        "Enable sanitizer: address, leak, or thread",
    );

    // Add SQLite dependency (compiled from official amalgamation + zig-sqlite wrapper)
    const sqlite_amalgamation_dep = b.dependency("sqlite_amalgamation", .{});
    const sqlite_lib = buildSqliteLib(b, sqlite_amalgamation_dep, target, optimize);
    const sqlite_dep = b.dependency("sqlite", .{
        .target = target,
        .optimize = optimize,
    });
    const sqlite_module = sqlite_dep.module("sqliteext");
    sqlite_module.addIncludePath(sqlite_amalgamation_dep.path("."));
    sqlite_module.linkLibrary(sqlite_lib);

    // Use zig-msgpack dependency
    const msgpack_dep = b.dependency("zig_msgpack", .{
        .target = target,
        .optimize = optimize,
    });
    const msgpack_module = msgpack_dep.module("msgpack");

    // Create the main executable
    const exe = b.addExecutable(.{
        .name = "zyncbase",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    exe.root_module.addImport("sqlite", sqlite_module);
    exe.root_module.addImport("msgpack", msgpack_module);
    if (sanitize) |san| {
        if (std.mem.eql(u8, san, "thread")) {
            exe.root_module.sanitize_thread = true;
        }
    }
    exe.stack_size = 8 * 1024 * 1024;
    if (optimize == .ReleaseFast) {
        exe.root_module.strip = true;
    }
    linkUWS(b, exe, sanitize, sqlite_amalgamation_dep, sqlite_lib);
    b.installArtifact(exe);

    // Setup Test Targets
    const test_step = b.step("test", "Run all tests");
    const test_filter = b.option([]const u8, "test-filter", "Filter tests by name");

    // 1. All Tests (Unified)
    const all_tests = setupTest(b, target, optimize, sqlite_amalgamation_dep, sqlite_lib, sqlite_module, msgpack_module, "src/test_all.zig", sanitize, test_filter, false);
    const run_all_tests = b.addRunArtifact(all_tests);
    test_step.dependOn(&run_all_tests.step);

    const test_slowest_step = b.step("test-slowest", "Run all tests and report the slowest ones");
    const slow_tests = setupTest(b, target, optimize, sqlite_amalgamation_dep, sqlite_lib, sqlite_module, msgpack_module, "src/test_all.zig", sanitize, test_filter, true);
    const run_slow_tests = b.addRunArtifact(slow_tests);
    test_slowest_step.dependOn(&run_slow_tests.step);

    // 2. Check Step (for ZLS)
    const check_step = b.step("check", "Check if the code compiles");

    const exe_check = b.addExecutable(.{
        .name = "zyncbase-check",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    exe_check.root_module.addImport("sqlite", sqlite_module);
    exe_check.root_module.addImport("msgpack", msgpack_module);
    linkUWS(b, exe_check, sanitize, sqlite_amalgamation_dep, sqlite_lib);
    check_step.dependOn(&exe_check.step);

    const test_check = setupTest(b, target, optimize, sqlite_amalgamation_dep, sqlite_lib, sqlite_module, msgpack_module, "src/test_all.zig", sanitize, test_filter, false);
    check_step.dependOn(&test_check.step);
}

fn setupTest(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    sqlite_amalgamation_dep: *std.Build.Dependency,
    sqlite_lib: *std.Build.Step.Compile,
    sqlite_module: *std.Build.Module,
    msgpack_module: *std.Build.Module,
    root_file: []const u8,
    sanitize: ?[]const u8,
    test_filter: ?[]const u8,
    use_timed_runner: bool,
) *std.Build.Step.Compile {
    const t = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path(root_file),
            .target = target,
            .optimize = optimize,
        }),
        .test_runner = if (use_timed_runner)
            .{ .path = b.path("src/timed_test_runner.zig"), .mode = .simple }
        else
            null,
        .filters = if (test_filter) |filter|
            b.allocator.dupe([]const u8, &.{filter}) catch |err| @panic(b.fmt("Failed to dupe test filter: {s}", .{@errorName(err)}))
        else
            &.{},
    });

    t.root_module.addImport("sqlite", sqlite_module);
    t.root_module.addImport("msgpack", msgpack_module);
    if (sanitize) |san| {
        if (std.mem.eql(u8, san, "thread")) {
            t.root_module.sanitize_thread = true;
        }
    }
    t.stack_size = 8 * 1024 * 1024;
    linkUWS(b, t, sanitize, sqlite_amalgamation_dep, sqlite_lib);
    return t;
}

fn buildSqliteLib(
    b: *std.Build,
    sqlite_amalgamation_dep: *std.Build.Dependency,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) *std.Build.Step.Compile {
    const mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    mod.addIncludePath(sqlite_amalgamation_dep.path("."));
    mod.addCSourceFile(.{
        .file = sqlite_amalgamation_dep.path("sqlite3.c"),
        .flags = &.{
            "-std=c99",
            "-DSQLITE_DEFAULT_MEMSTATUS=0",
            "-fno-sanitize=undefined",
        },
    });
    return b.addLibrary(.{
        .name = "sqlite3",
        .linkage = .static,
        .root_module = mod,
    });
}

fn linkUWS(
    b: *std.Build,
    step: *std.Build.Step.Compile,
    sanitize: ?[]const u8,
    sqlite_amalgamation_dep: *std.Build.Dependency,
    sqlite_lib: *std.Build.Step.Compile,
) void {
    const target = step.root_module.resolved_target.?.result;
    step.root_module.link_libcpp = true;
    step.root_module.linkSystemLibrary("pthread", .{});

    step.root_module.linkLibrary(sqlite_lib);

    const is_linux = step.root_module.resolved_target.?.result.os.tag == .linux;

    step.root_module.addIncludePath(b.path("vendor/uwebsockets"));
    step.root_module.addIncludePath(b.path("vendor/usockets"));
    step.root_module.addIncludePath(b.path("src"));

    // Static LibreSSL (compiled from source; no host OpenSSL/dl dependency)
    const libressl_dep = b.dependency("libressl", .{
        .target = step.root_module.resolved_target.?,
        .optimize = step.root_module.optimize.?,
        .@"enable-asm" = (sanitize == null),
    });
    step.root_module.linkLibrary(libressl_dep.artifact("ssl"));
    step.root_module.linkLibrary(libressl_dep.artifact("crypto"));

    const linux_flags: []const []const u8 = if (is_linux) &.{
        "-D_GNU_SOURCE",
        "-D_POSIX_C_SOURCE=200809L",
    } else &.{};

    const sanitize_flags: []const []const u8 = if (sanitize) |san| (if (std.mem.eql(u8, san, "thread"))
        &.{"-fsanitize=thread"}
    else
        &.{}) else &.{};

    const uws_flags = std.mem.concat(b.allocator, []const u8, &.{ linux_flags, sanitize_flags, &.{
        "-std=c++20",
        "-fno-sanitize=undefined",
        "-fno-exceptions",
        "-fno-rtti",
        "-DUWS_NO_ZLIB",
        "-DLIBUS_USE_OPENSSL=1",
        "-Wno-nullability-completeness",
    } }) catch |err| @panic(b.fmt("Failed to concat uws_flags: {s}", .{@errorName(err)}));

    step.root_module.addCSourceFile(.{
        .file = b.path("src/uws_bridge.cpp"),
        .flags = uws_flags,
    });

    const usockets_flags = std.mem.concat(b.allocator, []const u8, &.{
        linux_flags, sanitize_flags,
        &.{
            "-std=c11",
            "-fno-sanitize=undefined", // Avoid trapping on alignment/bitfield issues in usockets
            "-DUWS_NO_ZLIB",
            "-DLIBUS_USE_OPENSSL=1",
            "-Wno-nullability-completeness",
        },
    }) catch |err| @panic(b.fmt("Failed to concat usockets_flags: {s}", .{@errorName(err)}));

    step.root_module.addCSourceFiles(.{
        .files = &.{
            "vendor/usockets/eventing/epoll_kqueue.c",
            "vendor/usockets/crypto/openssl.c",
            "vendor/usockets/context.c",
            "vendor/usockets/loop.c",
            "vendor/usockets/socket.c",
            "vendor/usockets/bsd.c",
            "vendor/usockets/udp.c",
        },
        .flags = usockets_flags,
    });

    const sni_flags = std.mem.concat(b.allocator, []const u8, &.{ linux_flags, sanitize_flags, &.{
        "-std=c++20",
        "-fno-sanitize=undefined",
        "-fno-exceptions",
        "-fno-rtti",
        "-DLIBUS_USE_OPENSSL=1",
    } }) catch |err| @panic(b.fmt("Failed to concat sni_flags: {s}", .{@errorName(err)}));

    step.root_module.addCSourceFile(.{
        .file = b.path("vendor/usockets/crypto/sni_tree.cpp"),
        .flags = sni_flags,
    });

    step.root_module.link_libc = true;
    if (target.abi.isMusl()) {
        if (b.lazyDependency("mimalloc", .{})) |mimalloc_dep| {
            const mimalloc_mod = b.createModule(.{
                .target = step.root_module.resolved_target.?,
                .optimize = step.root_module.optimize.?,
                .link_libc = true,
            });
            mimalloc_mod.addIncludePath(mimalloc_dep.path("include"));
            mimalloc_mod.addCSourceFile(.{
                .file = mimalloc_dep.path("src/static.c"),
                .flags = &.{
                    "-std=c11",
                    "-DNDEBUG",
                    "-DMI_BUILD_RELEASE",
                    "-DMI_OVERRIDE=0",
                    "-D_LINUX_PRCTL_H",
                    "-Wno-date-time",
                    "-fno-sanitize=undefined",
                },
            });
            const mimalloc_lib = b.addLibrary(.{
                .name = "mimalloc",
                .linkage = .static,
                .root_module = mimalloc_mod,
            });
            step.root_module.linkLibrary(mimalloc_lib);

            // Compile directly on the root module so the constructor is not stripped from an archive.
            step.root_module.addIncludePath(mimalloc_dep.path("include"));
            step.root_module.addIncludePath(sqlite_amalgamation_dep.path("."));
            step.root_module.addCSourceFile(.{
                .file = b.path("src/sqlite_mimalloc.c"),
                .flags = &.{
                    "-std=c11",
                    "-fno-sanitize=undefined",
                },
            });
        }
    }
    if (target.os.tag == .macos) {
        step.root_module.linkFramework("CoreFoundation", .{});
        step.root_module.linkFramework("Security", .{});
    }
}
