#!/usr/bin/env python3
import struct, sys, zlib
p = open(sys.argv[1], 'rb'); assert p.readline().strip() == b'P6'
w, h = map(int, p.readline().split()); assert p.readline().strip() == b'255'; raw = p.read()
scan = b''.join(b'\0' + raw[y*w*3:(y+1)*w*3] for y in range(h))
def chunk(k, d): return struct.pack('>I', len(d)) + k + d + struct.pack('>I', zlib.crc32(k+d) & 0xffffffff)
out = b'\x89PNG\r\n\x1a\n' + chunk(b'IHDR', struct.pack('>IIBBBBB', w,h,8,2,0,0,0)) + chunk(b'IDAT', zlib.compress(scan, 9)) + chunk(b'IEND', b'')
open(sys.argv[2], 'wb').write(out)
