const std = @import("std");

const Allocator = std.mem.Allocator;

// Type factories follow the project's camelCase function convention.
// zwanzig-disable-next-line: identifier-style
pub fn workerPool(comptime Worker: type) type {
    return struct {
        workers: []Worker,
        allocator: Allocator,

        const Self = @This();

        /// Allocate a worker slice of `count` elements.
        /// Workers slice is allocated but elements are undefined. Callers must
        /// initialize each element before calling `start()`.
        pub fn init(allocator: Allocator, count: usize) !Self {
            const workers = try allocator.alloc(Worker, count);
            return .{
                .workers = workers,
                .allocator = allocator,
            };
        }

        pub fn deinit(self: *Self) void {
            self.allocator.free(self.workers);
        }

        pub fn start(self: *Self) !void {
            errdefer self.stop();
            for (self.workers) |*w| {
                try w.spawn();
            }
        }

        pub fn stop(self: *Self) void {
            for (self.workers) |*w| {
                w.stop();
            }
        }
    };
}
