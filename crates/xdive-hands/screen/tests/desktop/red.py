"""How many pixels of a picture are plain red."""
import struct, sys, zlib
raw = open(sys.argv[1], "rb").read()
if raw[:4] != b"\x89PNG":
    import ctypes as c; G = c.CDLL("libgdk_pixbuf-2.0.so.0"); error = c.c_void_p()
    G.gdk_pixbuf_new_from_file.restype = G.gdk_pixbuf_get_pixels.restype = c.c_void_p
    p = c.c_void_p(G.gdk_pixbuf_new_from_file(sys.argv[1].encode(), c.byref(error))); wide, high, row, n = [getattr(G, "gdk_pixbuf_get_" + what)(p) for what in ["width", "height", "rowstride", "n_channels"]]
    b = c.string_at(G.gdk_pixbuf_get_pixels(p), row * (high - 1) + wide * n)
    # A JPEG blurs the edges and shifts the colours a little.
    print(sum(1 for y in range(high) for x in range(wide) if (i := y * row + x * n) >= 0 and b[i] > 220 and b[i + 1] < 45 and b[i + 2] < 45)); sys.exit()
at, data = 8, b""
while at < len(raw):
    n, kind = struct.unpack(">I4s", raw[at:at + 8]); body = raw[at + 8:at + 8 + n]; at += 12 + n
    if kind == b"IHDR": w, h, depth, color = struct.unpack(">IIBB", body[:10])
    if kind == b"IDAT": data += body
bpp = {2: 3, 6: 4}[color]; data = zlib.decompress(data); line = w * bpp; before = bytearray(line); count = 0
for y in range(h):
    f, row = data[y * (line + 1)], bytearray(data[y * (line + 1) + 1:(y + 1) * (line + 1)])
    for i in range(line):
        a = row[i - bpp] if i >= bpp else 0; b = before[i]; c = before[i - bpp] if i >= bpp else 0
        if f == 1: row[i] = (row[i] + a) & 255
        elif f == 2: row[i] = (row[i] + b) & 255
        elif f == 3: row[i] = (row[i] + (a + b) // 2) & 255
        elif f == 4:
            p = a + b - c; pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
            row[i] = (row[i] + (a if pa <= pb and pa <= pc else b if pb <= pc else c)) & 255
    count += sum(1 for i in range(0, line, bpp) if row[i] > 240 and row[i + 1] < 20 and row[i + 2] < 20); before = row
print(count)
