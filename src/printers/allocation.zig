const std = @import("std");
const function_mod = @import("../frontend/function.zig");
const Function = function_mod.Function;
const regalloc = @import("../backends/regalloc.zig");
const lir = @import("../backends/vm/lir.zig");
const VLirFunction = lir.VLirFunction;
const live_ranges = @import("live_ranges.zig");

const Row = live_ranges.Row;
const buildRows = live_ranges.buildRows;
const idLen = live_ranges.idLen;
const writeSpaces = live_ranges.writeSpaces;
const writeRightJustified = live_ranges.writeRightJustified;

/// Runs `linearScan` over the function's intervals and dumps the result: a summary
/// of how much of the register file and stack got used, the per-value assignments,
/// then the ascii CFG with a **register-file grid** down the left margin — one
/// column per register, each cell naming the value that occupies it on that line.
///
/// The grid is the point. `--live-ranges` shows one column per *value*, which tells
/// you about pressure; this shows one column per *register*, which tells you what
/// the allocator did with it. Reuse of a register across a lifetime hole shows up as
/// two different ids in one column, and a genuine conflict shows up as `!`.
///
/// `num_regs` is the allocatable count, and it is worth sweeping. Large enough and
/// nothing spills, so you see pure packing; small enough and `ALLOCATEBLOCKEDREG`
/// runs and you see which values it decides to evict.
///
/// **This grid and `--live-ranges` disagree at range boundaries, on purpose.** An
/// operand read at position p has its range end at p *exclusive*, so that p's own
/// output can reuse the register — that is what lets `i46 v46 = call v26, ...` put
/// v46 in the register v26 just vacated. `--live-ranges` prints its `v` end marker
/// on p's row anyway, since for reading pressure off the page you want the marker on
/// the last line that mentions the value. This printer uses the allocator's own
/// exclusive test instead, because here the boundary is the interesting part: a
/// register really is free at p, and printing it as occupied would hide every reuse
/// and make `!` unreliable. The visible consequence is that the row for a value's
/// last use shows its register as already belonging to something else — e.g.
/// `i34 brif v32` leaves v32's column blank.
/// Children follow the root, depth-first — see `ascii.print`. Each function is
/// allocated separately, which is the point: `num_regs` is a per-function budget, so a
/// method body that spills while its caller does not is exactly what you want to see.
pub fn print(cfg: *Function, mem: std.mem.Allocator, num_regs: usize, w: *std.Io.Writer) !void {
    try w.print("function %{s}()\n", .{cfg.getName()});
    try printOne(cfg, mem, num_regs, w);

    for (cfg.children) |child| {
        try w.print("\n", .{});
        try print(child, mem, num_regs, w);
    }
}

fn printOne(cfg: *Function, mem: std.mem.Allocator, num_regs: usize, w: *std.Io.Writer) !void {
    try cfg.dropGuards();
    try cfg.duplicateReturns();

    var vlir = try VLirFunction.fromHir(mem, cfg);
    defer vlir.deinit(mem);

    var liveness = try vlir.analyze(mem);
    defer liveness.deinit(mem);

    var built = try vlir.buildIntervals(mem, &liveness);
    defer built.deinit(mem);
    const intervals = built.intervals;

    const bounds = try vlir.blockBounds(mem);
    defer mem.free(bounds);

    var scan = try regalloc.linearScan(mem, intervals, built.fixed, bounds, num_regs);
    defer scan.deinit(mem);
    const slots = scan.spill_slots;

    // Registers actually touched, which is what a prologue would have to preserve.
    // A number a function's metadata would carry.
    var width: usize = 0;
    for (intervals) |*iv| {
        if (iv.split_children.items.len > 0) {
            for (iv.split_children.items) |c| {
                if (c.assigned) |reg| width = @max(width, reg + 1);
            }
        } else if (iv.assigned) |reg| {
            width = @max(width, reg + 1);
        }
    }
    for (built.fixed[0..@min(built.fixed.len, num_regs)], 0..) |iv, r| {
        if (iv.ranges.items.len > 0) width = @max(width, r + 1);
    }

    try w.print("allocation: {d} of {d} registers used, {d} spill slot(s)\n\n", .{ width, num_regs, slots });

    for (built.fixed[0..@min(built.fixed.len, num_regs)], 0..) |iv, r| {
        if (iv.ranges.items.len == 0) continue;
        try w.print("  fixed r{d}", .{r});
        for (iv.ranges.items, 0..) |rg, k| {
            try w.print("{s} {{{d}, {d}}}", .{ if (k == 0) "  " else ",", rg.from, rg.to });
        }
        try w.print("\n", .{});
    }

    for (intervals) |*iv| {
        if (iv.ranges.items.len == 0) continue;
        if (iv.split_children.items.len > 0) {
            for (iv.split_children.items) |c| try printInterval(c, w);
        } else {
            try printInterval(iv, w);
        }
    }

    if (width == 0) return; // nothing got a register; the grid would be empty
    try w.print("\nregister file: value in each register, ! if two values collide\n\n", .{});

    var rows = try buildRows(&vlir, mem);
    defer rows.deinit(mem);

    // Width of the `iN` instruction-number column in the disasm.
    const num_w = 1 + idLen(vlir.insn_count);

    // Columns must fit both the widest value id and the widest `rN` header.
    var col_w = 1 + idLen(width - 1);
    for (intervals) |*iv| {
        if (iv.split_children.items.len > 0) {
            for (iv.split_children.items) |c| {
                if (c.assigned != null) col_w = @max(col_w, idLen(c.instruction_id));
            }
        } else if (iv.assigned != null) {
            col_w = @max(col_w, idLen(iv.instruction_id));
        }
    }

    // Header row: register names on top of each column.
    for (0..width) |r| {
        var buf: [24]u8 = undefined;
        const s = std.fmt.bufPrint(&buf, "r{d}", .{r}) catch unreachable;
        try writeRightJustified(w, s, col_w);
        try w.print(" ", .{});
    }
    try w.print("|\n", .{});

    const grid_w = width * (col_w + 1);
    const label_indent = num_w + 1;

    try writeSpaces(w, grid_w);
    try w.print("| ", .{});
    try writeSpaces(w, label_indent);
    try w.print("function %{s}() {{\n", .{cfg.getName()});

    for (rows.items) |row| {
        for (0..width) |r| {
            // `Interval.covers` is exclusive in `to`, matching what the allocator
            // itself used to decide these assignments. So a register passed from a
            // value dying at position p to a value defined at p reads as two ids in
            // consecutive rows, and anything printing `!` is a real conflict rather
            // than an off-by-one at a boundary.
            var occupant: ?u64 = null;
            var fixed_busy = false;
            var collision = false;
            if (r < built.fixed.len and built.fixed[r].covers(row.pos)) {
                fixed_busy = true;
            }
            for (intervals) |*iv| {
                if (iv.split_children.items.len > 0) {
                    for (iv.split_children.items) |c| {
                        if (c.assigned != r or !c.covers(row.pos)) continue;
                        if (occupant != null or fixed_busy) collision = true;
                        occupant = c.instruction_id;
                    }
                } else {
                    if (iv.assigned != r or !iv.covers(row.pos)) continue;
                    if (occupant != null or fixed_busy) collision = true;
                    occupant = iv.instruction_id;
                }
            }

            var buf: [24]u8 = undefined;
            const cell: []const u8 = if (collision)
                "!"
            else if (fixed_busy)
                "X"
            else if (occupant) |id|
                std.fmt.bufPrint(&buf, "{d}", .{id}) catch unreachable
            else
                "";
            try writeRightJustified(w, cell, col_w);
            try w.print(" ", .{});
        }
        try w.print("| ", .{});
        switch (row.ref) {
            .header => |block_id| {
                try writeSpaces(w, label_indent);
                try w.print("block{d}:", .{block_id});
            },
            .insn => |insn| {
                var buf: [24]u8 = undefined;
                const s = std.fmt.bufPrint(&buf, "i{d}", .{row.pos}) catch unreachable;
                try w.print("{s}", .{s});
                try writeSpaces(w, label_indent - s.len);
                try w.print("    ", .{});
                try lir.printInsn(insn, w);
            },
        }
        try w.print("\n", .{});
    }

    try writeSpaces(w, grid_w);
    try w.print("| ", .{});
    try writeSpaces(w, label_indent);
    try w.print("}}\n", .{});
}

fn printInterval(iv: *const function_mod.Interval, w: *std.Io.Writer) !void {
    try w.print("  v{d} -> ", .{iv.instruction_id});
    if (iv.assigned) |reg| {
        try w.print("r{d}", .{reg});
    } else if (iv.spill_slot) |slot| {
        try w.print("stack[{d}]", .{slot});
    } else {
        try w.print("?? UNASSIGNED", .{});
    }
    for (iv.ranges.items, 0..) |r, k| {
        try w.print("{s} {{{d}, {d}}}", .{ if (k == 0) "  " else ",", r.from, r.to });
    }
    if (iv.uses.items.len > 0) {
        try w.print("  uses:", .{});
        for (iv.uses.items) |u| try w.print(" {d}", .{u.pos});
    }
    try w.print("\n", .{});
}
