---
name: vector.get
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
returns: integer|nil
---

Returns the byte at a position of a vector as an integer from 0 to 255, or `nil` when the position lies outside the vector.

- `v` is the vector to read.
- `i` is the position of the byte, an integer. The first byte is at position 1, as the first character of a string and the first item of a list are.

A position below 1, or past the size of the vector, returns `nil`. `vector.get(v, i)` reads the byte that the slice `v[i, i]` holds. A `v` that is not a vector raises `bad argument #1 to 'get' (vector expected)`, and a missing or non-integer `i` raises `bad argument #2 to 'get'`.

The following example reads bytes inside and outside a vector.

```lus
local v = vector.fromstring("AZ")
print(vector.get(v, 1), vector.get(v, 2))  --> 65  90
print(vector.get(v, 3), vector.get(v, 0))  --> nil  nil
```

[`vector.set`](/manual/api#vector.set) stores a byte, and [`vector.unpack`](/manual/api#vector.unpack) reads several bytes as one value.
