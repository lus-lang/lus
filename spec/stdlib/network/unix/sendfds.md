---
name: "unix_socket:sendfds"
module: network.unix
kind: function
since: 2.0.0
stability: unstable
origin: lus
receiver: unix_socket
params:
  - name: data
    type: string|vector
  - name: fds
    type: table
returns: integer
---

Sends `data` over a Unix stream socket with the descriptors of the objects in `fds` attached to its first byte, and returns the number of bytes sent.

`data` is a string or a vector of at least one byte, since a stream carries descriptors together with bytes. `fds` is an array of at most 253 objects that hold descriptors: files of `io.open` and `os.spawn`, sockets and servers of the `network` library, and fd handles. The receiving process gets a copy of each descriptor, so the objects stay open in the sender. A socket in `fds` closes its own descriptor alone from then on, without the shutdown that ends a TCP connection, so the receiver keeps the connection when the sender closes its copy.

On success the call returns the length of `data` in bytes after it sent all of it. A failure returns `nil` and an error object (see [`network.unix`](/manual/api#network.unix)), such as one with the code `"closed"` and the message `"send: Broken pipe"` when the peer closed its end. The descriptors go once with the first part, so a send that waits for room continues with the bytes it has not written. Empty data, an element that holds no open descriptor, and more than 253 elements raise a bad argument error. The method needs no permission. Windows raises `"sendfds is not available on Windows"`.

The following POSIX example sends an open file to the other end of a pair, which reads it.

```lus nocheck
pledge("network:unix", "fs")
local path = os.tmpname()
local out <close> = io.open(path, "w")
out:write("shared")
out:close()
local left, right = network.unix.pair()
local file <close> = io.open(path)
left:sendfds("f", { file })
right:receive(1)
local copy <close> = right:takefds()[1]:file()
print(copy:read("a"))  --> shared
```

[`unix_socket:takefds`](/manual/api#unix_socket:takefds) takes the descriptors on the receiving end.
