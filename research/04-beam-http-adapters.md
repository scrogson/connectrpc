# BEAM HTTP adapters: can Plug carry Connect + gRPC + gRPC-Web?

Research for [#4](https://github.com/scrogson/connectrpc/issues/4). Sources are the actual
source trees of `mtrudel/bandit` (v1.12.4, HEAD `d1b7722`, 2026-08-18), `elixir-plug/plug`
(v1.21.0-dev, HEAD `473bd3c`, 2026-08-13), `elixir-plug/plug_cowboy` (v2.9.0),
`ninenines/cowboy` (HEAD `5c8535f`, 2026-07-28, ~2.14), and `elixir-grpc/grpc` (v1.0.3, HEAD
`bcef135`, 2026-08-19).

## Verdict

**No — not as charted.** Connect and gRPC-Web ride entirely on Plug on either adapter (both put
their trailers *inside the response body*), but native gRPC needs real HTTP/2 TRAILERS and
**Plug has no trailer API at all** — `Plug.Conn.Adapter` defines eleven callbacks and not one of
them sends trailers (`plug/lib/plug/conn/adapter.ex:74-206`). Cowboy can still do it through an
adapter-specific escape hatch (`:cowboy_req.stream_trailers/2` reached via `conn.adapter`),
whereas **Bandit cannot send trailers at all, by any route, public or private** — so
"Plug/Bandit" as the single transport for all three protocols is wrong today.

## Capability matrix

| Capability | Bandit 1.12.4 | Cowboy 2.14 + plug_cowboy 2.9 |
|---|---|---|
| **HTTP/2 over TLS (h2, ALPN)** | Yes. `Bandit.InitialHandler.alpn_protocol/1` matches `"h2"` (`lib/bandit/initial_handler.ex:52-59`). On by default (`lib/bandit.ex:301`, `enabled` defaults `true`). | Yes. `plug_cowboy` sets `alpn_preferred_protocols: ["h2", "http/1.1"]` (`lib/plug/cowboy.ex:293`) and starts `:cowboy_tls`. |
| **h2c, prior knowledge (cleartext)** | **Yes.** `sniff_wire/1` reads 3 bytes, and on `"PRI"` reads the rest of the `PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n` preface, then switches to `Bandit.HTTP2.Handler` (`lib/bandit/initial_handler.ex:62-84`). Works on `scheme: :http`. | **Yes.** `cowboy_http.erl:530` matches `<<"PRI * HTTP/2.0\r\n", _/bits>>` on stream 1 and calls `http2_upgrade/2` (line 533). |
| **h2c via `Upgrade: h2c`** | No. Not implemented (only preface sniffing above). Deprecated by RFC 9113 §3.1; gRPC clients use prior knowledge, so not blocking. | Yes. `is_http2_upgrade/3` + `http2_upgrade/2` (`cowboy_http.erl:958-1018`). |
| **SEND HTTP trailers — through `Plug.Conn`** | **No.** No callback exists in `Plug.Conn.Adapter` (`plug/lib/plug/conn/adapter.ex`). | **No.** Same — Plug is the blocker, not the adapter. |
| **SEND HTTP trailers — adapter-specific escape hatch** | **No.** `grep -ri trailer lib/` in Bandit finds only *receive*-side code and a header-name denylist; there is no send path in `Bandit.Adapter`, `Bandit.HTTPTransport` (a `@moduledoc false` protocol with 12 functions, none for trailers, `lib/bandit/http_transport.ex`), `Bandit.HTTP1.Socket`, or `Bandit.HTTP2.Stream`. | **Yes.** `:cowboy_req.stream_trailers/2` (`cowboy/src/cowboy_req.erl:91, 1001-1006`). Reachable from a Plug: `Plug.Conn.send_chunked/2` stores the post-`stream_reply` req back into the conn (`plug/lib/plug/conn.ex:524-530`; `plug_cowboy/lib/plug/cowboy/conn.ex:66-71`), so `{Plug.Cowboy.Conn, req} = conn.adapter; :cowboy_req.stream_trailers(map, req)` satisfies cowboy's `has_sent_resp := headers` guard. Wired through to a HEADERS frame with `fin` at `cowboy_http2.erl:851-867`. |
| **Trailers on HTTP/1.1** | n/a (no send path). | Yes, but conditional: cowboy only emits them if the request carried `TE: trailers` (`cowboy_http.erl:1369-1389, 1643-1649`). Correct per RFC; irrelevant to gRPC, which is HTTP/2-only. |
| **RECEIVE HTTP trailers** | **No.** HTTP/2 request trailers are logged and dropped: `Logger.warning("Ignoring trailers ...")` (`lib/bandit/http2/stream.ex:245-247`). HTTP/1 chunked trailers likewise: `Logger.warning("Encountered trailers in chunked request; ignoring")` (`lib/bandit/http1/socket.ex:293-297`). | **No.** `cowboy_http2.erl:458-459` — ``{ok, {trailers, _StreamID, _Trailers}, HTTP2Machine} -> %% @todo Propagate trailers.`` Same `@todo` in `cowboy_http3.erl:448-449`. `cowboy_stream_h.erl:257` only handles *outgoing* trailers. |
| *(does receiving matter?)* | **No.** gRPC requests are `Request-Headers *Length-Prefixed-Message EOS` — the client never sends trailers. Not a blocker for either adapter. | Same. |
| **Incremental request body (`Plug.Conn.read_body/2` loop)** | **Yes, genuinely incremental.** `Bandit.HTTP2.Stream.read_data/2` accumulates DATA frames until `:length` is exceeded, then returns `{:more, ...}`; a `:read_timeout` also yields `{:more, ...}` (`lib/bandit/http2/stream.ex:236-266`). Defaults `length: 8_000_000`, `read_timeout: 15_000`. `read_body(conn, length: 1)` returns after one DATA frame. | **Yes.** `Plug.Cowboy.Conn.read_req_body/2` loops `:cowboy_req.read_body/2` until `:length` bytes accumulate, then `{:more, ...}` (`lib/plug/cowboy/conn.ex:79-97`). Defaults `length: 8_000_000, read_length: 1_000_000, read_timeout: 15_000`. Cowboy returns as soon as `read_length` bytes are buffered **or** `period` elapses (`cowboy_req.erl:read_body/2`). |
| *Incremental-read caveat* | Adapter calls must come from the plug's own process: `raise "Adapter functions must be called by stream owner"` (`lib/bandit/adapter.ex:332-333`). | plug_cowboy hardcodes `%{length: read_length, period: read_timeout}` — cowboy's `length: auto, period: infinity` "deliver whatever arrives now" mode (`cowboy_stream_h.erl:161-172`) is **not reachable through Plug**. Workaround: pass a tiny `read_length`. |
| **Response streaming (`chunk/2`) blocks under backpressure?** | **Yes, on real HTTP/2 flow control.** `Bandit.HTTP2.Stream.send_data/3` splits on `send_window_size` and, if bytes remain, blocks in `receive {:bandit, {:send_window_update, delta}}` (`lib/bandit/http2/stream.ex:407-451`). | **Yes.** `:cowboy_req.stream_body/2` does `cast(Msg, Req), receive {data_ack, Pid} -> ok end` (`cowboy_req.erl:990-993`). The ack is withheld while the `connection_buffer_full` / `stream_buffer_full` alarms are on (`cowboy_stream_h.erl:233, 245-256`). |
| *Backpressure caveat* | **The block is bounded and fatal.** After `stream.read_timeout` it calls `stream_error!("Timeout waiting for space in the send_window", ..., flow_control_error())` (`lib/bandit/http2/stream.ex:439-449`). `read_timeout` is a hardcoded struct default of `15_000` (`lib/bandit/http2/stream.ex:51`) with **no configuration key** — it is not in `@http_2_keys` (`lib/bandit.ex:260`). A server-streaming RPC whose consumer stalls >15s is killed. | Unbounded wait (`%% @todo Do we need a timeout?`, `cowboy_req.erl:990`). Blocks indefinitely — the opposite failure mode, but the right one for long-lived RPC. |
| **HTTP/2 flow control surfaced?** | Hidden. Tunable only via `http_2_options: [default_local_settings: [...]]` (`lib/bandit.ex:177-186`). Note `Bandit.HTTP2.FlowControl.compute_recv_window/2` re-inflates the receive window to 2^31-1 whenever it drops below 2^30 (`lib/bandit/http2/flow_control.ex:12-32`) — i.e. **receive-side flow control is effectively disabled**; a fast client-streaming producer is not throttled by a slow handler. | Hidden. Tunable via `protocol_options: [initial_connection_window_size: ..., initial_stream_window_size: ..., max_frame_size_sent: ...]` (`cowboy_http2.erl:37-57`). Receive-side flow is genuinely coupled to reads: `cowboy_stream_h` emits `{flow, byte_size(Data)}` commands (`cowboy_stream_h.erl:93, 172, 186-187`). |
| **`Plug.Conn` mutation cost per chunk** | One shallow struct update per chunk: `chunk/2` returns `{:ok, nil, adapter}`, so `Plug.Conn.chunk/2` rebuilds the `Conn` and the `Bandit.Adapter` struct (metrics map updated) — `plug/lib/plug/conn.ex:560-565`. O(1), no body accumulation. | **Zero.** `Plug.Cowboy.Conn.chunk/2` returns bare `:ok`, and `Plug.Conn.chunk/2` matches `:ok -> {:ok, conn}` — the conn is not touched at all (`plug/lib/plug/conn.ex:561`). |
| **Can a *different* process write the stream?** | No — `validate_calling_process!/1` raises (`lib/bandit/adapter.ex:332`). | Not through Plug (cowboy's `cast/2` uses `self()`), but yes through a raw `:cowboy_loop` handler via `info/3`. This is exactly what elixir-grpc exploits. |

## How elixir-grpc does it today

**It bypasses Plug completely.** `grpc_server` has no `:plug` dependency at all — its deps are
`grpc_core`, `protobuf`, `cowboy ~> 2.14`, `cowlib`, `flow` (`grpc_server/mix.exs:34-49`), and
the only server adapter in the tree is `lib/grpc/server/adapters/cowboy.ex`. There is no Bandit
adapter and no Plug adapter.

1. **Raw cowboy handler.** `GRPC.Server.Adapters.Cowboy.Handler` declares
   `@behaviour :cowboy_loop` and `init/2` returns `{:cowboy_loop, req, state}`
   (`grpc_server/lib/grpc/server/adapters/cowboy/handler.ex:14, 30, 76-90`). It starts Cowboy
   with `:cowboy.start_clear` when no TLS creds are given (`adapters/cowboy.ex:36`), i.e. **h2c
   by prior knowledge**, and uses its own router middleware
   `GRPC.Server.Adapters.Cowboy.Router` instead of `Plug.Cowboy.Handler`.

2. **Trailers via the raw cowboy call.** `GRPC.Server.send_trailers/2`
   (`grpc_server/lib/grpc/server.ex:518-520`) → `Handler.stream_trailers(pid, trailers)` →
   `send(pid, {:stream_trailers, trailers})` → the `info/3` callback →
   **`:cowboy_req.stream_trailers(all_trailers, req)`**
   (`handler.ex:235-236, 251-254, 451-461`). The `send/2` hop exists precisely because the RPC
   runs in a *separate* process (`server_rpc_pid`, spawned at `handler.ex:66`) from the cowboy
   stream process — a shape Plug cannot express.

3. **gRPC-Web trailers are put in the body, not in HTTP trailers.**
   `stream_grpcweb_trailers/3` (`handler.ex:767-789`) serialises the trailers as a
   `k: v\r\n`-joined block, frames it with the MSB trailer flag `0b1000_0000`
   (`handler.ex:15`), and writes it with `:cowboy_req.stream_body(packed, :nofin, req)` —
   *"grpc_web requires trailers be sent as the last message block rather than in the HTTP
   trailers as javascript runtimes do not propagate trailers."* **This is the existence proof
   that gRPC-Web (and, by the same argument, Connect) needs no HTTP trailer API.**

4. **They also replaced Cowboy's stream handler.** `grpc_server/src/grpc_stream_h.erl` is a
   354-line fork of `cowboy_stream_h` whose header comment reads: *"This is almost same with
   cowboy_stream_h, but cowboy has two problems: 1. cowboy_req:read_body's length can't be auto
   and period can't be infinity together 2. cowboy_stream_h can't handle when body is empty and
   stream is fin."* It carries its own `stream_body_status :: normal | blocking | blocked`
   backpressure state. **Even at the raw-Cowboy layer they had to go one level lower still.**

**Upstream maintainers agree Plug is not enough.** Bandit issue
[#17](https://github.com/mtrudel/bandit/issues/17) (mtrudel): *"I don't think that gRPC is
really supportable via the Plug API."* Plug issue
[#1121](https://github.com/elixir-plug/plug/issues/1121) — "Need of a
`Plug.Conn.send_trailers/2` function", opened 2022-11, closed COMPLETED 2023-03-17 with **no
API shipped**; José Valim: *"I would wait for a use case outside of gRPC, given that is not
suitable for Plug anyway."* mtrudel in the same thread: *"With trailer support you could
kinda-sorta do part of the spec with Plug as it exists today, but it's pretty awkward."*

**Bandit trailer support was proposed and rejected within the last year.** PR
[mtrudel/bandit#602](https://github.com/mtrudel/bandit/pull/602), "Add
`Bandit.HTTP2.Stream.send_trailers/2` for HTTP/2 trailer HEADERS support", explicitly motivated
by *"trying to implement a gRPC server based on bandit"* — **CLOSED, not merged**. mtrudel:
*"I'm afraid that I won't consider this for inclusion unless it comes with accompanying HTTP/1
support... we need to do this properly."* The PR author's rebuttal is worth recording verbatim
because it is the crux of this whole ticket:

> `Plug.Conn` is a small finite-state machine with `state ∈ {:unset, :set, :set_chunked,
> :set_file, :file, :chunked, :sent, :upgraded}`. The state transitions assume "the response is
> sent" is a terminal event — once `:sent`, the connection is over. Trailers are a mid-response
> continuation: the response body has ended, but metadata is still being delivered. **Plug has
> no slot for this.**

## Risks

1. **Bandit is a hard blocker for native gRPC, with no workaround.** Not "undocumented but
   possible" — the bytes cannot be produced. `Bandit.HTTP2.Stream` has no trailer-send function;
   `Bandit.HTTPTransport` is `@moduledoc false` with no trailer verb; both would need
   patching, and upstream has said no pending HTTP/1 parity. Timeline: unknown. **Charting the
   architecture as "Plug/Bandit" and expecting gRPC to work is a dead end.**
2. **The Cowboy escape hatch is undocumented and unversioned.** Reaching into
   `conn.adapter` for the raw `req` couples us to `Plug.Cowboy.Conn`'s private representation
   (`@moduledoc false`, `lib/plug/cowboy/conn.ex:3`). It works because `send_chunked/2`
   round-trips the req through `Plug.Conn` — but nothing promises that. **UNVERIFIED
   empirically:** that cowboy cleanly terminates a stream already finished by
   `stream_trailers` when `Plug.Cowboy.Handler.init/2` subsequently returns `{:ok, req, _}`.
   That needs a 30-line prototype before anything is built on it.
3. **Bandit's 15-second send-window timeout is a correctness bug for streaming RPC.** A
   server-streaming response to a client that stops granting WINDOW_UPDATE for 15s is torn down
   with `FLOW_CONTROL_ERROR` (`lib/bandit/http2/stream.ex:439-449`). The value is hardcoded and
   not exposed in `@http_2_keys`. Even for the Connect and gRPC-Web paths — where Bandit is
   otherwise fine — long-lived server streams are at risk.
4. **Bandit does not throttle inbound streams.** `compute_recv_window/2` re-inflates to 2^31-1
   below a 2^30 floor, so client-streaming RPC has no receive backpressure; a fast client fills
   the handler's mailbox. Cowboy's `{flow, N}` commands are tied to actual `read_body` calls
   and do not have this property.
5. **Single-process-writer constraint.** Both adapters require response writes from the plug's
   own process. Bidi streaming where an independent GenServer produces output has to be
   inverted into a pump loop inside `call/2`. elixir-grpc avoids this only because it is a raw
   `:cowboy_loop` handler. This shapes the whole dispatch/streaming design and should be
   decided in #10, not discovered later.
6. **Neither adapter delivers request trailers.** Currently harmless (gRPC requests carry
   none), but it forecloses any future feature that wants them.
7. **`Plug.Conn.chunk/2` silently swallows empty chunks** (`plug/lib/plug/conn.ex:557-558`), so
   there is no Plug-level way to explicitly close a chunked response — it closes when `call/2`
   returns. Combined with the escape hatch, ordering (trailers, then return) must be exact.

## Recommendation

**Build on Plug, but make the transport a seam, and target Cowboy — not Bandit — for the gRPC
path.**

- **Connect and gRPC-Web: pure Plug, adapter-agnostic.** Both encode end-of-stream status inside
  the response body (elixir-grpc's own `stream_grpcweb_trailers/3` proves it), so
  `send_chunked/2` + `chunk/2` + `read_body/2` are sufficient. These work identically on Bandit
  and Cowboy today. Ship them first; they carry no adapter risk.
- **Native gRPC: define a narrow `Transport` behaviour** with one gRPC-only verb —
  `send_trailers(conn, headers)` — plus `stream_supported?/1`. Implement it for
  plug_cowboy via `:cowboy_req.stream_trailers/2` reached through `conn.adapter`; implement it
  for Bandit as `{:error, :unsupported}` that returns a clear "native gRPC requires
  plug_cowboy" error at startup, not at request time. This keeps the whole library one Plug
  while confining the ugliness to ~20 lines.
- **Do not fork or vendor an HTTP server, and do not write a raw adapter beneath Plug for v1.**
  elixir-grpc's path (raw `:cowboy_loop` + a forked `cowboy_stream_h`) is the price of full bidi
  gRPC with an out-of-process writer. That is a much larger project and it forfeits Plug,
  Phoenix, and the existing middleware ecosystem — the exact thing the charting decision was
  protecting. Note the ceiling honestly instead: **v1 gRPC over Plug covers unary and
  server-streaming well; client-streaming and bidi are constrained by the single-writer rule.**
- **Prototype three things before #10 locks the dispatch design** (each is small):
  (a) `:cowboy_req.stream_trailers/2` from inside a Plug, verified with `grpcurl` over h2c,
  including clean stream termination; (b) `Plug.Conn.read_body(conn, length: 5, read_length: 5)`
  in a loop against a streaming client on both adapters, to confirm gRPC message framing does
  not stall on the 15s `period`; (c) Bandit's 15s send-window timeout, to confirm it fires and
  to decide whether to file it upstream.
- **File two upstream issues regardless:** Bandit's unconfigurable send-window `read_timeout`,
  and a revival of Plug #1121 now that a concrete second implementation exists. Neither is on
  our critical path if the seam above is in place.
