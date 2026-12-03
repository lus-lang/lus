---
name: network.unix
module: network
kind: module
since: 2.0.0
stability: unstable
pledges: ["network:unix"]
origin: lus
---

The `network.unix` table opens Unix domain sockets, which connect processes on the same machine through a path in the file system. [`network.unix.connect`](/manual/api#network.unix.connect) connects to a listening socket, [`network.unix.bind`](/manual/api#network.unix.bind) listens, [`network.unix.open`](/manual/api#network.unix.open) opens a datagram socket, and [`network.unix.pair`](/manual/api#network.unix.pair) makes two sockets connected to each other.

A Unix socket has one of three types, which the `type` option of `connect` and `bind` names. A `"stream"` socket, the default, carries a stream of bytes as a TCP connection does. A `"datagram"` socket carries separate messages that each name their destination. A `"seqpacket"` socket is a connection that keeps the boundaries of the messages it carries.

A _Unix stream socket_ has the methods of a [TCP socket](/manual/api#network.tcp) other than `starttls` and `tlsinfo`: `send(data, i, j)`, `receive(pattern, max_bytes)`, `settimeout(seconds)`, `getsockname()`, `getpeername()`, `reader(max_bytes)`, and `close()`, together with the coroutines `input` and `output`. It also has [`sendfds`](/manual/api#unix_socket:sendfds), [`takefds`](/manual/api#unix_socket:takefds), and [`getpeercred`](/manual/api#unix_socket:getpeercred). `getsockname` and `getpeername` return the path of the address, or `nil` for a socket that has no name, such as the client end of a connection. A _Unix server_ has the methods `accept()`, `settimeout(seconds)`, `getsockname()`, and `close()`, and `accept` returns a socket of the type of the server. A _message socket_ is a datagram or seqpacket socket, with the methods [`send`](/manual/api#unix_packet:send), [`sendto`](/manual/api#unix_packet:sendto), [`receive`](/manual/api#unix_packet:receive), `settimeout(seconds)`, `getsockname()`, `getpeername()`, `getpeercred()`, and `close()`.

The operations wait as the operations of TCP sockets do. Inside a coroutine given to `coroutine.detach` a wait suspends the coroutine until the socket is ready. Anywhere else a wait blocks its caller and runs the detached coroutines in the meantime. A timeout set with `settimeout` bounds each wait. Failures return `nil` and an error object with the codes of [`network.tcp`](/manual/api#network.tcp), so a connection to a path where no socket exists has the code `"refused"` and a bind to a path in use has the code `"address"`. A method other than `close` on a closed object raises `"attempt to use a closed socket"`, or `"attempt to use a closed server"` for a server. The collector closes an object that nothing refers to any more. Closing a Unix socket closes its descriptor without a shutdown, so another process that holds a copy of the socket keeps the connection.

A path names a socket file, which `bind` and `open` create. A server or a datagram socket removes the socket file that it created when it closes. A path that starts with `@` names an address in the abstract namespace of Linux, which has no file and disappears with its last socket. On any other system such a path raises `"abstract Unix socket addresses are only available on Linux"`. A path holds at most 107 bytes on Linux and 103 bytes on macOS, the size of the address structure of the system less one.

A message on a Unix socket can carry open file descriptors from one process to another, which Unix systems call SCM_RIGHTS. A send takes a table of objects whose descriptors it passes: files of `io.open` and `os.spawn`, sockets and servers of the `network` library, and fd handles. A receive gives each descriptor that arrived as an _fd handle_, an object that owns the descriptor until the program takes it with [`fd_handle:socket`](/manual/api#fd_handle:socket) or [`fd_handle:file`](/manual/api#fd_handle:file). An fd handle also has the methods `fileno()`, which returns the number of the descriptor, and `close()`. Every received descriptor is close-on-exec, so no child that the program starts inherits it. A descriptor that a program never takes closes with its socket, its message, or its fd handle when the collector reclaims them, so none stays open.

Every call that names a path requires `network:unix` for that path. A grant such as `network:unix=/run/app/*` matches paths as `fs:read` does, through symbolic links resolved when the grant is made. A grant of an abstract address is a pattern that starts with `@`, such as `network:unix=@app.*`, which matches abstract addresses alone. A grant of `network` without a value covers every path. A grant of `network` with a value names hosts and covers no path. A socket without a name, from `open()` or `pair()`, requires any grant of `network:unix`.

Linux has every feature of this library. macOS has stream and datagram sockets, descriptors, and credentials. It raises an error for seqpacket sockets and abstract addresses. Windows has stream sockets alone, with `connect`, `bind`, `accept`, `send`, `receive`, `settimeout`, `getsockname`, `getpeername`, and `close`. Every other function raises `"NAME is not available on Windows"` or `"TYPE Unix sockets are not available on Windows"`. The WebAssembly build has no `network` library.

The following example serves one line over a socket file in a detached coroutine and reads the answer.

```lus
pledge("network:unix", "fs")
local path = os.tmpname() .. ".sock"
local server <close> = network.unix.bind(path)

local worker = coroutine.detach(coroutine.create(function()
    local conn <close> = server:accept()
    conn:send(`hello, $(vector.tostring(conn:receive()))\n`)
end))

local client <close> = network.unix.connect(path)
client:send("unix\n")
print(vector.tostring(client:receive()))  --> hello, unix
coroutine.resume(worker)
```

[`network.fromfd`](/manual/api#network.fromfd) wraps a socket that the program inherited. The `fds` option of [`os.spawn`](/manual/api#os.spawn) passes a socket to a child.
