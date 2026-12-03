---
name: "fd_handle:socket"
module: network.unix
kind: function
since: 2.0.0
stability: unstable
origin: lus
receiver: fd_handle
returns: unix_socket|unix_server|unix_packet|tcp_socket|tcp_server|udp_socket
---

Returns the socket that the descriptor of an fd handle holds, which then owns the descriptor.

The call reads the family and the type of the socket from the system, as [`network.fromfd`](/manual/api#network.fromfd) does, and returns a Unix stream socket, a Unix server, a message socket, a TCP socket, a TCP server, or a UDP socket. The handle is closed afterwards, and closing the new object closes the descriptor.

A descriptor that is not a socket raises `"socket: descriptor N is not a socket"` and leaves the handle open, so the program may still call [`fd_handle:file`](/manual/api#fd_handle:file) or `close`. A socket of another family or type raises an error as well. A handle that is closed raises `"attempt to use a closed fd handle"`. The method needs no permission, since the descriptor reached the program in a message of a socket it holds.

The following POSIX example turns a received descriptor into a socket.

```lus nocheck
pledge("network:unix")
local left, right = network.unix.pair()
local mine, theirs = network.unix.pair()
left:sendfds("s", { theirs })
right:receive(1)
local got <close> = right:takefds()[1]:socket()
got:send("over the passed socket\n")
print(vector.tostring(mine:receive()))  --> over the passed socket
```
