const std = @import("std");

pub const Error = error{ InvalidSize, OutOfMemory };

pub const Density = struct { x: u32, y: u32 };

fn chunkCrc(chunk_type: []const u8, data: []const u8) u32 {
    var crc = std.hash.crc.Crc32.init();
    crc.update(chunk_type);
    crc.update(data);
    return crc.final();
}

fn writeChunk(w: anytype, chunk_type: []const u8, data: []const u8) !void {
    var len_buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &len_buf, @intCast(data.len), .big);
    try w.writeAll(&len_buf);
    try w.writeAll(chunk_type);
    try w.writeAll(data);
    var crc_buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &crc_buf, chunkCrc(chunk_type, data), .big);
    try w.writeAll(&crc_buf);
}

// ponytail: filter type 0 only; zlib does the heavy lifting, fine for screenshots
// density declares pixels per meter, so HiDPI-aware viewers display the image
// at the screen's physical size instead of upscaling it
pub fn write(allocator: std.mem.Allocator, w: anytype, width: u32, height: u32, rgba: []const u8, density: ?Density) !void {
    if (rgba.len != @as(usize, width) * @as(usize, height) * 4) return error.InvalidSize;

    try w.writeAll(&[_]u8{ 137, 80, 78, 71, 13, 10, 26, 10 });

    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], width, .big);
    std.mem.writeInt(u32, ihdr[4..8], height, .big);
    ihdr[8] = 8; // bit depth
    ihdr[9] = 6; // color type RGBA
    ihdr[10] = 0; // compression
    ihdr[11] = 0; // filter
    ihdr[12] = 0; // interlace
    try writeChunk(w, "IHDR", &ihdr);

    if (density) |d| {
        var phys: [9]u8 = undefined;
        std.mem.writeInt(u32, phys[0..4], d.x, .big);
        std.mem.writeInt(u32, phys[4..8], d.y, .big);
        phys[8] = 1; // unit: pixels per meter
        try writeChunk(w, "pHYs", &phys);
    }

    const row_bytes = @as(usize, width) * 4;
    const scanlines = try allocator.alloc(u8, (row_bytes + 1) * @as(usize, height));
    defer allocator.free(scanlines);
    var row: usize = 0;
    while (row < height) : (row += 1) {
        const scan = row * (row_bytes + 1);
        scanlines[scan] = 0;
        @memcpy(scanlines[scan + 1 ..][0..row_bytes], rgba[row * row_bytes ..][0..row_bytes]);
    }

    var idat_buf: std.ArrayList(u8) = .empty;
    defer idat_buf.deinit(allocator);
    // Allocating writer grows the list; the flate writer asserts the
    // buffer has room for its header, so give it a little capacity first
    try idat_buf.ensureTotalCapacityPrecise(allocator, 64);
    var idat_w = std.Io.Writer.Allocating.fromArrayList(allocator, &idat_buf);
    var deflate_buf: [std.compress.flate.max_window_len * 2]u8 = undefined;
    var comp = try std.compress.flate.Compress.init(&idat_w.writer, &deflate_buf, .zlib, .default);
    try comp.writer.writeAll(scanlines);
    try std.compress.flate.Compress.finish(&comp);
    idat_buf = idat_w.toArrayList();
    try writeChunk(w, "IDAT", idat_buf.items);

    try writeChunk(w, "IEND", "");
}

test "png round-trip" {
    const allocator = std.testing.allocator;
    const w: u32 = 2;
    const h: u32 = 2;
    const pixels = [_]u8{
        255, 0,   0,   255,
        0,   255, 0,   255,
        0,   0,   255, 255,
        255, 255, 255, 255,
    };

    var buf: std.ArrayList(u8) = .empty;
    var w_out = std.Io.Writer.Allocating.fromArrayList(allocator, &buf);
    try write(allocator, &w_out.writer, w, h, &pixels, .{ .x = 7420, .y = 7420 });
    buf = w_out.toArrayList();
    defer buf.deinit(allocator);

    const data = buf.items;
    try std.testing.expectEqualSlices(u8, &[_]u8{ 137, 80, 78, 71, 13, 10, 26, 10 }, data[0..8]);

    var pos: usize = 8;
    var idat: std.ArrayList(u8) = .empty;
    defer idat.deinit(allocator);
    var seen_ihdr = false;
    var seen_iend = false;
    var seen_phys = false;
    while (pos + 12 <= data.len) {
        const len = std.mem.readInt(u32, data[pos..][0..4], .big);
        const chunk_type = data[pos + 4 ..][0..4];
        const chunk_data = data[pos + 8 ..][0..len];
        try std.testing.expectEqual(chunkCrc(chunk_type, chunk_data), std.mem.readInt(u32, data[pos + 8 + len ..][0..4], .big));

        if (std.mem.eql(u8, chunk_type, "IHDR")) {
            seen_ihdr = true;
            try std.testing.expectEqual(w, std.mem.readInt(u32, chunk_data[0..4], .big));
            try std.testing.expectEqual(h, std.mem.readInt(u32, chunk_data[4..8], .big));
            try std.testing.expectEqual(@as(u8, 8), chunk_data[8]);
            try std.testing.expectEqual(@as(u8, 6), chunk_data[9]);
        } else if (std.mem.eql(u8, chunk_type, "pHYs")) {
            seen_phys = true;
            try std.testing.expectEqual(@as(u32, 7420), std.mem.readInt(u32, chunk_data[0..4], .big));
            try std.testing.expectEqual(@as(u32, 7420), std.mem.readInt(u32, chunk_data[4..8], .big));
            try std.testing.expectEqual(@as(u8, 1), chunk_data[8]);
        } else if (std.mem.eql(u8, chunk_type, "IDAT")) {
            try idat.appendSlice(allocator, chunk_data);
        } else if (std.mem.eql(u8, chunk_type, "IEND")) {
            seen_iend = true;
        }
        pos += 12 + len;
    }
    try std.testing.expect(seen_ihdr and seen_iend and seen_phys);

    var r = std.Io.Reader.fixed(idat.items);
    var dec_buf: [std.compress.flate.max_window_len * 2]u8 = undefined;
    var decomp = std.compress.flate.Decompress.init(&r, .zlib, &dec_buf);
    const inflated = try decomp.reader.allocRemaining(allocator, .limited(1 << 20));
    defer allocator.free(inflated);

    const row_bytes = @as(usize, w) * 4;
    var expected: std.ArrayList(u8) = .empty;
    defer expected.deinit(allocator);
    var row: usize = 0;
    while (row < h) : (row += 1) {
        try expected.append(allocator, 0);
        try expected.appendSlice(allocator, pixels[row * row_bytes ..][0..row_bytes]);
    }
    try std.testing.expectEqualSlices(u8, expected.items, inflated);
}
