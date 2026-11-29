const std = @import("std");

pub const ThreadBudgetError = error{
    InsufficientCpuCores,
};
/// Maximum number of uWebSockets reactors. The active count is
/// `min(cpu_count, max_event_loop_count)`.
pub const max_event_loop_count: usize = 4;
pub const ThreadBudget = struct {
    event_loops: usize,
    writer: usize = 1,
    checkpoint: usize = 1,
    presence: usize = 1,
    readers: usize,
    subscription: usize,
    pub fn init(cpu_count: usize) ThreadBudgetError!ThreadBudget {
        if (cpu_count < 2) {
            return error.InsufficientCpuCores;
        }
        const event_loops: usize = @min(cpu_count, max_event_loop_count);
        const fixed: usize = event_loops + 3; // reactors + writer + checkpoint + presence
        const remaining: usize = @max(cpu_count, fixed + 2) - fixed;
        const readers = @min(4, @max(1, remaining / 2));
        const subscription = @max(1, remaining -| readers);
        return .{
            .event_loops = event_loops,
            .readers = readers,
            .subscription = subscription,
        };
    }
    pub fn total(self: ThreadBudget) usize {
        return self.event_loops + self.writer + self.checkpoint + self.presence + self.readers + self.subscription;
    }
    pub fn logSummary(self: ThreadBudget) void {
        std.log.info("Thread budget: event_loop={} writer={} checkpoint={} presence={} readers={} subscription={} (total={})", .{
            self.event_loops,
            self.writer,
            self.checkpoint,
            self.presence,
            self.readers,
            self.subscription,
            self.total(),
        });
    }
};
