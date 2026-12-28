const std = @import("std");

const schema_helpers = @import("schema/test_helpers.zig");
const CheckpointWorker = @import("checkpoint_worker.zig").CheckpointWorker;
const MemoryStrategy = @import("memory/strategy.zig").MemoryStrategy;
const Schema = @import("schema/types.zig").Schema;
const StorageEngine = @import("storage_engine.zig").StorageEngine;

pub const Context = struct {
    allocator: std.mem.Allocator,
    memory_strategy: MemoryStrategy,
    schema: Schema,
    test_context: schema_helpers.TestContext,
    storage_engine: StorageEngine,
    manager: CheckpointWorker,

    pub fn init(self: *Context, allocator: std.mem.Allocator, config: CheckpointWorker.Config) !void {
        try self.initWithOptions(allocator, config, true);
    }

    pub fn initWithOptions(self: *Context, allocator: std.mem.Allocator, config: CheckpointWorker.Config, in_memory: bool) !void {
        self.allocator = allocator;

        self.schema = try schema_helpers.createTestSchema(allocator, &.{
            .{
                .name = "items",
                .fields = &.{"name"},
            },
        });
        errdefer self.schema.deinit();

        try self.memory_strategy.initWithAllocator(allocator);
        errdefer self.memory_strategy.deinit();

        self.test_context = if (in_memory)
            try schema_helpers.TestContext.initInMemory(allocator)
        else
            try schema_helpers.TestContext.init(allocator, "checkpoint");
        errdefer self.test_context.deinit();

        try schema_helpers.setupTestEngine(
            &self.storage_engine,
            allocator,
            &self.memory_strategy,
            &self.test_context,
            &self.schema,
            .{ .in_memory = in_memory, .reader_pool_size = 1 },
        );
        errdefer self.storage_engine.deinit();

        try self.manager.init(std.testing.io, allocator, &self.storage_engine, config);
        errdefer self.manager.deinit();
    }

    pub fn deinit(self: *Context) void {
        self.manager.deinit();
        self.storage_engine.deinit();
        self.test_context.deinit();
        self.schema.deinit();
        self.memory_strategy.deinit();
    }
};
