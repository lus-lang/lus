---
name: "unix_socket:takefds"
module: network.unix
kind: function
since: 2.0.0
stability: unstable
origin: lus
receiver: unix_socket
params:
  - name: count
    type: integer
    optional: true
returns: table
---

Takes the descriptors that arrived on a Unix stream socket and returns them as an array of fd handles, oldest first.

Every read of a Unix stream socket collects the descriptors that arrive with the bytes it reads into a queue of the socket, so `receive` and the coroutine `input` read as they do on any stream. `takefds` empties that queue. `count` is an optional integer that limits the number of handles taken, which leaves the rest in the queue. A protocol that announces how many descriptors a message carries, such as D-Bus with its `UNIX_FDS` header field, reads the message and then takes that many.

On success the call returns one array, which is empty when the queue is empty. A negative `count` raises a bad argument error. The method needs no permission. The descriptors that remain in the queue close when the socket closes.

The following POSIX example sends two sockets in one message and takes one at a time.

```lus nocheck
pledge("network:unix")
local left, right = network.unix.pair()
local a, b = network.unix.pair()
left:sendfds("2\n", { a, b })
print(vector.tostring(right:receive()))  --> 2
print(#right:takefds(1), #right:takefds())  --> 1  1
```

[`fd_handle:socket`](/manual/api#fd_handle:socket) turns a handle into a socket.
