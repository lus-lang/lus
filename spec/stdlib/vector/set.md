---
name: vector.set
module: vector
kind: function
since: 2.0.0
stability: stable
origin: lus
params:
  - name: v
    type: vector
  - name: i
    type: integer
  - name: byte
    type: integer
---

Stores a byte at a position of a vector and returns no values.

- `v` is the vector to write into.
- `i` is the position of the byte, from 1 to the size of the vector.
- `byte` is the value to store, an integer from 0 to 255.

A position outside the vector raises `bad argument #2 to 'set' (position out of bounds)`, and a value outside 0 to 255 raises `bad argument #3 to 'set' (byte out of range)`. A missing or non-integer `i` or `byte` raises a `bad argument` error for that argument, and a `v` that is not a vector raises `bad argument #1 to 'set' (vector expected)`.

The following example writes a byte and then tries a write past the end.

```lus
local v = vector.create(4)
vector.set(v, 1, 255)
print(vector.get(v, 1))  --> 255
print(catch vector.set(v, 5, 1))  --> false  ...: bad argument #2 to 'set' (position out of bounds)
print(catch vector.set(v, 1, 256))  --> false  ...: bad argument #3 to 'set' (byte out of range)
```

[`vector.resize`](/manual/api#vector.resize) grows a vector before a write past its end, and [`vector.get`](/manual/api#vector.get) reads a byte.
