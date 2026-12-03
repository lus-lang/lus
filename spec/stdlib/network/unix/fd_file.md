---
name: "fd_handle:file"
module: network.unix
kind: function
since: 2.0.0
stability: unstable
origin: lus
receiver: fd_handle
params:
  - name: mode
    type: string
    optional: true
returns: file
---

Returns an open file over the descriptor of an fd handle, which then owns the descriptor.

`mode` is `"r"`, the default, for a file that reads, or `"w"` for a file that writes. The file has the methods of a file of `io.open` that reads or writes, whose operations block the thread while they wait. The handle is closed afterwards, and closing the file closes the descriptor.

An unknown mode raises a bad argument error. A handle that is closed raises `"attempt to use a closed fd handle"`. The method needs no permission.

The following POSIX example writes through a descriptor that arrived over a socket.

```lus nocheck
pledge("network:unix", "fs")
local path = os.tmpname()
local left, right = network.unix.pair()
local out <close> = io.open(path, "w")
left:sendfds("f", { out })
right:receive(1)
local file <close> = right:takefds()[1]:file("w")
file:write("written by the receiver")
file:close()
out:close()
local check <close> = io.open(path)
print(check:read("a"))  --> written by the receiver
```
