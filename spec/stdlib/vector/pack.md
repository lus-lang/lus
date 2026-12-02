---
name: vector.pack
module: vector
kind: function
since: 0.1.0
stability: stable
origin: lus
params:
  - name: v
    type: vector
  - name: pos
    type: integer
  - name: fmt
    type: string
vararg: true
returns: integer
---

Writes values into a vector at a position, in the binary layout of a format string, and returns the position just past the last byte written.

- `v` is the vector to write into.
- `pos` is the position of the first byte to write. The first byte of a vector is at position 1.
- `fmt` is a format string, with the options of [`string.pack`](/manual/api#string.pack).
- The remaining arguments are the values that the format consumes, in order.

The function returns one integer, the position after the written bytes, so a second call with that position writes next to the first. The vector keeps its size, so the bytes must fit. A `pos` below 1 or more than one past the end raises `bad argument #2 to 'pack' (position out of bounds)`, and a write that would pass the end raises `bad argument #2 to 'pack' (pack would exceed vector bounds)`. A missing value or a value that the option cannot hold raises an error for that argument, such as `bad argument #4 to 'pack' (unsigned overflow)`.

The following example writes three 32-bit little-endian integers and reads one back.

```lus
local v = vector.create(12)
print(vector.pack(v, 1, "<I4I4I4", 1, 2, 3))  --> 13
print(vector.unpack(v, 5, "<I4"))  --> 2  9
print(catch vector.pack(v, 11, "<I4", 7))  --> false  ...: bad argument #2 to 'pack' (pack would exceed vector bounds)
```

[`vector.resize`](/manual/api#vector.resize) makes room before a write past the end. [`vector.unpack`](/manual/api#vector.unpack) reads values in the same layout.
