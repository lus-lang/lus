---
name: vector.copy
module: vector
kind: function
since: 2.0.0
stability: unstable
origin: lus
params:
  - name: dst
    type: vector
  - name: dstpos
    type: integer
  - name: src
    type: vector
  - name: srcpos
    type: integer
    optional: true
  - name: len
    type: integer
    optional: true
returns: []
---

Copies `len` bytes of `src`, starting at position `srcpos`, into `dst` at position `dstpos`, and returns no values.

- `dst` is the vector written. It keeps its size.
- `dstpos` is the position in `dst` where the copy goes. The first byte of a vector is at position 1.
- `src` is the vector read. It may be `dst` itself.
- `srcpos` is the position in `src` where the copy starts. It defaults to 1.
- `len` defaults to the rest of `src` from `srcpos`.

The ranges may overlap, and the result is the same as if the bytes went through a temporary copy. The range read must lie inside `src` and the range written inside `dst`. An `srcpos` below 1 or more than one past the end of `src` raises `bad argument #4 to 'copy' (position out of bounds)`. A `len` past the end of `src` raises `bad argument #5 to 'copy' (length out of bounds)`. A range that does not fit in `dst` raises `bad argument #2 to 'copy' (position out of bounds)`. A read-only `dst` raises `bad argument #1 to 'copy' (vector is read-only)`.

The following example writes a header into a buffer, copies it into the second half, then shifts the contents to drop the first two bytes.

```lus
local buf = vector.create(8)
vector.copy(buf, 1, vector.fromstring("LUS2"))
vector.copy(buf, 5, buf, 1, 4)
print(vector.tostring(buf))  --> LUS2LUS2
vector.copy(buf, 1, buf, 3)
print(vector.tostring(buf, 1, 6))  --> S2LUS2
```
