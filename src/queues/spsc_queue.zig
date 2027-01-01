const std = @import("std");

/// Generic lock-free single-producer single-consumer queue.
///
/// Uses the Vyukov linked-list algorithm: the producer appends to `tail` via
/// an atomic swap, the consumer advances `head`. A stub node always sits at
/// `head` so that push and pop never touch the same node concurrently.
///
/// Node allocation is parameterized via a pool type function. The pool must
/// provide `acquire(self: *Pool) !*Node` and `release(self: *Pool, node: *Node) void`.
/// Use `MemoryStrategy.IndexPool` for zero-allocation pooled nodes, or
/// `MemoryStrategy.AllocPool` for simple on-demand allocation.
///
/// The queue is not blocking: callers are expected to pair it with a condition
/// variable for blocking semantics (see WriteWorker or PresenceWorker).
///
/// `deinit` only releases the stub node. Callers must drain remaining items
/// (calling `pop` + item `deinit`) before calling `deinit`.
// Type factories follow the project's camelCase function convention.
// zwanzig-disable-next-line: identifier-style
pub fn spscQueue(
    comptime T: type,
    comptime pool_fn: fn (comptime N: type) type,
) type {
    _ = @typeName(@TypeOf(pool_fn));
    return struct {
        const Self = @This();

        pub const Node = struct {
            data: T,
            next: std.atomic.Value(?*Node),
        };

        const PoolType: type = pool_fn(Node);

        head: *Node,
        tail: std.atomic.Value(*Node),
        pool: *PoolType,

        pub fn init(pool: *PoolType) !Self {
            const stub = try pool.acquire();
            stub.next = std.atomic.Value(?*Node).init(null);
            return Self{
                .head = stub,
                .tail = std.atomic.Value(*Node).init(stub),
                .pool = pool,
            };
        }

        /// Release the stub node. Callers must drain remaining items first.
        pub fn deinit(self: *Self) void {
            self.pool.release(self.head);
        }

        pub fn push(self: *Self, item: T) !void {
            const node = try self.pool.acquire();
            node.data = item;
            node.next = std.atomic.Value(?*Node).init(null);
            const prev = self.tail.swap(node, .acq_rel);
            prev.next.store(node, .release);
        }

        pub fn pop(self: *Self) ?T {
            const head = self.head;
            const next = head.next.load(.acquire) orelse return null;
            self.head = next;
            const data = next.data;
            self.pool.release(head);
            return data;
        }

        pub fn hasItems(self: *const Self) bool {
            return self.head.next.load(.acquire) != null;
        }
    };
}
