const std = @import("std");
const ir = @import("../frontend/ir.zig");
const Interval = @import("../frontend/function.zig").Interval;

const FreeReg = union(enum) {
    failed, // couldn't allocate
    assigned, // success
    assigned_split_before: u64, // register available only until this position
};

pub const BlockBounds = struct {
    from: u64,
    to: u64,
    loop_depth: u16 = 0,
};

pub const ScanResult = struct {
    spill_slots: u64,
    /// Split children created during the scan (parents stay in `intervals`).
    children: []*Interval,

    pub fn deinit(self: *ScanResult, mem: std.mem.Allocator) void {
        for (self.children) |child| {
            child.deinit(mem);
            mem.destroy(child);
        }
        mem.free(self.children);
    }
};

fn startOrder(_: void, a: *Interval, b: *Interval) std.math.Order {
    if (a.start() != b.start()) return std.math.order(a.start(), b.start());
    if (a.is_call != b.is_call) return if (a.is_call) .gt else .lt;
    return std.math.order(a.instruction_id, b.instruction_id);
}

/// `unhandled` from Wimmer Figure 5: intervals still needing a location, popped
/// in increasing start order.
pub const UnhandledQueue = std.PriorityQueue(*Interval, void, startOrder);

/// Build `unhandled` from the id-indexed interval array that `buildIntervals`
/// returns. Intervals that are never live (no output operand, or dead) have no
/// ranges and are skipped.
pub fn buildUnhandled(mem: std.mem.Allocator, intervals: []Interval) !UnhandledQueue {
    var unhandled: UnhandledQueue = .empty;
    errdefer unhandled.deinit(mem);
    try unhandled.ensureTotalCapacity(mem, intervals.len);
    for (intervals) |*iv| {
        if (iv.ranges.items.len == 0) continue;
        try unhandled.push(mem, iv);
    }
    return unhandled;
}

/// Wimmer Figure 2: the main linear scan loop (without interval splitting).
///
/// `fixed` holds per-physical-register blocked ranges (indexed by register, with
/// `assigned == reg`). Entries beyond `num_regs` or with no ranges are ignored.
/// Returns the number of spill slots allocated.
pub fn linearScan(mem: std.mem.Allocator, intervals: []Interval, fixed: []const Interval, num_regs: usize) !u64 {
    var walker = try Walker.init(mem, intervals, fixed, &.{}, num_regs, false);
    defer walker.deinit();
    var res = try walker.walk();
    std.debug.assert(res.children.len == 0);
    res.deinit(mem);
    return res.spill_slots;
}

/// Wimmer Figure 2 with interval splitting enabled (Figures 4, 5 and §4.1).
///
/// `blocks` provides sorted basic block bounds and loop depths so split positions
/// can be moved to block boundaries and out of loops. Caller owns the returned
/// `ScanResult` and must `deinit` it after rewriting / `computeSaves`.
pub fn linearScanSplit(
    mem: std.mem.Allocator,
    intervals: []Interval,
    fixed: []const Interval,
    blocks: []const BlockBounds,
    num_regs: usize,
) !ScanResult {
    var walker = try Walker.init(mem, intervals, fixed, blocks, num_regs, true);
    defer walker.deinit();
    return walker.walk();
}

fn blockIndexFor(blocks: []const BlockBounds, pos: u64) ?usize {
    var lo: usize = 0;
    var hi: usize = blocks.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (pos < blocks[mid].from) {
            hi = mid;
        } else if (pos >= blocks[mid].to) {
            lo = mid + 1;
        } else {
            return mid;
        }
    }
    return null;
}

fn isBlockBegin(blocks: []const BlockBounds, pos: u64) bool {
    var lo: usize = 0;
    var hi: usize = blocks.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (pos < blocks[mid].from) {
            hi = mid;
        } else if (pos > blocks[mid].from) {
            lo = mid + 1;
        } else {
            return true;
        }
    }
    return false;
}

/// Keep block boundaries even (resolved on CFG edges); otherwise snap to the
/// odd position immediately before `pos` (Wimmer §2.5).
fn snapSplitPos(blocks: []const BlockBounds, pos: u64) u64 {
    if (isBlockBegin(blocks, pos)) return pos;
    return (pos - 1) | 1;
}

fn canSplitBefore(blocks: []const BlockBounds, start: u64, limit: u64) bool {
    return limit > start and snapSplitPos(blocks, limit) > start;
}

/// Wimmer §4.1 (Figures 7 & 8) / Graal `findOptimalSplitPos`: move a split
/// position in `[min_pos, max_pos]` to a block boundary outside loops when
/// possible, or snap to an odd mid-block position before `max_pos`.
fn findOptimalSplitPos(blocks: []const BlockBounds, iv: *const Interval, min_pos: u64, max_pos: u64) u64 {
    std.debug.assert(min_pos <= max_pos);
    if (blocks.len == 0 or min_pos == max_pos) return snapSplitPos(blocks, max_pos);

    const min_block = blockIndexFor(blocks, min_pos - 1) orelse return snapSplitPos(blocks, max_pos);
    const max_block = blockIndexFor(blocks, max_pos - 1) orelse return snapSplitPos(blocks, max_pos);
    if (min_block == max_block) return snapSplitPos(blocks, max_pos);

    if (iv.hasHoleBefore(max_pos) and !isBlockBegin(blocks, max_pos)) {
        return snapSplitPos(blocks, max_pos);
    }

    var opt = blocks[max_block].to;
    if (opt > max_pos) opt = blocks[max_block].from;
    var min_depth = blocks[max_block].loop_depth;
    var idx = max_block;
    while (min_depth > 0 and idx > min_block) {
        idx -= 1;
        if (blocks[idx].loop_depth < min_depth) {
            min_depth = blocks[idx].loop_depth;
            opt = blocks[idx].to;
        }
    }
    std.debug.assert(min_pos <= opt and opt <= max_pos);
    return snapSplitPos(blocks, opt);
}

const Blocked = union(enum) {
    spill_current,
    spill_blockers: usize,
};

const Walker = struct {
    mem: std.mem.Allocator,
    blocks: []const BlockBounds,
    unhandled: UnhandledQueue,
    children: std.ArrayList(*Interval) = .empty,
    active: std.ArrayList(*Interval) = .empty,
    inactive: std.ArrayList(*Interval) = .empty, // lifetime hole
    active_fixed: std.ArrayList(*const Interval) = .empty,
    inactive_fixed: std.ArrayList(*const Interval) = .empty,
    // The paper's `freeUntilPos`, `nextUsePos`, and `blockPos`: one slot per
    // physical register, refilled at every allocation so Figures 4 and 5 stay
    // allocation-free.
    free_until_pos: []u64,
    next_use_pos: []u64,
    block_pos: []u64,
    // Wimmer reuses stack slots whose lifetimes are disjoint; handing out a
    // fresh one per split family is correct, just wasteful, and slot coloring
    // is its own pass.
    next_spill_slot: u64 = 0,
    enable_splitting: bool,

    fn init(
        mem: std.mem.Allocator,
        intervals: []Interval,
        fixed: []const Interval,
        blocks: []const BlockBounds,
        num_regs: usize,
        enable_splitting: bool,
    ) !Walker {
        var unhandled = try buildUnhandled(mem, intervals);
        errdefer unhandled.deinit(mem);

        var inactive_fixed: std.ArrayList(*const Interval) = .empty;
        errdefer inactive_fixed.deinit(mem);
        const fixed_limit = @min(fixed.len, num_regs);
        for (fixed[0..fixed_limit], 0..) |*f, r| {
            if (f.ranges.items.len == 0) continue;
            std.debug.assert(f.assigned.? == r);
            try inactive_fixed.append(mem, f);
        }

        const free_until_pos = try mem.alloc(u64, num_regs);
        errdefer mem.free(free_until_pos);
        const next_use_pos = try mem.alloc(u64, num_regs);
        errdefer mem.free(next_use_pos);
        const block_pos = try mem.alloc(u64, num_regs);
        errdefer mem.free(block_pos);

        return .{
            .mem = mem,
            .blocks = blocks,
            .unhandled = unhandled,
            .inactive_fixed = inactive_fixed,
            .free_until_pos = free_until_pos,
            .next_use_pos = next_use_pos,
            .block_pos = block_pos,
            .enable_splitting = enable_splitting,
        };
    }

    fn deinit(self: *Walker) void {
        self.unhandled.deinit(self.mem);
        for (self.children.items) |child| {
            child.deinit(self.mem);
            self.mem.destroy(child);
        }
        self.children.deinit(self.mem);
        self.active.deinit(self.mem);
        self.inactive.deinit(self.mem);
        self.active_fixed.deinit(self.mem);
        self.inactive_fixed.deinit(self.mem);
        self.mem.free(self.free_until_pos);
        self.mem.free(self.next_use_pos);
        self.mem.free(self.block_pos);
    }

    fn assignSpillSlot(self: *Walker, iv: *Interval) void {
        const parent = iv.splitParent();
        const slot = parent.canonical_spill_slot orelse blk: {
            const s = self.next_spill_slot;
            self.next_spill_slot += 1;
            parent.canonical_spill_slot = s;
            break :blk s;
        };
        iv.setSpillSlot(slot);
    }

    fn splitChild(self: *Walker, iv: *Interval, split_pos: u64) !*Interval {
        try self.children.ensureUnusedCapacity(self.mem, 1);
        const child = try iv.split(self.mem, split_pos);
        if (isBlockBegin(self.blocks, split_pos)) child.insert_move_when_activated = false;
        self.children.appendAssumeCapacity(child);
        return child;
    }

    fn splitBeforeUsage(self: *Walker, iv: *Interval, min_pos: u64, max_pos: u64) !?*Interval {
        const hi = @min(max_pos, iv.end());
        const lo = @min(min_pos, hi);
        const opt = findOptimalSplitPos(self.blocks, iv, lo, hi);
        if (opt <= iv.start() or opt >= iv.end()) return null;
        const child = try self.splitChild(iv, opt);
        try self.unhandled.push(self.mem, child);
        return child;
    }

    fn splitWhenPartialRegAvailable(self: *Walker, iv: *Interval, available_until: u64) !void {
        const prev = iv.prevUseAtOrBefore(available_until) orelse 0;
        const min_split = @max(prev, iv.start() + 1);
        const child = try self.splitBeforeUsage(iv, min_split, available_until);
        std.debug.assert(child != null);
    }

    /// Split an evicted active interval at or before `position`: re-queue any
    /// tail before its next use after `position`, and spill the remainder at an
    /// optimal point in `(prev_use, position]` (or spill whole if unused before
    /// `position`).
    fn splitForSpilling(self: *Walker, it: *Interval, position: u64) !void {
        for (it.uses.items) |u| {
            if (u.pos > position and canSplitBefore(self.blocks, position, u.pos)) {
                _ = try self.splitBeforeUsage(it, position + 1, u.pos);
                break;
            }
        }

        if (it.prevUseBefore(position)) |prev_use| {
            const min_split = @max(prev_use + 1, it.start() + 1);
            const opt = findOptimalSplitPos(self.blocks, it, @min(min_split, position), position);
            if (opt > it.start() and opt < it.end()) {
                const spilled_part = try self.splitChild(it, opt);
                self.assignSpillSlot(spilled_part);
                it.state = .handled;
                return;
            }
        }
        self.assignSpillSlot(it);
    }

    fn walk(self: *Walker) !ScanResult {
        // while unhandled != {}
        //   current = pick and remove first interval from unhandled
        while (self.unhandled.pop()) |current| {
            const position = current.start();

            // Check for intervals in active that are handled or inactive
            const prev_inactive_len = self.inactive.items.len;
            var i = self.active.items.len;
            while (i > 0) {
                i -= 1;
                const it = self.active.items[i];
                // if it ends before position then
                if (it.endsBefore(position)) {
                    // move it from active to handled
                    _ = self.active.swapRemove(i);
                    it.state = .handled;
                    // else if it does not cover position then
                } else if (!it.covers(position)) {
                    // move it from active to inactive
                    _ = self.active.swapRemove(i);
                    it.state = .inactive;
                    try self.inactive.append(self.mem, it);
                }
            }

            // Check for intervals in inactive that are handled or active
            i = prev_inactive_len;
            while (i > 0) {
                i -= 1;
                const it = self.inactive.items[i];
                // if it ends before position then
                if (it.endsBefore(position)) {
                    // move it from inactive to handled
                    _ = self.inactive.swapRemove(i);
                    it.state = .handled;
                } else if (it.covers(position)) {
                    // move it from inactive to active
                    _ = self.inactive.swapRemove(i);
                    it.state = .active;
                    try self.active.append(self.mem, it);
                }
            }

            const prev_inactive_fixed_len = self.inactive_fixed.items.len;
            i = self.active_fixed.items.len;
            while (i > 0) {
                i -= 1;
                const it = self.active_fixed.items[i];
                if (it.endsBefore(position)) {
                    _ = self.active_fixed.swapRemove(i);
                } else if (!it.covers(position)) {
                    _ = self.active_fixed.swapRemove(i);
                    try self.inactive_fixed.append(self.mem, it);
                }
            }

            i = prev_inactive_fixed_len;
            while (i > 0) {
                i -= 1;
                const it = self.inactive_fixed.items[i];
                if (it.endsBefore(position)) {
                    _ = self.inactive_fixed.swapRemove(i);
                } else if (it.covers(position)) {
                    _ = self.inactive_fixed.swapRemove(i);
                    try self.active_fixed.append(self.mem, it);
                }
            }

            // A value a landing pad reads has to be in memory whatever the pressure
            // is, so it never competes for a register. Before Figure 4, not inside
            // it: this is not a spill decision, it is a location the pad requires.
            if (current.must_spill) {
                self.assignSpillSlot(current);
                continue;
            }

            // find a register for current
            // TRYALLOCATEFREEREG
            // If allocation fails, then allocateblockedreg
            switch (self.tryAllocateFreeReg(current)) {
                .assigned => {}, // success
                .assigned_split_before => |limit| {
                    try self.splitWhenPartialRegAvailable(current, limit);
                },
                .failed => switch (self.allocateBlockedReg(current)) {
                    // "assign spill slot to current": every other interval is needed
                    // sooner, so current is the cheapest thing to leave in memory. It
                    // never enters active — the `current.assigned` check below skips
                    // it, since it has no register to hold.
                    .spill_current => {
                        self.assignSpillSlot(current);
                        if (self.enable_splitting) {
                            for (current.uses.items) |u| {
                                if (canSplitBefore(self.blocks, current.start(), u.pos)) {
                                    _ = try self.splitBeforeUsage(current, current.start() + 1, u.pos);
                                    break;
                                }
                            }
                        }
                    },

                    // Take reg away from whoever is holding it.
                    .spill_blockers => |reg| {
                        var blockers: usize = 0;
                        var split_for_fixed = false;

                        current.assigned = reg;

                        // Figure 5: if current intersects with the fixed interval
                        // for reg then split current before this intersection.
                        if (self.enable_splitting and !current.endsBefore(self.block_pos[reg])) {
                            try self.splitWhenPartialRegAvailable(current, self.block_pos[reg]);
                            split_for_fixed = true;
                        }

                        // "split active interval for reg at position". At most one
                        // active interval holds reg — both figures assert that — so
                        // this stops at the first hit, which also keeps the
                        // swapRemove from disturbing the walk.
                        for (self.active.items, 0..) |it, idx| {
                            if (it.assigned.? != reg) continue;
                            _ = self.active.swapRemove(idx);
                            if (self.enable_splitting) {
                                try self.splitForSpilling(it, position);
                            } else {
                                self.assignSpillSlot(it);
                            }
                            blockers += 1;
                            break;
                        }

                        // "split any inactive interval for reg at the end of its
                        // lifetime hole". Several inactive intervals can share reg,
                        // and only the ones overlapping current are in the way — the
                        // rest keep it, which is the whole point of holes. Walked
                        // backwards because swapRemove moves the tail down.
                        var j = self.inactive.items.len;
                        while (j > 0) {
                            j -= 1;
                            const it = self.inactive.items[j];
                            if (it.assigned.? != reg) continue;
                            if (it.nextIntersection(current) == null) continue;
                            _ = self.inactive.swapRemove(j);
                            if (self.enable_splitting) {
                                // `it` is in a lifetime hole at `position`: split at
                                // `position` so the pre-hole prefix keeps `reg` and
                                // the post-hole tail gets a fresh chance in unhandled.
                                const tail = try self.splitChild(it, position);
                                it.state = .handled;
                                try self.unhandled.push(self.mem, tail);
                            } else {
                                self.assignSpillSlot(it);
                            }
                            blockers += 1;
                        }

                        // Figure 4 only fails once every register is blocked by a
                        // normal or fixed interval.
                        std.debug.assert(blockers > 0 or split_for_fixed);
                    },
                },
            }

            if (current.assigned) |_| {
                current.state = .active;
                try self.active.append(self.mem, current);
            }
        }

        return .{
            .spill_slots = self.next_spill_slot,
            .children = try self.children.toOwnedSlice(self.mem),
        };
    }

    /// Wimmer Figure 4: allocation without spilling.
    fn tryAllocateFreeReg(self: *Walker, current: *Interval) FreeReg {
        std.debug.assert(self.free_until_pos.len > 0);

        // set freeUntilPos of all pregs to maxInt
        @memset(self.free_until_pos, std.math.maxInt(u64));

        // For each interval it in active do
        for (self.active.items) |it| {
            std.debug.assert(it.state == .active);
            std.debug.assert(self.free_until_pos[it.assigned.?] == std.math.maxInt(u64));
            self.free_until_pos[it.assigned.?] = 0;
        }

        for (self.active_fixed.items) |it| {
            const reg = it.assigned.?;
            std.debug.assert(self.free_until_pos[reg] == std.math.maxInt(u64));
            self.free_until_pos[reg] = 0;
        }

        // for each interval it in inactive intersecting with current
        for (self.inactive.items) |it| {
            std.debug.assert(it.state == .inactive);
            const pos = it.nextIntersection(current) orelse continue;
            const reg = it.assigned.?;
            // Several inactive intervals can share a reg, we want the first busy one.
            self.free_until_pos[reg] = @min(self.free_until_pos[reg], pos);
        }

        const current_end = current.end();
        for (self.inactive_fixed.items) |it| {
            const reg = it.assigned.?;
            if (it.nextIntersection(current)) |pos| {
                self.free_until_pos[reg] = @min(self.free_until_pos[reg], pos);
            } else if (it.nextRangeAtOrAfter(current_end)) |pos| {
                // Even when `current` finishes before the fixed clobber, record when
                // the register becomes busy so `minFullReg` prefers packing short
                // intervals into gaps ahead of clobbers.
                self.free_until_pos[reg] = @min(self.free_until_pos[reg], pos);
            }
        }

        // Paper §5.2: take the hinted register before looking for the widest-open one.
        // A hint past the end of the file is ignored rather than rejected: the hint is
        // advisory, and the calling convention names argument registers without knowing
        // how many of them a given scan was told it may hand out.
        if (current.hint) |h| {
            if (h < self.free_until_pos.len and current.endsBefore(self.free_until_pos[h])) {
                current.assigned = h;
                return .assigned;
            }
        }

        // Pick the register that fits the whole interval with the smallest
        // `free_until_pos` (Graal's `minFullReg`), keeping unclobbered registers free
        // for intervals that span a fixed clobber. Strict `<` breaks ties to lower reg.
        var min_full_reg: ?usize = null;
        for (self.free_until_pos, 0..) |pos, r| {
            if (!current.endsBefore(pos)) continue;
            if (min_full_reg == null or pos < self.free_until_pos[min_full_reg.?]) {
                min_full_reg = r;
            }
        }

        // if current ends before freeUntilPos[reg] then
        //   register available for the whole interval
        if (min_full_reg) |reg| {
            current.assigned = reg;
            return .assigned;
        }

        // else register available for the first part of the interval
        //   split current before freeUntilPos[reg]
        if (self.enable_splitting) {
            // Graal `LinearScanWalker.allocFreeRegister`: require a split child to
            // get at least two instructions of register life to avoid thrashing.
            const min_partial = current.start() + 1 + (if (current.isSplitChild()) @as(u64, 2) else 0);
            if (current.hint) |h| {
                if (h < self.free_until_pos.len and self.free_until_pos[h] > min_partial and
                    canSplitBefore(self.blocks, current.start(), self.free_until_pos[h]))
                {
                    current.assigned = h;
                    return .{ .assigned_split_before = self.free_until_pos[h] };
                }
            }
            var max_partial_reg: ?usize = null;
            for (self.free_until_pos, 0..) |pos, r| {
                if (pos <= min_partial or !canSplitBefore(self.blocks, current.start(), pos)) continue;
                if (max_partial_reg == null or pos > self.free_until_pos[max_partial_reg.?]) {
                    max_partial_reg = r;
                }
            }
            if (max_partial_reg) |reg| {
                current.assigned = reg;
                return .{ .assigned_split_before = self.free_until_pos[reg] };
            }
        }

        return .failed;
    }

    /// Wimmer Figure 5: allocation with spilling.
    fn allocateBlockedReg(self: *Walker, current: *Interval) Blocked {
        std.debug.assert(self.next_use_pos.len > 0);
        const position = current.start();

        // set nextUsePos (and blockPos) of all pregs to maxInt
        @memset(self.next_use_pos, std.math.maxInt(u64));
        @memset(self.block_pos, std.math.maxInt(u64));

        // Fixed intervals cannot be evicted.
        for (self.active_fixed.items) |it| {
            const reg = it.assigned.?;
            self.next_use_pos[reg] = 0;
            self.block_pos[reg] = 0;
        }

        for (self.inactive_fixed.items) |it| {
            const pos = it.nextIntersection(current) orelse continue;
            const reg = it.assigned.?;
            self.block_pos[reg] = @min(self.block_pos[reg], pos);
            self.next_use_pos[reg] = @min(self.next_use_pos[reg], pos);
        }

        // For each interval it in active do
        for (self.active.items) |it| {
            std.debug.assert(it.state == .active);
            const reg = it.assigned.?;
            std.debug.assert(self.block_pos[reg] > 0);
            // nextUsePos[it.reg] = next use of it after start of current
            self.next_use_pos[reg] = @min(self.next_use_pos[reg], it.nextUseAfter(position));
        }

        // for each interval it in inactive intersecting with current
        for (self.inactive.items) |it| {
            std.debug.assert(it.state == .inactive);
            // Intersection is only the *filter* here. Unlike Figure 4, the value
            // stored is the next use position, not the intersection position —
            // Figure 5 ranks registers by how soon they are needed again.
            if (it.nextIntersection(current) == null) continue;
            const reg = it.assigned.?;
            // @min because an active and an inactive interval can hold the same reg,
            // so both loops may write this slot; we want the earliest use.
            self.next_use_pos[reg] = @min(self.next_use_pos[reg], it.nextUseAfter(position));
        }

        // Find reg with highest nextUsePos.
        var best_reg: ?usize = null;
        var best: u64 = 0;
        for (self.next_use_pos, 0..) |pos, r| {
            const usable = current.endsBefore(self.block_pos[r]) or
                (self.enable_splitting and canSplitBefore(self.blocks, position, self.block_pos[r]));
            if (!usable) continue;
            if (best_reg == null or pos > best) {
                best_reg = r;
                best = pos;
            }
        }

        const reg = best_reg orelse return .spill_current;

        // if first usage of current is after nextUsePos[reg] then
        if ((current.firstUse() orelse std.math.maxInt(u64)) > best) {
            // all other intervals are used before current, so it is best to spill
            // current itself:
            return .spill_current;
        } else {
            // spill intervals that currently block reg:
            //   split active interval for reg at position
            //   split any inactive interval for reg at the end of its lifetime hole
            return .{ .spill_blockers = reg };
        }
    }
};

/// Bit `r` set means physical register `r` is live across a call. 64 bits is far
/// more than the allocator ever hands out (`num_regs` is 16), and a mask keeps a
/// call's save set cheap: no allocation, ascending for free via `@ctz`, and trivial
/// set algebra if a caller-saved/managed split is ever needed.
pub const RegSet = u64;

pub const all_regs: RegSet = std.math.maxInt(RegSet);

pub const SaveSets = struct {
    entries: []const Entry,

    const Entry = struct { pos: u64, regs: RegSet };

    pub const empty: SaveSets = .{ .entries = &.{} };

    /// The mask live across the call at `pos`, or 0 when `pos` is not a clobber
    /// site or saves nothing.
    pub fn get(self: SaveSets, pos: u64) RegSet {
        const idx = std.sort.binarySearch(Entry, self.entries, pos, struct {
            fn cmp(key: u64, e: Entry) std.math.Order {
                return std.math.order(key, e.pos);
            }
        }.cmp) orelse return 0;
        return self.entries[idx].regs;
    }

    pub fn deinit(self: SaveSets, mem: std.mem.Allocator) void {
        mem.free(self.entries);
    }
};

/// An instruction that overwrites `clobbers`, so whatever is live in those registers
/// across it is saved. `def`, when set, is the interval defined by the instruction
/// itself (excluded from the save set).
pub const CallSite = struct { pos: ir.InstructionId, clobbers: RegSet, def: ?ir.InstructionId = null };

pub fn computeSaves(mem: std.mem.Allocator, intervals: []Interval, call_sites: []const CallSite) !SaveSets {
    var order: std.ArrayList(*Interval) = .empty;
    defer order.deinit(mem);

    // Build up a list of "fake" intervals that represent each clobber site.
    // We're just doing this because we need a homogeneous list of intervals
    // with clobber sites built-in.
    const markers = try mem.alloc(Interval, call_sites.len);
    defer mem.free(markers);
    for (markers, call_sites) |*m, site| {
        m.* = Interval.empty(site.pos);
        m.is_call = true;
        try order.append(mem, m);
    }

    for (intervals) |*iv| {
        if (iv.split_children.items.len > 0) {
            for (iv.split_children.items) |child| {
                if (child.assigned == null) continue;
                try order.append(mem, child);
            }
        } else {
            // A spilled or never-live value has no register to save.
            if (iv.assigned == null) continue;
            try order.append(mem, iv);
        }
    }

    // Sort all of the intervals by start
    std.mem.sort(*Interval, order.items, {}, struct {
        fn less(_: void, a: *Interval, b: *Interval) bool {
            return startOrder({}, a, b) == .lt;
        }
    }.less);

    // Set up an active set just like in linear scan
    var active: std.ArrayList(*Interval) = .empty;
    defer active.deinit(mem);

    // Markers are swept in ascending start order, so entries land sorted by pos —
    // exactly what `SaveSets.get` binary-searches over.
    var entries: std.ArrayList(SaveSets.Entry) = .empty;
    errdefer entries.deinit(mem);

    for (order.items) |current| {
        const pos = current.start();

        // Expire whatever has ended. An interval sitting in a lifetime hole here
        // has not ended, so it stays; `covers` below skips it at the snapshot.
        var i = active.items.len;
        while (i > 0) {
            i -= 1;
            if (active.items[i].endsBefore(pos)) _ = active.swapRemove(i);
        }

        if (!current.is_call) {
            try active.append(mem, current);
            continue;
        }

        // `current` is one of `markers`, which lines up with `call_sites`.
        const site = call_sites[(@intFromPtr(current) - @intFromPtr(markers.ptr)) / @sizeOf(Interval)];
        var regs: RegSet = 0;
        for (active.items) |it| {
            if (site.def != null and it.instruction_id == site.def.?) continue;
            if (!it.covers(pos)) continue; // in a lifetime hole across the call
            regs |= @as(RegSet, 1) << @intCast(it.assigned.?);
        }
        regs &= site.clobbers;
        // A call that saves nothing needs no entry; `get` returns 0 for a miss.
        if (regs == 0) continue;
        try entries.append(mem, .{ .pos = current.instruction_id, .regs = regs });
    }
    return .{ .entries = try entries.toOwnedSlice(mem) };
}

const testing = std.testing;

/// One interval as `buildIntervals` hands it over: ascending disjoint ranges plus
/// ascending use positions.
const Spec = struct {
    id: usize,
    ranges: []const Interval.Range,
    uses: []const ir.InstructionId = &.{},
};

/// Build an id-indexed interval array from `Spec` literals.
fn fixture(mem: std.mem.Allocator, specs: []const Spec) ![]Interval {
    const intervals = try mem.alloc(Interval, specs.len);
    errdefer mem.free(intervals);
    for (intervals, specs) |*iv, spec| {
        iv.* = Interval.empty(spec.id);
        // Appended directly rather than through addRange: addRange coalesces
        // against the last range assuming the caller is walking blocks backward
        // (buildIntervals reverses at the end), so feeding it ascending ranges
        // would merge v12's lifetime hole away.
        try iv.ranges.appendSlice(mem, spec.ranges);
        for (spec.uses) |pos| try iv.uses.append(mem, .{ .pos = pos });
    }
    return intervals;
}

fn freeFixture(mem: std.mem.Allocator, intervals: []Interval) void {
    for (intervals) |*iv| iv.deinit(mem);
    mem.free(intervals);
}

/// A `RegSet` with the given register bits set — the expected shape of a save.
fn maskOf(regs: []const usize) RegSet {
    var m: RegSet = 0;
    for (regs) |r| m |= @as(RegSet, 1) << @intCast(r);
    return m;
}

/// Like `fixture` but indexed by id (index == instruction_id), with every slot the
/// specs skip left as an empty interval. This is the shape `buildIntervals` returns
/// and the one the call-marker save-set path needs, since it finds a call's result
/// at `intervals[pos]`.
fn idFixture(mem: std.mem.Allocator, len: usize, specs: []const Spec) ![]Interval {
    const intervals = try mem.alloc(Interval, len);
    errdefer mem.free(intervals);
    for (intervals, 0..) |*iv, i| iv.* = Interval.empty(i);
    for (specs) |spec| {
        const iv = &intervals[spec.id];
        try iv.ranges.appendSlice(mem, spec.ranges);
        for (spec.uses) |pos| try iv.uses.append(mem, .{ .pos = pos });
    }
    return intervals;
}

// Ranges and uses mirror the `buildFunc` fixture asserted by "build intervals"
// in function.zig, deliberately in scrambled order so the queue has work to do.
const wimmer_specs = [_]Spec{
    .{ .id = 15, .ranges = &.{.{ .from = 46, .to = 50 }}, .uses = &.{46} },
    .{ .id = 12, .ranges = &.{ .{ .from = 26, .to = 42 }, .{ .from = 50, .to = 52 } }, .uses = &.{ 42, 52 } },
    .{ .id = 10, .ranges = &.{.{ .from = 18, .to = 52 }}, .uses = &.{ 18, 52 } },
    .{ .id = 13, .ranges = &.{.{ .from = 26, .to = 46 }}, .uses = &.{ 34, 42, 46 } },
    .{ .id = 99, .ranges = &.{} }, // never live: must not show up in unhandled
    .{ .id = 14, .ranges = &.{.{ .from = 42, .to = 50 }}, .uses = &.{42} },
    .{ .id = 11, .ranges = &.{.{ .from = 20, .to = 26 }}, .uses = &.{20} },
};

test "nextIntersection walks both range lists" {
    const mem = testing.allocator;
    const intervals = try fixture(mem, &wimmer_specs);
    defer freeFixture(mem, intervals);

    const n_next = &intervals[0]; // v15 [46,50)
    const acc = &intervals[1]; // v12 [26,42) ∪ [50,52)
    const a = &intervals[2]; // v10 [18,52)
    const acc_next = &intervals[5]; // v14 [42,50)

    // `a` spans everything, so it intersects at the other interval's start.
    try testing.expectEqual(26, a.nextIntersection(acc));
    try testing.expectEqual(26, acc.nextIntersection(a));

    // 46 lies inside acc's hole, so this hit comes from the *second* range pair:
    // it exercises the merge walk, not just the first comparison.
    try testing.expectEqual(46, a.nextIntersection(n_next));
    try testing.expectEqual(46, n_next.nextIntersection(a));

    // acc dies at 42 exactly where acc_next is defined. `to` is exclusive, so
    // they abut without intersecting — this is what lets a def reuse an input's
    // register.
    try testing.expectEqual(null, acc.nextIntersection(acc_next));
    try testing.expectEqual(null, acc_next.nextIntersection(acc));

    // n_next [46,50) fits entirely in acc's hole [42,50).
    try testing.expectEqual(null, acc.nextIntersection(n_next));
    try testing.expectEqual(null, n_next.nextIntersection(acc));
}

test "unhandled pops in increasing start order" {
    const mem = testing.allocator;
    const intervals = try fixture(mem, &wimmer_specs);
    defer freeFixture(mem, intervals);

    var unhandled = try buildUnhandled(mem, intervals);
    defer unhandled.deinit(mem);

    // The empty interval was skipped.
    try testing.expectEqual(wimmer_specs.len - 1, unhandled.count());

    var got: std.ArrayList(usize) = .empty;
    defer got.deinit(mem);
    var prev: u64 = 0;
    while (unhandled.pop()) |iv| {
        try testing.expect(iv.start() >= prev); // never walks backwards
        prev = iv.start();
        try got.append(mem, iv.instruction_id);
    }
    // v12 before v13 is the id tiebreak: both start at 26.
    try testing.expectEqualSlices(usize, &.{ 10, 11, 12, 13, 14, 15 }, got.items);
}

test "unhandled keeps order when a split child is pushed mid-scan" {
    const mem = testing.allocator;
    const intervals = try fixture(mem, &wimmer_specs);
    defer freeFixture(mem, intervals);

    var unhandled = try buildUnhandled(mem, intervals);
    defer unhandled.deinit(mem);

    // Stand-in for a split child: v10 (live 18..52) split at 44, which is past
    // the current position but before v15's start.
    var child = Interval.empty(10);
    defer child.deinit(mem);
    try child.ranges.append(mem, .{ .from = 44, .to = 52 });

    var got: std.ArrayList(u64) = .empty;
    defer got.deinit(mem);
    var pushed = false;
    while (unhandled.pop()) |iv| {
        try got.append(mem, iv.start());
        if (!pushed and iv.start() == 42) {
            try unhandled.push(mem, &child);
            pushed = true;
        }
    }
    try testing.expect(pushed);
    // 44 lands between 42 and 46 rather than at the end.
    try testing.expectEqualSlices(u64, &.{ 18, 20, 26, 26, 42, 44, 46 }, got.items);
}

/// The one property the whole allocator exists to guarantee: two intervals that
/// are ever live at the same position never hold the same register. Intervals
/// sharing a register across each other's lifetime holes are fine, and expected.
fn expectNoConflicts(intervals: []Interval, fixed: []const Interval) !void {
    for (intervals, 0..) |*a, i| {
        const a_reg = a.assigned orelse continue;
        if (a_reg < fixed.len) {
            if (a.nextIntersection(&fixed[a_reg])) |pos| {
                std.debug.print("v{d} conflicts with fixed r{d} at {d}\n", .{
                    a.instruction_id, a_reg, pos,
                });
                return error.RegisterConflict;
            }
        }
        for (intervals[i + 1 ..]) |*b| {
            const b_reg = b.assigned orelse continue;
            if (a_reg != b_reg) continue;
            if (a.nextIntersection(b)) |pos| {
                std.debug.print("v{d} and v{d} both hold r{d} at {d}\n", .{
                    a.instruction_id, b.instruction_id, a_reg, pos,
                });
                return error.RegisterConflict;
            }
        }
    }
}

fn fixedFixture(mem: std.mem.Allocator, num_regs: usize, specs: []const Spec) ![]Interval {
    const fixed = try mem.alloc(Interval, num_regs);
    errdefer freeFixture(mem, fixed);
    for (fixed, 0..) |*iv, r| {
        iv.* = Interval.empty(r);
        iv.assigned = r;
    }
    for (specs) |spec| {
        try fixed[spec.id].ranges.appendSlice(mem, spec.ranges);
    }
    return fixed;
}

test "linearScan assigns a register to every interval when pressure fits" {
    const mem = testing.allocator;
    const intervals = try fixture(mem, &wimmer_specs);
    defer freeFixture(mem, intervals);

    // Three is the peak pressure: {a,acc,n} at 26, {a,n,acc_next} at 42,
    // {a,acc_next,n_next} at 46, {a,acc,n_next} at 50.
    const spills = try linearScan(mem, intervals, &.{}, 3);

    for (intervals) |*iv| {
        if (iv.ranges.items.len == 0) {
            // Never live, so never queued and never touched.
            try testing.expectEqual(null, iv.assigned);
            try testing.expectEqual(.unhandled, iv.state);
            continue;
        }
        try testing.expect(iv.assigned != null);
        try testing.expectEqual(null, iv.spill_slot);
    }
    try testing.expectEqual(0, spills);
    try expectNoConflicts(intervals, &.{});
}

test "linearScan packs into the peak live count, not into num_regs" {
    const mem = testing.allocator;
    const intervals = try fixture(mem, &wimmer_specs);
    defer freeFixture(mem, intervals);

    // Far more registers than the fixture can use, so nothing spills and the only
    // question left is how *many* get touched. That number matters even though the
    // register count is fixed: it is how many registers a prologue has to preserve.
    const spills = try linearScan(mem, intervals, &.{}, 16);
    // Nothing spills at 16 registers, so no slots are handed out.
    try testing.expectEqual(0, spills);

    var width: usize = 0;
    for (intervals) |*iv| {
        try testing.expectEqual(null, iv.spill_slot);
        if (iv.assigned) |reg| width = @max(width, reg + 1);
    }

    // Peak pressure is 3 ({a,acc,n} at 26), and allocation comes out exactly that
    // wide rather than sprawling across the 16 on offer.
    try testing.expectEqual(3, width);
}

test "linearScan spills the blocker whose next use is furthest away" {
    const mem = testing.allocator;
    const intervals = try fixture(mem, &wimmer_specs);
    defer freeFixture(mem, intervals);

    // One register short of the peak, so Figure 5 has to run.
    const spills = try linearScan(mem, intervals, &.{}, 2);

    const a = &intervals[2]; // v10 [18,52), read at 18 and 52

    // At 26 `n` needs a register and both are held: `acc` is read again at 42,
    // `a` not until 52. Figure 5 evicts the one needed last.
    try testing.expectEqual(null, a.assigned);
    try testing.expectEqual(0, a.spill_slot);
    try testing.expectEqual(.handled, a.state);

    // And only that one — freeing a single register is enough for the rest, which
    // then fit by sharing across `acc`'s hole.
    var spilled: usize = 0;
    for (intervals) |*iv| {
        if (iv.spill_slot != null) spilled += 1;
    }
    try testing.expectEqual(1, spilled);
    // The returned count matches the spilled intervals found by scanning.
    try testing.expectEqual(spilled, spills);

    try expectNoConflicts(intervals, &.{});
}

test "linearScan evicts an inactive blocker that overlaps current" {
    const mem = testing.allocator;
    // Two registers. `a` takes r0 at 10 and holds it throughout. `hole` takes r1,
    // then goes inactive over [16,40) — so at 18 r1 looks free for a while, and
    // Figure 4 fails only because `c` outlives that window. Figure 5 then ranks r1
    // above r0 (next read at 50 versus 20) and the blocker it has to evict is
    // sitting in `inactive`, not `active`.
    const intervals = try fixture(mem, &.{
        .{ .id = 1, .ranges = &.{.{ .from = 10, .to = 100 }}, .uses = &.{ 10, 20 } },
        .{ .id = 2, .ranges = &.{ .{ .from = 12, .to = 16 }, .{ .from = 40, .to = 60 } }, .uses = &.{ 12, 50 } },
        .{ .id = 3, .ranges = &.{.{ .from = 18, .to = 50 }}, .uses = &.{18} },
    });
    defer freeFixture(mem, intervals);

    const spills = try linearScan(mem, intervals, &.{}, 2);

    const a = &intervals[0];
    const hole = &intervals[1];
    const c = &intervals[2];

    try testing.expectEqual(0, a.assigned);
    try testing.expectEqual(null, a.spill_slot);

    try testing.expectEqual(null, hole.assigned);
    try testing.expectEqual(0, hole.spill_slot);
    try testing.expectEqual(.handled, hole.state);

    // `c` gets the register that was taken away, not the one `a` is holding.
    try testing.expectEqual(1, c.assigned);

    // Only the evicted blocker `hole` spills.
    try testing.expectEqual(1, spills);

    try expectNoConflicts(intervals, &.{});
}

test "linearScan spills current when every blocker is needed sooner" {
    const mem = testing.allocator;
    // One register, two overlapping intervals. `x` holds it from 18 and is read
    // again at 30; `y` goes live at 26 but is not read until 58. Evicting `x`
    // would buy nothing, so Figure 5 takes its other branch and leaves `y` in
    // memory instead.
    const intervals = try fixture(mem, &.{
        .{ .id = 1, .ranges = &.{.{ .from = 18, .to = 60 }}, .uses = &.{ 18, 30 } },
        .{ .id = 2, .ranges = &.{.{ .from = 26, .to = 60 }}, .uses = &.{58} },
    });
    defer freeFixture(mem, intervals);

    const spills = try linearScan(mem, intervals, &.{}, 1);

    const x = &intervals[0];
    const y = &intervals[1];

    try testing.expectEqual(0, x.assigned);
    try testing.expectEqual(null, x.spill_slot);

    try testing.expectEqual(null, y.assigned);
    try testing.expectEqual(0, y.spill_slot);
    try testing.expectEqual(.handled, y.state);

    // Only `y` spills.
    try testing.expectEqual(1, spills);
}

test "linearScan steers intervals around fixed clobbers and packs short ones ahead of them" {
    const mem = testing.allocator;
    // r0 and r1 are clobbered at [20, 21) (a 2-arg leaf call).
    // `long` spans the clobber (even with a hint for r0) and must take r2.
    // `short` finishes before 20 and should pack into r0 (`minFullReg`) rather
    // than consuming an unclobbered register like r3.
    const fixed = try fixedFixture(mem, 4, &.{
        .{ .id = 0, .ranges = &.{.{ .from = 20, .to = 21 }} },
        .{ .id = 1, .ranges = &.{.{ .from = 20, .to = 21 }} },
    });
    defer freeFixture(mem, fixed);

    const intervals = try fixture(mem, &.{
        .{ .id = 1, .ranges = &.{.{ .from = 4, .to = 30 }}, .uses = &.{ 4, 28 } },
        .{ .id = 2, .ranges = &.{.{ .from = 6, .to = 14 }}, .uses = &.{ 6, 12 } },
        .{ .id = 3, .ranges = &.{ .{ .from = 8, .to = 16 }, .{ .from = 24, .to = 30 } }, .uses = &.{ 8, 28 } },
    });
    defer freeFixture(mem, intervals);
    intervals[0].hint = 0;

    const spills = try linearScan(mem, intervals, fixed, 4);

    try testing.expectEqual(0, spills);
    try testing.expectEqual(2, intervals[0].assigned);
    // `short` packs into r0 (free until 20) instead of burning r3.
    try testing.expectEqual(0, intervals[1].assigned);
    // `hole` has a lifetime hole across [20, 21), so it can share r1 with the clobber.
    try testing.expectEqual(1, intervals[2].assigned);
    try expectNoConflicts(intervals, fixed);
}

test "linearScan excludes active fixed intervals and never evicts fixed blockers" {
    const mem = testing.allocator;
    // Two registers. r0 has a fixed clobber at [10, 11) and [20, 21).
    // `a` starts at 10 while r0 is active-fixed, so it takes r1.
    // `b` starts at 12 and spans [20, 21) on r0 while `a` holds r1 (next use 30).
    // `b` (first use 12) cannot take r0 (fixed clobber at 20), so it evicts `a`
    // from r1 instead of trying to evict fixed r0.
    const fixed = try fixedFixture(mem, 2, &.{
        .{ .id = 0, .ranges = &.{ .{ .from = 10, .to = 11 }, .{ .from = 20, .to = 21 } } },
    });
    defer freeFixture(mem, fixed);

    const intervals = try fixture(mem, &.{
        .{ .id = 1, .ranges = &.{.{ .from = 10, .to = 40 }}, .uses = &.{ 10, 30 } },
        .{ .id = 2, .ranges = &.{.{ .from = 12, .to = 26 }}, .uses = &.{ 12, 24 } },
    });
    defer freeFixture(mem, intervals);

    const spills = try linearScan(mem, intervals, fixed, 2);

    try testing.expectEqual(1, spills);
    try testing.expectEqual(null, intervals[0].assigned);
    try testing.expectEqual(0, intervals[0].spill_slot);
    try testing.expectEqual(1, intervals[1].assigned);
    try expectNoConflicts(intervals, fixed);
}

test "linearScan spills current when every register has a fixed clobber in its range" {
    const mem = testing.allocator;
    const fixed = try fixedFixture(mem, 2, &.{
        .{ .id = 0, .ranges = &.{.{ .from = 14, .to = 15 }} },
        .{ .id = 1, .ranges = &.{.{ .from = 14, .to = 15 }} },
    });
    defer freeFixture(mem, fixed);

    const intervals = try fixture(mem, &.{
        .{ .id = 1, .ranges = &.{.{ .from = 4, .to = 20 }}, .uses = &.{ 4, 18 } },
    });
    defer freeFixture(mem, intervals);

    const spills = try linearScan(mem, intervals, fixed, 2);

    try testing.expectEqual(1, spills);
    try testing.expectEqual(null, intervals[0].assigned);
    try testing.expectEqual(0, intervals[0].spill_slot);
    try expectNoConflicts(intervals, fixed);
}

test "computeSaves keeps the values live across a call, dropping the dying arg and result" {
    const mem = testing.allocator;
    // Call at 4. `across` spans it; `arg` is last used *at* it (range ends
    // exclusive, so dead by 4); `live_in` starts exactly at the call without being
    // its result — a value live into a block whose first instruction is the call,
    // the case the marker's sort-last ordering exists to catch; `result` is the
    // call's own output.
    const intervals = try idFixture(mem, 5, &.{
        .{ .id = 0, .ranges = &.{.{ .from = 0, .to = 20 }}, .uses = &.{ 0, 15 } }, // across
        .{ .id = 1, .ranges = &.{.{ .from = 1, .to = 4 }}, .uses = &.{1} }, // dies at 4
        .{ .id = 2, .ranges = &.{.{ .from = 4, .to = 10 }}, .uses = &.{ 4, 9 } }, // live-in at 4
        .{ .id = 4, .ranges = &.{.{ .from = 4, .to = 7 }}, .uses = &.{6} }, // result
    });
    defer freeFixture(mem, intervals);

    _ = try linearScan(mem, intervals, &.{}, 8);
    const saves = try computeSaves(mem, intervals, &.{.{ .pos = 4, .clobbers = all_regs, .def = 4 }});
    defer saves.deinit(mem);

    // Exactly {across, live_in}: both are live across the call, the arg and the
    // result are not. Asserted on the registers the scan actually handed them so
    // the test does not pin a particular allocation.
    try testing.expectEqual(1, saves.entries.len);
    try testing.expectEqual(maskOf(&.{ intervals[0].assigned.?, intervals[2].assigned.? }), saves.get(4));
}

test "computeSaves drops a value spilled across the call" {
    const mem = testing.allocator;
    // One register, two values both spanning the call at 6. `keep` is read again
    // right away and holds the register; `evict` is not read until 25, so Figure 5
    // spills it — and a spilled value has no register to save whether it is live
    // across the call or not. The call has no result, so `intervals[6]` is empty.
    const intervals = try idFixture(mem, 7, &.{
        .{ .id = 0, .ranges = &.{.{ .from = 0, .to = 30 }}, .uses = &.{ 0, 25 } }, // evict
        .{ .id = 1, .ranges = &.{.{ .from = 2, .to = 30 }}, .uses = &.{ 2, 4 } }, // keep
    });
    defer freeFixture(mem, intervals);

    _ = try linearScan(mem, intervals, &.{}, 1);
    const saves = try computeSaves(mem, intervals, &.{.{ .pos = 6, .clobbers = all_regs }});
    defer saves.deinit(mem);

    const evict = &intervals[0];
    const keep = &intervals[1];
    try testing.expectEqual(null, evict.assigned);
    try testing.expect(evict.spill_slot != null);
    try testing.expectEqual(0, keep.assigned);

    try testing.expectEqual(1, saves.entries.len);
    // Only the value in a register; the spilled one is absent.
    try testing.expectEqual(maskOf(&.{0}), saves.get(6));
}

test "computeSaves drops a value in a lifetime hole across the call" {
    const mem = testing.allocator;
    // `hole` holds a register but is dead across the call at 8 — it lives [2,6)
    // then [12,20), and 8 sits in the gap. It must not be saved there. `live`
    // spans the call and must be.
    const intervals = try idFixture(mem, 9, &.{
        .{ .id = 0, .ranges = &.{ .{ .from = 2, .to = 6 }, .{ .from = 12, .to = 20 } }, .uses = &.{ 2, 12 } }, // hole
        .{ .id = 1, .ranges = &.{.{ .from = 3, .to = 20 }}, .uses = &.{ 3, 19 } }, // live across
    });
    defer freeFixture(mem, intervals);

    _ = try linearScan(mem, intervals, &.{}, 8);
    const saves = try computeSaves(mem, intervals, &.{.{ .pos = 8, .clobbers = all_regs }});
    defer saves.deinit(mem);

    try testing.expectEqual(1, saves.entries.len);
    try testing.expectEqual(maskOf(&.{intervals[1].assigned.?}), saves.get(8));
}

test "computeSaves saves only what a leaf call clobbers" {
    const mem = testing.allocator;
    // Two values span the call at 6, but the call overwrites only one of their
    // registers, so only that one is saved.
    const intervals = try idFixture(mem, 7, &.{
        .{ .id = 0, .ranges = &.{.{ .from = 0, .to = 20 }}, .uses = &.{ 0, 15 } },
        .{ .id = 1, .ranges = &.{.{ .from = 1, .to = 20 }}, .uses = &.{ 1, 15 } },
    });
    defer freeFixture(mem, intervals);

    _ = try linearScan(mem, intervals, &.{}, 8);
    const clobbered = maskOf(&.{intervals[1].assigned.?});
    const saves = try computeSaves(mem, intervals, &.{.{ .pos = 6, .clobbers = clobbered }});
    defer saves.deinit(mem);

    try testing.expectEqual(clobbered, saves.get(6));
}

test "Interval.split partitions ranges and uses and keeps split_children sorted" {
    const mem = testing.allocator;
    const intervals = try fixture(mem, &.{
        .{ .id = 1, .ranges = &.{ .{ .from = 4, .to = 14 }, .{ .from = 20, .to = 30 } }, .uses = &.{ 4, 10, 22, 28 } },
    });
    defer freeFixture(mem, intervals);

    const parent = &intervals[0];
    // Split in the middle of the second range first, then split the first range:
    // split_children must stay sorted by start().
    const tail = try parent.split(mem, 25);
    defer {
        tail.deinit(mem);
        mem.destroy(tail);
    }
    const mid = try parent.split(mem, 9);
    defer {
        mid.deinit(mem);
        mem.destroy(mid);
    }

    try testing.expectEqual(3, parent.split_children.items.len);
    try testing.expectEqual(parent, parent.split_children.items[0]);
    try testing.expectEqual(mid, parent.split_children.items[1]);
    try testing.expectEqual(tail, parent.split_children.items[2]);

    try testing.expectEqual(4, parent.start());
    try testing.expectEqual(9, parent.end());
    try testing.expectEqual(9, mid.start());
    try testing.expectEqual(25, mid.end());
    try testing.expectEqual(25, tail.start());
    try testing.expectEqual(30, tail.end());

    try testing.expectEqual(parent, parent.childAt(4, .def));
    try testing.expectEqual(mid, parent.childAt(10, .use));
    try testing.expectEqual(mid, parent.childAt(22, .use));
    try testing.expectEqual(tail, parent.childAt(28, .use));
    try testing.expectEqual(tail, parent.childAt(30, .use));
}

fn expectValidSplitAllocation(mem: std.mem.Allocator, intervals: []Interval, fixed: []const Interval) !void {
    var pieces: std.ArrayList(*Interval) = .empty;
    defer pieces.deinit(mem);

    for (intervals) |*iv| {
        if (iv.ranges.items.len == 0) continue;
        if (iv.split_children.items.len == 0) {
            try testing.expect((iv.assigned != null) != (iv.spill_slot != null));
            try pieces.append(mem, iv);
            continue;
        }
        try testing.expectEqual(iv, iv.split_children.items[0]);
        var prev_end: u64 = 0;
        var seen_slot: ?u64 = null;
        for (iv.split_children.items, 0..) |c, idx| {
            try testing.expectEqual(iv, c.splitParent());
            try testing.expect(c.ranges.items.len > 0);
            if (idx > 0) try testing.expect(c.start() >= prev_end);
            prev_end = c.end();
            try testing.expect((c.assigned != null) != (c.spill_slot != null));
            if (c.spill_slot) |s| {
                if (seen_slot) |prev_s| {
                    try testing.expectEqual(prev_s, s);
                } else {
                    seen_slot = s;
                }
            }
            try pieces.append(mem, c);
        }
    }

    for (pieces.items, 0..) |a, i| {
        const a_reg = a.assigned orelse continue;
        if (a_reg < fixed.len) {
            if (a.nextIntersection(&fixed[a_reg])) |pos| {
                std.debug.print("v{d} [{d},{d}) conflicts with fixed r{d} at {d}\n", .{
                    a.instruction_id, a.start(), a.end(), a_reg, pos,
                });
                return error.RegisterConflict;
            }
        }
        for (pieces.items[i + 1 ..]) |b| {
            const b_reg = b.assigned orelse continue;
            if (a_reg != b_reg) continue;
            if (a.nextIntersection(b)) |pos| {
                std.debug.print("v{d} [{d},{d}) and v{d} [{d},{d}) both hold r{d} at {d}\n", .{
                    a.instruction_id, a.start(), a.end(), b.instruction_id, b.start(), b.end(), a_reg, pos,
                });
                return error.RegisterConflict;
            }
        }
    }
}

test "linearScanSplit assigns a partial free register and splits before intersection" {
    const mem = testing.allocator;
    // Wimmer Figure 3b: `a` holds r0 throughout; `hole` holds r1 [4, 8) and [20, 30).
    // `c` [10, 28) takes r1 up to 19 and splits instead of spilling immediately.
    const intervals = try fixture(mem, &.{
        .{ .id = 1, .ranges = &.{.{ .from = 2, .to = 32 }}, .uses = &.{ 2, 12, 22, 30 } },
        .{ .id = 2, .ranges = &.{ .{ .from = 4, .to = 8 }, .{ .from = 20, .to = 30 } }, .uses = &.{ 4, 22, 28 } },
        .{ .id = 3, .ranges = &.{.{ .from = 10, .to = 28 }}, .uses = &.{ 10, 14, 26 } },
    });
    defer freeFixture(mem, intervals);

    var res = try linearScanSplit(mem, intervals, &.{}, &.{}, 2);
    defer res.deinit(mem);

    const c = &intervals[2];
    try testing.expect(c.split_children.items.len >= 2);
    try testing.expectEqual(1, c.assigned);
    try testing.expect(c.end() <= 20);
    try testing.expect(c.split_children.items[1].insert_move_when_activated);
    try expectValidSplitAllocation(mem, intervals, &.{});
}

test "linearScanSplit splits around fixed clobbers and reuses one canonical spill slot" {
    const mem = testing.allocator;
    // Two clobbers across all registers force `v` to spill twice and reload after each;
    // both spilled children must share spill slot 0.
    const fixed = try fixedFixture(mem, 1, &.{
        .{ .id = 0, .ranges = &.{ .{ .from = 10, .to = 11 }, .{ .from = 24, .to = 25 } } },
    });
    defer freeFixture(mem, fixed);

    const intervals = try fixture(mem, &.{
        .{ .id = 1, .ranges = &.{.{ .from = 4, .to = 34 }}, .uses = &.{ 4, 16, 30 } },
    });
    defer freeFixture(mem, intervals);

    var res = try linearScanSplit(mem, intervals, fixed, &.{}, 1);
    defer res.deinit(mem);

    const v = &intervals[0];
    try testing.expectEqual(1, res.spill_slots);
    try testing.expectEqual(0, v.childAt(10, .def).spill_slot);
    try testing.expectEqual(0, v.childAt(24, .def).spill_slot);
    try testing.expectEqual(0, v.childAt(16, .use).assigned);
    try testing.expectEqual(0, v.childAt(30, .use).assigned);
    try expectValidSplitAllocation(mem, intervals, fixed);
}

test "linearScanSplit splits evicted active and inactive blockers, and spills current on near blockers" {
    const mem = testing.allocator;
    // Active eviction + reload (Figure 6a): `x` [4, 30) evicted by `y` [12, 20) on 1 reg.
    {
        const intervals = try fixture(mem, &.{
            .{ .id = 1, .ranges = &.{.{ .from = 4, .to = 30 }}, .uses = &.{ 4, 28 } },
            .{ .id = 2, .ranges = &.{.{ .from = 12, .to = 20 }}, .uses = &.{ 12, 18 } },
        });
        defer freeFixture(mem, intervals);

        var res = try linearScanSplit(mem, intervals, &.{}, &.{}, 1);
        defer res.deinit(mem);

        try testing.expectEqual(1, res.spill_slots);
        try testing.expectEqual(0, intervals[1].assigned);
        try testing.expectEqual(0, intervals[0].childAt(4, .use).assigned);
        try testing.expectEqual(0, intervals[0].childAt(12, .def).spill_slot);
        try testing.expectEqual(0, intervals[0].childAt(28, .use).assigned);
        try expectValidSplitAllocation(mem, intervals, &.{});
    }

    // Spill current + reload (Figure 6b): `y` isn't used until 26, after `x`'s use at 14.
    {
        const intervals = try fixture(mem, &.{
            .{ .id = 1, .ranges = &.{.{ .from = 4, .to = 22 }}, .uses = &.{ 4, 14, 20 } },
            .{ .id = 2, .ranges = &.{.{ .from = 10, .to = 30 }}, .uses = &.{ 26, 28 } },
        });
        defer freeFixture(mem, intervals);

        var res = try linearScanSplit(mem, intervals, &.{}, &.{}, 1);
        defer res.deinit(mem);

        try testing.expectEqual(1, res.spill_slots);
        try testing.expectEqual(0, intervals[0].assigned);
        try testing.expectEqual(0, intervals[1].childAt(12, .def).spill_slot);
        try testing.expectEqual(0, intervals[1].childAt(26, .use).assigned);
        try expectValidSplitAllocation(mem, intervals, &.{});
    }

    // Inactive eviction in hole: `hole` splits in [8, 11) and takes r0 at 11 with zero spills.
    {
        const intervals = try fixture(mem, &.{
            .{ .id = 1, .ranges = &.{.{ .from = 2, .to = 11 }}, .uses = &.{ 2, 10 } },
            .{ .id = 2, .ranges = &.{ .{ .from = 4, .to = 8 }, .{ .from = 11, .to = 30 } }, .uses = &.{ 4, 26 } },
            .{ .id = 3, .ranges = &.{.{ .from = 10, .to = 28 }}, .uses = &.{ 10, 26 } },
        });
        defer freeFixture(mem, intervals);

        var res = try linearScanSplit(mem, intervals, &.{}, &.{}, 2);
        defer res.deinit(mem);

        try testing.expectEqual(0, res.spill_slots);
        try testing.expectEqual(2, intervals[1].split_children.items.len);
        try testing.expectEqual(1, intervals[1].childAt(4, .use).assigned);
        try testing.expectEqual(0, intervals[1].childAt(26, .use).assigned);
        try testing.expect(!intervals[1].split_children.items[1].insert_move_when_activated);
        try expectValidSplitAllocation(mem, intervals, &.{});
    }

    // Evict blocker then split current before fixed clobber (Figure 5 closing check).
    {
        const fixed = try fixedFixture(mem, 1, &.{
            .{ .id = 0, .ranges = &.{.{ .from = 20, .to = 21 }} },
        });
        defer freeFixture(mem, fixed);

        const intervals = try fixture(mem, &.{
            .{ .id = 1, .ranges = &.{.{ .from = 4, .to = 19 }}, .uses = &.{ 4, 18 } },
            .{ .id = 2, .ranges = &.{.{ .from = 10, .to = 28 }}, .uses = &.{ 10, 26 } },
        });
        defer freeFixture(mem, intervals);

        var res = try linearScanSplit(mem, intervals, fixed, &.{}, 1);
        defer res.deinit(mem);

        try testing.expectEqual(0, intervals[1].childAt(10, .use).assigned);
        try testing.expect(intervals[1].childAt(20, .def).spill_slot != null);
        try testing.expectEqual(0, intervals[1].childAt(26, .use).assigned);
        try expectValidSplitAllocation(mem, intervals, fixed);
    }
}

test "computeSaves respects split children and skips spilled segments" {
    const mem = testing.allocator;
    const intervals = try idFixture(mem, 3, &.{
        .{ .id = 0, .ranges = &.{.{ .from = 4, .to = 32 }}, .uses = &.{ 4, 26, 30 } },
        .{ .id = 1, .ranges = &.{.{ .from = 12, .to = 20 }}, .uses = &.{ 12, 18 } },
    });
    defer freeFixture(mem, intervals);

    var res = try linearScanSplit(mem, intervals, &.{}, &.{}, 1);
    defer res.deinit(mem);

    const saves = try computeSaves(mem, intervals, &.{
        .{ .pos = 16, .clobbers = all_regs },
        .{ .pos = 28, .clobbers = all_regs },
    });
    defer saves.deinit(mem);

    try testing.expectEqual(maskOf(&.{0}), saves.get(16));
    try testing.expectEqual(maskOf(&.{0}), saves.get(28));
}

test "linearScanSplit moves split positions to block boundaries and out of loops" {
    const mem = testing.allocator;
    // Wimmer Figure 7: B0 [0, 10) depth 0, B1 [10, 26) depth 1 (loop), B2 [26, 36) depth 0.
    // `x` is defined in B0 and next used in B2; `y` evicts `x` inside loop B1.
    // Optimal split position hoists the spill to boundary 10 and reload to boundary 26.
    const blocks = [_]BlockBounds{
        .{ .from = 0, .to = 10, .loop_depth = 0 },
        .{ .from = 10, .to = 26, .loop_depth = 1 },
        .{ .from = 26, .to = 36, .loop_depth = 0 },
    };
    const intervals = try fixture(mem, &.{
        .{ .id = 1, .ranges = &.{.{ .from = 4, .to = 32 }}, .uses = &.{ 4, 30 } },
        .{ .id = 2, .ranges = &.{.{ .from = 16, .to = 24 }}, .uses = &.{ 16, 22 } },
    });
    defer freeFixture(mem, intervals);

    var res = try linearScanSplit(mem, intervals, &.{}, &blocks, 1);
    defer res.deinit(mem);

    const x = &intervals[0];
    try testing.expectEqual(1, res.spill_slots);
    try testing.expectEqual(3, x.split_children.items.len);
    try testing.expectEqual(10, x.split_children.items[0].end());
    try testing.expectEqual(10, x.split_children.items[1].start());
    try testing.expectEqual(26, x.split_children.items[1].end());
    try testing.expectEqual(26, x.split_children.items[2].start());
    try testing.expect(!x.split_children.items[1].insert_move_when_activated);
    try testing.expect(!x.split_children.items[2].insert_move_when_activated);
    try expectValidSplitAllocation(mem, intervals, &.{});
}
