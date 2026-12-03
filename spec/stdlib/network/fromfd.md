---
name: network.fromfd
module: network
kind: function
since: 2.0.0
stability: unstable
pledges: ["network:fd"]
origin: lus
params:
  - name: fd
    type: integer
returns: unix_socket|unix_server|unix_packet|tcp_socket|tcp_server|udp_socket
---

Wraps the socket that the inherited descriptor `fd` holds and returns it as an object of the `network` library.

A service manager that starts a program with socket activation passes the sockets of the program as the descriptors 3 to 2 + n and sets the environment variable `LISTEN_FDS` to n, so a program reads `LISTEN_FDS` and calls `network.fromfd` for each number. The call reads the family and the type of the socket from the system. A listening Unix socket becomes a Unix server, a connected Unix stream socket a Unix stream socket, and a datagram or seqpacket Unix socket a message socket. A listening TCP socket becomes a TCP server, a connected TCP socket a TCP socket, and a UDP socket a UDP socket. The object owns the descriptor from then on, so closing it closes the descriptor, and the call makes the descriptor close-on-exec. A Unix server from `fromfd` leaves its socket file in place when it closes.

`fd` is an integer from 0 through 2147483647. A descriptor that is not open raises `"fromfd: descriptor N is not open"`, a descriptor that is not a socket raises `"fromfd: descriptor N is not a socket"`, and a socket of another family or type raises an error as well. The call requires `network:fd` for the number, so `network:fd=3` allows `network.fromfd(3)` alone and `network:fd` without a value allows every number. Windows raises `"fromfd is not available on Windows"`.

The following POSIX example starts a child that receives one end of a socket pair as its descriptor 3 and writes to it.

```lus nocheck
pledge("network:unix", "exec", "env:write")
local mine, theirs = network.unix.pair()
local code = "local s <close> = network.fromfd(3) s:send(`$(os.getenv('LISTEN_FDS'))\\n`)"
local child <close> = os.spawn({ arg[-1], "-Pnetwork:fd=3", "-Penv:read", "-e", code }, {
    fds = { [3] = theirs },
    listen = true,
})
theirs:close()
print(vector.tostring(mine:receive()))  --> 1
```

[`os.spawn`](/manual/api#os.spawn) describes the options `fds` and `listen`.
