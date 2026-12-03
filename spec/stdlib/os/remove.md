---
name: os.remove
module: os
kind: function
since: 0.1.0
stability: removed
origin: lua
replaced_by: "fs.remove"
params:
  - name: filename
    type: string
---

`os.remove` is a Lua function that Lus removed, so `os.remove` is `nil`. [`fs.remove`](/manual/api#fs.remove) takes its place and removes a file, a symbolic link, or a directory.
