const std = @import("std");

const storage_mod = @import("storage_engine.zig");
const managedThread = @import("threading/managed_thread.zig").managedThread;

const Allocator = std.mem.Allocator;

fn elapsedMilliseconds(start_time: i64, end_time: i64) u64 {
    return @intCast(@max(@as(i64, 0), end_time - start_time));
}

/// CheckpointWorker manages SQLite WAL checkpointing to prevent unbounded WAL growth
/// and ensure predictable performance. It monitors WAL file size and age, triggering
/// checkpoints based on configurable thresholds.
pub const CheckpointWorker = struct {
    io: std.Io,
    allocator: Allocator,
    storage_engine: *storage_mod.StorageEngine,
    config: Config,
    last_checkpoint: std.atomic.Value(i64),
    wal_size: std.atomic.Value(usize),
    /// A clean checkpoint left the WAL file >= threshold on disk (passive cannot
    /// shrink it), so the size trigger must wait for the file to drop below it.
    size_trigger_latched: std.atomic.Value(bool),
    checkpoint_count: std.atomic.Value(u64),
    failed_checkpoint_count: std.atomic.Value(u64),
    last_checkpoint_duration_ms: std.atomic.Value(u64),
    thread: managedThread(CheckpointWorker),

    /// Configuration for checkpoint behavior
    pub const Config = struct {
        /// WAL size threshold in bytes (default: 10MB)
        wal_size_threshold: usize = 10 * 1024 * 1024,
        /// Time threshold in seconds (default: 5 minutes)
        time_threshold_sec: u64 = 300,
        /// Default checkpoint mode
        checkpoint_mode: storage_mod.CheckpointMode = .passive,
        /// Background check interval in seconds (default: 10 seconds)
        check_interval_sec: u64 = 10,
        /// Maximum total attempts for transient checkpoint failures (default: 3)
        max_attempts: u32 = 3,
    };

    /// Result of a checkpoint operation
    pub const CheckpointResult = struct {
        mode: storage_mod.CheckpointMode,
        duration_ms: u64,
        wal_size_before: usize,
        wal_size_after: usize,
        frames_checkpointed: usize = 0,
        frames_in_wal: usize = 0,
        /// SQLite could not complete the checkpoint as requested. See
        /// CheckpointStats.busy.
        busy: bool = false,
        success: bool,
    };

    /// A passive checkpoint that left frames behind found a pinned WAL: a
    /// reader still holds a snapshot older than the backfilled frames. Passive
    /// and full modes cannot reset the file, so only a truncate checkpoint can
    /// clear the remainder.
    pub fn shouldEscalateFromPassive(result: CheckpointResult) bool {
        return result.success and
            result.mode == .passive and
            result.frames_checkpointed < result.frames_in_wal;
    }

    /// A truncate checkpoint only zeroes the WAL when SQLite both ran it to
    /// completion and left nothing behind. Both halves are needed:
    /// `busy` catches the ckpt-lock race, where SQLite reports log/ckpt as -1
    /// (clamped to 0 above), so the frame comparison alone reads 0 < 0 and
    /// calls a skipped checkpoint clean. The frame comparison catches the
    /// writer-lock downgrade, where SQLite silently falls back to a passive
    /// checkpoint and reports `busy = 0` with frames outstanding.
    pub fn truncateCompleted(result: CheckpointResult) bool {
        return result.success and
            !result.busy and
            result.frames_checkpointed >= result.frames_in_wal;
    }

    /// Checkpoint metrics snapshot read by GET /stats.
    pub const CheckpointMetrics = struct {
        /// Unix timestamp (seconds) of the last checkpoint.
        last_checkpoint_time: i64,
        last_checkpoint_duration_ms: u64,
        wal_size_bytes: usize,
        checkpoint_count: u64,
        failed_checkpoint_count: u64,
    };

    /// Initialize a new CheckpointWorker
    pub fn init(self: *CheckpointWorker, io: std.Io, allocator: Allocator, storage_engine: *storage_mod.StorageEngine, config: Config) !void {
        const now = std.Io.Clock.real.now(io).toSeconds();

        self.* = .{
            .io = io,
            .allocator = allocator,
            .storage_engine = storage_engine,
            .config = config,
            .last_checkpoint = std.atomic.Value(i64).init(now),
            .wal_size = std.atomic.Value(usize).init(0),
            .size_trigger_latched = std.atomic.Value(bool).init(false),
            .checkpoint_count = std.atomic.Value(u64).init(0),
            .failed_checkpoint_count = std.atomic.Value(u64).init(0),
            .last_checkpoint_duration_ms = std.atomic.Value(u64).init(0),
            .thread = managedThread(CheckpointWorker).init(io),
        };

        // Query initial WAL size
        const initial_wal_size = try storage_engine.getWalSize();
        self.wal_size.store(initial_wal_size, .release);
    }

    /// Clean up resources
    pub fn deinit(self: *CheckpointWorker) void {
        self.stop();
    }

    /// Get current metrics for monitoring
    pub fn getMetrics(self: *CheckpointWorker) CheckpointMetrics {
        return .{
            .last_checkpoint_time = self.last_checkpoint.load(.acquire),
            .last_checkpoint_duration_ms = self.last_checkpoint_duration_ms.load(.acquire),
            .wal_size_bytes = self.wal_size.load(.acquire),
            .checkpoint_count = self.checkpoint_count.load(.acquire),
            .failed_checkpoint_count = self.failed_checkpoint_count.load(.acquire),
        };
    }

    /// Determine if a checkpoint should be triggered based on thresholds
    pub fn shouldCheckpoint(self: *CheckpointWorker) bool {
        const now = std.Io.Clock.real.now(self.io).toSeconds();
        const last_checkpoint = self.last_checkpoint.load(.acquire);
        const current_wal_size = self.wal_size.load(.acquire);

        // Check WAL size threshold
        const size_exceeded = !self.size_trigger_latched.load(.acquire) and
            current_wal_size >= self.config.wal_size_threshold;

        // Check time threshold
        if (now <= last_checkpoint) return size_exceeded;
        const time_elapsed: u64 = @intCast(now - last_checkpoint);
        const time_exceeded = time_elapsed >= self.config.time_threshold_sec;

        // Checkpoint if either threshold exceeded
        return size_exceeded or time_exceeded;
    }

    /// Perform a checkpoint operation
    pub fn performCheckpoint(self: *CheckpointWorker, mode: storage_mod.CheckpointMode) !CheckpointResult {
        const start_time = std.Io.Clock.real.now(self.io).toMilliseconds();
        const wal_size_before = self.wal_size.load(.acquire);

        // Execute checkpoint
        const stats = self.storage_engine.executeCheckpoint(mode) catch |err| {
            // Increment failure counter
            _ = self.failed_checkpoint_count.fetchAdd(1, .acq_rel);

            // Log error
            std.log.err("Checkpoint failed with mode {s}: {}", .{ @tagName(mode), err });

            var wal_size_after_failure = wal_size_before;
            if (self.storage_engine.getWalSize()) |measured| {
                wal_size_after_failure = measured;
            } else |size_err| {
                std.log.warn("Failed to read WAL size after checkpoint failure: {}", .{size_err});
            }
            self.wal_size.store(wal_size_after_failure, .release);

            return CheckpointResult{
                .mode = mode,
                .duration_ms = elapsedMilliseconds(start_time, std.Io.Clock.real.now(self.io).toMilliseconds()),
                .wal_size_before = wal_size_before,
                .wal_size_after = wal_size_after_failure,
                .success = false,
            };
        };

        // Update metrics
        const end_time = std.Io.Clock.real.now(self.io).toMilliseconds();
        const duration = elapsedMilliseconds(start_time, end_time);

        self.last_checkpoint.store(std.Io.Clock.real.now(self.io).toSeconds(), .release);
        // this counts checkpoints that ran, not checkpoints that did
        // useful work: a no-op passive and a truncate abandoned by the retry
        // wrapper both count here. Move the increment to the completion gate in
        // performCheckpointWithRetry if checkpoint_total needs to mean "done".
        _ = self.checkpoint_count.fetchAdd(1, .acq_rel);
        self.last_checkpoint_duration_ms.store(duration, .release);

        // Report the sizes and frames measured by the checkpoint itself; the
        // cached atomic can be stale while a checkpoint runs.
        self.wal_size.store(stats.wal_size_after, .release);
        // Only a clean pass (not busy, no frames left) over a >= threshold file
        // latches the size trigger; incomplete attempts must retry next interval.
        const completed_cleanly = !stats.busy and stats.frames_checkpointed >= stats.frames_in_wal;
        self.size_trigger_latched.store(completed_cleanly and stats.wal_size_after >= self.config.wal_size_threshold, .release);

        std.log.info("Checkpoint completed: mode={s}, duration={}ms, busy={}, frames_checkpointed={}, frames_in_wal={}, wal_before={}, wal_after={}", .{
            @tagName(mode),
            duration,
            stats.busy,
            stats.frames_checkpointed,
            stats.frames_in_wal,
            stats.wal_size_before,
            stats.wal_size_after,
        });

        return CheckpointResult{
            .mode = mode,
            .duration_ms = duration,
            .wal_size_before = stats.wal_size_before,
            .wal_size_after = stats.wal_size_after,
            .frames_checkpointed = stats.frames_checkpointed,
            .frames_in_wal = stats.frames_in_wal,
            .busy = stats.busy,
            .success = true,
        };
    }

    /// Perform checkpoint with automatic escalation on failure
    pub fn performCheckpointWithEscalation(self: *CheckpointWorker) !CheckpointResult {
        const wal_size_before_initial = self.wal_size.load(.acquire);

        // Try with configured mode first, with retry on transient failures
        var result = self.performCheckpointWithRetry(self.config.checkpoint_mode, self.config.max_attempts) catch |err| {
            if (err != error.CheckpointFailed) return err;
            return CheckpointResult{
                .mode = self.config.checkpoint_mode,
                .duration_ms = 0,
                .wal_size_before = wal_size_before_initial,
                .wal_size_after = self.wal_size.load(.acquire),
                .success = false,
            };
        };

        // Passive and full checkpoints backfill WAL pages but cannot reset or
        // truncate the file, so file-size reduction is not a completion signal.
        // Escalate only when frames remain uncheckpointed: a reader is pinning
        // the WAL, and only a truncate checkpoint can clear the remainder.
        if (shouldEscalateFromPassive(result)) {
            const remaining = result.frames_in_wal - result.frames_checkpointed;
            std.log.warn("Passive checkpoint left {}/{} WAL frames uncheckpointed, escalating to truncate", .{ remaining, result.frames_in_wal });
            // An incomplete truncate never reaches here: performCheckpointWithRetry
            // only returns a truncate result that passes truncateCompleted.
            result = self.performCheckpointWithRetry(.truncate, self.config.max_attempts) catch |err| {
                if (err != error.CheckpointFailed) return err;
                return CheckpointResult{
                    .mode = .truncate,
                    .duration_ms = 0,
                    .wal_size_before = result.wal_size_after,
                    .wal_size_after = self.wal_size.load(.acquire),
                    .frames_checkpointed = 0,
                    .frames_in_wal = result.frames_in_wal,
                    .success = false,
                };
            };
        }

        return result;
    }

    /// Handle checkpoint failure with retry logic
    pub fn performCheckpointWithRetry(self: *CheckpointWorker, mode: storage_mod.CheckpointMode, max_attempts: u32) !CheckpointResult {
        const attempts = if (max_attempts == 0) @as(u32, 1) else max_attempts;
        var attempt: u32 = 0;
        var backoff_ms: u64 = 100; // Start with 100ms

        while (attempt < attempts) : (attempt += 1) {
            const result = try self.performCheckpoint(mode);

            // A truncate that could not reset the WAL has not done its job even
            // though the pragma ran without throwing, so it must not count as a
            // completed attempt: a reader pinning the WAL is usually a
            // millisecond-scale conflict, not a permanent one. Passive, full and
            // restart backfill frames without promising to reset the file, so
            // `success` stays the sole gate for them.
            const completed = result.success and (mode != .truncate or truncateCompleted(result));
            if (completed) {
                if (attempt > 0) {
                    std.log.info("Checkpoint succeeded after {} retries", .{attempt});
                }
                return result;
            }

            // Exponential backoff
            if (attempt < attempts - 1) {
                std.log.warn("Checkpoint did not complete (busy={}, frames {}/{} backfilled), retrying in {}ms (attempt {}/{})", .{
                    result.busy,
                    result.frames_checkpointed,
                    result.frames_in_wal,
                    backoff_ms,
                    attempt + 1,
                    attempts,
                });
                try self.io.sleep(.fromMilliseconds(@intCast(backoff_ms)), .awake);
                backoff_ms *= 2; // Double the backoff time
            }
        }

        std.log.err("Checkpoint failed after {} attempts", .{attempts});
        return error.CheckpointFailed;
    }

    /// Background checkpoint loop for automatic checkpointing
    pub fn backgroundCheckpointLoop(self: *CheckpointWorker) void {
        std.log.info("Starting background checkpoint loop (interval: {}s)", .{self.config.check_interval_sec});

        self.thread.lockWork();
        defer self.thread.unlockWork();
        while (!self.thread.isRequested()) {
            const r = self.thread.waitForWorkTimed(self.config.check_interval_sec * std.time.ns_per_s);
            if (r == .stop) break;

            // Refresh the cached size from disk; the cached atomic only changes
            // at init and after a checkpoint, so growth in between is invisible.
            if (self.storage_engine.getWalSize()) |measured_wal_size| {
                if (measured_wal_size < self.config.wal_size_threshold) {
                    self.size_trigger_latched.store(false, .release);
                }
                self.wal_size.store(measured_wal_size, .release);
            } else |err| {
                std.log.warn("Failed to read WAL size: {}", .{err});
            }

            // Check if checkpoint is needed
            if (self.shouldCheckpoint()) {
                const wal_size = self.wal_size.load(.acquire);
                const last_checkpoint = self.last_checkpoint.load(.acquire);
                const raw_time = std.Io.Clock.real.now(self.io).toSeconds() - last_checkpoint;
                const time_since_last = if (raw_time < 0) @as(i64, 0) else raw_time;

                std.log.info("Checkpoint triggered: wal_size={} bytes, time_since_last={}s", .{ wal_size, time_since_last });

                // Release the lock for the duration of the checkpoint: checkpoint operations
                // can be slow (WAL flush, fsync) and must not block stop() from acquiring the
                // mutex during that time.
                self.thread.unlockWork();
                const result = self.performCheckpointWithEscalation() catch |err| {
                    std.log.err("Background checkpoint failed: {}", .{err});
                    self.thread.lockWork();
                    continue;
                };
                self.thread.lockWork();

                if (result.success) {
                    std.log.info("Background checkpoint completed successfully", .{});
                } else {
                    std.log.warn("Background checkpoint completed with issues", .{});
                }
            }
        }
        std.log.info("Background checkpoint loop stopped.", .{});
    }

    /// Stop the background checkpoint loop
    pub fn stop(self: *CheckpointWorker) void {
        self.thread.stop();
    }

    /// Start background checkpoint loop in a separate thread
    pub fn spawn(self: *CheckpointWorker) !void {
        try self.thread.spawn(backgroundCheckpointLoop, self, "checkpoint");
    }
};
