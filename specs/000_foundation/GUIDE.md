# Stage 000 — Foundation: How It All Works

Welcome to the guide for Stage 000 of Charon. This document explains how every piece of the foundation fits together, written as a story you can read cover to cover. There are no diagrams to decipher or code snippets to parse — just a clear, detailed explanation of what the software does and why it does it that way.

---

## The Big Picture

Charon is an intermediary. It sits between a program that makes HTTP requests, like a web browser or curl, and the server on the internet that responds to those requests. Every request and every response passes through Charon, which inspects them and displays them on screen in real time.

The challenge is doing this without slowing anything down. A web browser might have dozens of connections open simultaneously, each sending and receiving data at unpredictable times. Charon must handle all of them at once, parse the HTTP traffic on the fly, and stream the results to a terminal-based user interface — all while using minimal memory and CPU.

Stage 000 builds the skeleton that makes this possible. It establishes the network engine, the HTTP parser, the forwarding pipeline, the event system, and the terminal interface. No encryption is involved at this stage. Everything is plaintext HTTP. The goal is a working data path: the client sends a request, Charon forwards it to the real server, the server responds, Charon forwards the response back, and the whole exchange appears in the terminal.

---

## Accepting Connections Without Blocking

The first problem Charon solves is handling many simultaneous network connections without creating a separate operating system thread for each one. Traditional server designs assign one thread per connection, but each thread consumes several megabytes of stack memory and requires expensive context switches in the kernel. At a thousand connections, this approach exhausts system resources.

Instead, Charon uses a technique called non-blocking I/O with event notification, specifically Linux's epoll system. The idea is elegant: a single thread asks the operating system to watch all open sockets at once and report back whenever any of them have data ready to read or are ready to accept a write. Between those notifications, the thread sleeps, consuming zero CPU.

When Charon starts, it creates a TCP socket bound to a configurable address and port, defaulting to 127.0.0.1 on port 8080. This socket is set to non-blocking mode, meaning that any attempt to read from it will return immediately if no data is available, rather than waiting indefinitely. The socket is then registered with an epoll instance, which is a kernel object that efficiently monitors file descriptors for activity.

The main loop calls epoll_wait, which blocks until one or more sockets have something to report. When the listening socket signals activity, Charon enters an accept loop, pulling in every pending incoming connection in quick succession until the operating system says there are no more waiting. Each accepted connection gets a slot in a pre-allocated pool of Connection structures. These structures are reused rather than dynamically allocated and freed, which avoids memory fragmentation and keeps allocation costs at zero during normal operation.

Every new client socket is also registered with epoll, so the same main loop will be notified when that client sends data. When epoll reports that a client socket has data ready, Charon reads the available bytes into the connection's 64-kilobyte receive buffer. If the socket would block because no data has arrived yet, Charon simply moves on to the next ready socket. This is the heartbeat of the entire proxy — a tight loop that accepts connections, reads data, and dispatches work, all without ever blocking.

Connections also have a timeout mechanism. Every time I/O occurs on a connection, a timestamp is recorded. Periodically, Charon sweeps through all active connections and closes any that have been idle for longer than the configured timeout, defaulting to thirty seconds. This prevents stale connections from accumulating and exhausting the connection pool.

---

## Parsing HTTP Without Copying Memory

Once bytes arrive in a connection's receive buffer, Charon needs to understand them as HTTP messages. The HTTP/1.1 protocol is text-based: a request starts with a line like "GET /index.html HTTP/1.1", followed by header lines, a blank line, and optionally a body. A response is similar, starting with a status line like "HTTP/1.1 200 OK".

The naive approach to parsing would be to scan through the bytes, extract each piece of information (the method, the URL, each header name and value), and copy them into newly allocated strings. But this creates enormous pressure on the memory allocator. At high throughput, thousands of small allocations per second destroy cache efficiency and fragment the heap.

Charon avoids this entirely with a technique called zero-copy parsing. Instead of extracting and copying strings, the parser scans the buffer and records only integer offsets — the starting and ending positions of each piece of data within the original buffer. When the parser finishes, it can produce slices (pointers into the existing buffer memory) that refer to the method, the URL, each header name and value, and the body, without ever allocating a single byte of new memory.

The parser operates as a state machine. It begins in a state expecting the request line, then transitions to parsing headers, then to parsing the body if one is present. Each call to the parser processes whatever bytes are currently available and returns one of three results: complete (the entire request or response has been parsed), incomplete (more bytes are needed, come back later), or error (the message is malformed).

This streaming design is critical because TCP delivers data in arbitrary chunks. A single HTTP request might arrive in one read, or it might be split across ten. The parser must handle partial data gracefully, remembering where it left off and resuming when more bytes arrive.

The body parsing is particularly nuanced. HTTP supports two ways of specifying body length. The simpler is the Content-Length header, which declares exactly how many bytes the body contains. The parser reads exactly that many bytes after the headers end. The more complex is chunked transfer encoding, where the body is sent as a series of chunks, each preceded by a hexadecimal size. A chunk of size zero signals the end. Charon's parser handles this with a sub-state machine that tracks whether it is reading a chunk size, reading chunk data, consuming the delimiter between chunks, or reading optional trailing headers after the final zero-length chunk.

The response parser works nearly identically to the request parser, with the difference that it parses a status line (version, numeric status code, and reason phrase) instead of a request line (method, target, version). It also handles special HTTP rules: responses to HEAD requests have no body regardless of headers, and certain status codes like 204 and 304 never carry a body.

---

## Forwarding Requests to the Real Server

Parsing a request is only half the job. Charon must forward it to the actual upstream server and return the response to the client. This is the forwarding pipeline.

When a client sends a request through a proxy, the request line looks different than a normal direct request. Instead of "GET /index.html HTTP/1.1", the client sends "GET http://example.com/index.html HTTP/1.1" — this is called proxy-form or absolute URI form. It tells Charon both where to send the request and what path to ask for.

Before forwarding, Charon must rewrite the request. The upstream server expects to receive the request in origin-form: "GET /index.html HTTP/1.1". Charon also strips proxy-specific headers like Proxy-Connection and Proxy-Authorization, which are meant only for the proxy and should never reach the upstream server. The Host header is ensured to be correct, matching the upstream server's hostname and port.

To establish the upstream connection, Charon first parses the target URL to extract the hostname and port. It then resolves the hostname to an IP address using DNS. The resolved address is used to open a new TCP socket to the upstream server. This upstream socket is also set to non-blocking mode to maintain Charon's event-driven architecture.

Once the upstream connection is established, Charon serializes the rewritten request and sends it. It then reads the upstream server's response into the connection buffer, parses it using the response parser, and forwards the raw response bytes back to the client.

If anything goes wrong during this process — the upstream server is unreachable, DNS resolution fails, or the connection times out — Charon generates a synthetic error response. A 502 Bad Gateway response is returned when the upstream server cannot be reached or returns an invalid response. A 504 Gateway Timeout is returned when the upstream connection takes too long.

---

## Broadcasting Events Without Locks

Every time Charon processes a request-response pair, it captures a summary of the exchange: the HTTP method, the hostname, the path, the status code, the response size, and the duration. This summary is called an event, and it must be delivered to the terminal user interface so it can be displayed on screen.

The challenge is that the network engine and the TUI might operate on different threads, and they must communicate without one blocking the other. If the TUI thread holds a lock while rendering a frame, the network engine must not be forced to wait for that lock before it can record a new event. Any such blocking would introduce latency and undermine the entire non-blocking architecture.

Charon solves this with a lock-free ring buffer. This is a fixed-size circular array where producers (network worker threads) write events and a single consumer (the TUI thread) reads them. Instead of using mutexes, the ring buffer coordinates access through atomic operations — special CPU instructions that modify shared memory in a way that is guaranteed to be visible to other threads without requiring locks.

The ring buffer has a head pointer (where the next event will be written) and a tail pointer (where the consumer will read next). When a producer wants to publish an event, it atomically claims a slot by incrementing the head pointer using a compare-and-swap operation. If two producers try to claim the same slot simultaneously, the compare-and-swap ensures only one succeeds; the other retries with the next slot. Once a slot is claimed, the producer writes the event data into it and then updates the slot's sequence number with a release memory ordering. This ordering guarantees that all the event data is flushed to memory before the sequence number changes, so the consumer will never see a partially written event.

The consumer checks the sequence number of the next slot using acquire memory ordering, which guarantees it sees the fully written event data. If the sequence number indicates the slot hasn't been written yet, the consumer knows there are no new events and moves on.

The event struct itself is designed for zero-allocation transport. Instead of storing pointers to dynamically allocated strings, it uses fixed-size inline byte arrays — 16 bytes for the method, 128 bytes for the host, 256 bytes for the path. This means each event is a self-contained block of memory with no external references, which is essential for a lock-free data structure where the producer and consumer must not share ownership of heap memory.

The ring buffer has a fixed capacity (a power of two, for efficient index wrapping using bitwise AND instead of modulo). When the buffer is full, the oldest event is overwritten. A dropped count tracks how many events were lost to overwriting, so the TUI can display a warning if the user is falling behind.

To prevent a subtle performance problem called false sharing, the head and tail pointers are placed on separate 64-byte cache lines using explicit alignment. Modern CPUs cache memory in 64-byte blocks, and if the head (modified by producers) and tail (modified by the consumer) were adjacent in memory, both CPU cores would continually invalidate each other's caches, creating a hidden bottleneck.

---

## The Terminal User Interface

The final piece of Stage 000 is the terminal user interface — the screen the user actually sees. Charon's TUI is a full-screen terminal application, similar in spirit to how Vim or htop takes over the terminal.

When Charon starts, it switches the terminal into raw mode. Normally, the terminal operates in canonical mode, where it buffers keystrokes until the user presses Enter and automatically echoes characters back to the screen. Raw mode disables all of this. Keystrokes are delivered to the program one at a time, immediately, with no echoing. Signals like Ctrl-C are intercepted by the program instead of terminating it. This gives Charon complete control over input and output.

Charon also activates the alternate screen buffer, a feature of modern terminal emulators that provides a second screen independent of the normal scrollback. When Charon exits, it switches back to the primary screen buffer, and the user's previous terminal content is restored exactly as it was. This is the same mechanism Vim uses to avoid clobbering your shell history.

Rendering the interface efficiently is critical. If Charon wrote each character or line to the terminal individually, the screen would flicker visibly because the terminal processes partial updates between writes. Instead, Charon uses double buffering: it constructs the entire screen frame in a 64-kilobyte memory buffer, composing the header bar, the event table rows, and the status bar as a single contiguous block of ANSI escape codes and text. Once the frame is complete, it is flushed to the terminal in a single write system call. This produces smooth, flicker-free updates.

The screen layout is straightforward in Stage 000. The top row displays a header bar with the program name and the listening port. Below that is a table of captured events, showing columns for the event number, HTTP method, hostname, path, status code, response size, and duration. The bottom row is a status bar showing the total event count and the current scroll position. Status codes are color-coded: 200-series responses in green, 300-series in cyan, 400-series in yellow, and 500-series in red.

Navigation uses Vim-style keys. Pressing j moves the selection down one row, k moves it up, G jumps to the bottom of the list, and g jumps to the top. The display scrolls automatically to keep the selected row visible. Pressing q or Ctrl-C gracefully shuts down the proxy, restores the terminal to its original state, and exits.

The TUI reads keyboard input on a non-blocking polling basis. Each iteration of the main loop checks for a keypress with a short timeout. If a key is available, it is parsed (including multi-byte escape sequences for arrow keys and special keys), dispatched to the appropriate handler, and the screen is re-rendered. If no key is pressed, the loop continues to process network events.

---

## Memory Management and Arenas

A recurring theme throughout Stage 000 is the disciplined avoidance of dynamic memory allocation during normal operation. Charon aims for what is called a zero-allocation steady state: after initialization, the hot path of accepting connections, parsing HTTP, forwarding traffic, and rendering the TUI performs zero calls to the operating system's memory allocator.

This is achieved through two mechanisms. First, the connection pool is pre-allocated at startup. Every connection slot, including its 64-kilobyte receive buffer, is allocated once and reused for the lifetime of the process. When a connection closes, its slot is reset and made available for the next client, with no free or allocate calls.

Second, each connection owns an arena allocator. An arena is a simple memory management strategy where allocations are made by bumping a pointer forward in a pre-allocated block of memory. Individual deallocations are not supported; instead, the entire arena is reset in a single operation, which simply moves the pointer back to the beginning. This makes allocations extremely fast (a pointer increment) and cleanup even faster (a pointer reset). For HTTP proxying, this is ideal: all per-request data like parsed headers and URI components is allocated from the connection's arena and then discarded in one shot when the request is complete. The arena uses retain_capacity mode, which keeps the underlying memory block between resets so the next request can reuse it without asking the OS for more memory.

---

## Tying It All Together

The main function orchestrates everything. It parses command-line arguments (port and bind address), initializes the terminal into raw mode, creates the TCP listener with its connection pool, creates the TUI application state, and creates the shared event ring buffer. Then it enters the main coordination loop.

Each iteration of the loop does four things in sequence. First, it calls the listener's tick function, which runs one iteration of the epoll event loop — accepting new connections, reading available data, and processing complete HTTP exchanges through the forwarding pipeline. Second, it drains any new events from the ring buffer into the TUI's event list. Third, it polls for keyboard input and updates the TUI state accordingly. Fourth, it renders the current frame to the terminal.

When the user presses q or Ctrl-C, the loop exits. Cleanup proceeds in reverse order: the TUI restores the terminal, the listener closes all connections and releases its resources, and the process exits cleanly with no leaked memory or orphaned sockets.

---

## The Build System

Charon uses Zig's native build system, which is itself written in Zig. The build script defines two main targets: the library (which compiles all modules for testing) and the executable (which compiles the final binary). Build modes include Debug for development with full safety checks and debug symbols, and ReleaseSafe for production with optimizations enabled but safety checks retained.

Running the test suite compiles and executes all test blocks embedded in the source files. These tests cover HTTP parsing edge cases, ring buffer concurrency, connection lifecycle management, and TUI state transitions. The project also includes a continuous integration pipeline that automatically builds and tests on every push, ensuring the codebase stays healthy.

The resulting binary is remarkably compact — around 626 kilobytes in ReleaseSafe mode, well under the two-megabyte target. Memory usage at idle is under five megabytes. This efficiency is a direct result of Zig's lack of a hidden runtime, the zero-copy parsing strategy, and the arena-based memory management.

---

*You now have a complete understanding of how Stage 000 works. Every piece — the event-driven network engine, the zero-copy HTTP parser, the forwarding pipeline, the lock-free event bus, and the raw terminal interface — has been built to be fast, memory-efficient, and deterministic. This foundation is what Stage 100 will build upon when it adds TLS interception and a full-featured TUI.*
