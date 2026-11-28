const std = @import("std");

const query_ast = @import("../query/ast.zig");
const schema_types = @import("../schema/types.zig");
const typed = @import("../typed/types.zig");
const spmcBlockingQueue = @import("../queues/spmc_blocking_queue.zig").spmcBlockingQueue;

const Allocator = std.mem.Allocator;
const Record = typed.Record;

pub const ReadRequest = struct {
    conn_id: u64,
    loop_id: u8,
    msg_id: u64,
    table_index: usize,
    namespace_id: i64,
    filter: query_ast.QueryFilter,
    sub_id: ?u64 = null,
    /// The initial snapshot of a new subscription. A loadMore also carries
    /// `sub_id` but must keep its subscription when it fails.
    is_subscribe: bool = false,

    pub fn deinit(self: *ReadRequest, alloc: Allocator) void {
        self.filter.deinit(alloc);
    }
};

pub const ReadResponse = struct {
    conn_id: u64,
    loop_id: u8,
    msg_id: u64,
    table: *const schema_types.Table,
    records: []Record,
    next_cursor_str: ?[]const u8,
    sub_id: ?u64 = null,
    err: ?anyerror = null,

    pub fn deinit(self: *ReadResponse, alloc: Allocator) void {
        for (self.records) |r| r.deinit(alloc);
        alloc.free(self.records);
        if (self.next_cursor_str) |s| alloc.free(s);
    }
};

pub const read_request_queue = spmcBlockingQueue(ReadRequest);
