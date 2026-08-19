# PROTOTYPE — throwaway. Answers issue #9: "What does the code a user writes look like?"
#
# ASSUMPTION: /prototype's two branches (interactive logic app / UI variants) do not fit an
# API-surface question. This is source-shaped, not runnable. Nothing here executes; the
# artefact IS the surface. Judge it by reading it.
#
# Two rival sketches. They agree on almost everything and differ on ONE axis:
# how a streaming handler produces messages. That axis is the real decision, because it
# decides where backpressure comes from.

# ---------------------------------------------------------------------------
# The proto both sketches are written against
# ---------------------------------------------------------------------------
#
#   edition = "2023";
#   package greet.v1;
#
#   service GreetService {
#     rpc SayHello(HelloRequest) returns (HelloReply);              // unary
#     rpc CountDown(CountRequest) returns (stream Tick);            // server streaming
#     rpc Upload(stream Chunk) returns (UploadSummary);             // client streaming
#     rpc Chat(stream ChatMessage) returns (stream ChatMessage);    // bidi
#   }
#
#   message HelloRequest { string name = 1; }
#   message HelloReply   { string message = 1; }

# ===========================================================================
# SHARED — identical in both sketches
# ===========================================================================

# The generated behaviour. This is what makes a typo a compile error: `use Connect.Service`
# declares `@behaviour`, so `@impl true` on a misspelled name fails to compile, and a missing
# callback warns.
defmodule Greet.V1.GreetService.Server do
  @moduledoc "GENERATED — do not edit."

  @callback say_hello(Greet.V1.HelloRequest.t(), Connect.Context.t()) ::
              {:ok, Greet.V1.HelloReply.t()}
              | {:ok, Greet.V1.HelloReply.t(), Connect.Response.opts()}
              | {:error, Connect.Error.t()}

  # ...one @callback per method. The streaming ones differ per sketch; see below.
end

# The context. Passed explicitly as the second argument — never the process dictionary, and
# never a raw Plug.Conn (which would leak the transport and break the moment we are not on Plug).
defmodule Connect.Context do
  defstruct [
    :method,        # {"greet.v1.GreetService", "SayHello"}
    :protocol,      # :connect | :grpc | :grpc_web  — handlers should never care, but can
    :metadata,      # %{"authorization" => ["Bearer ..."]} — normalised across all 3 protocols
    :deadline,      # monotonic ms, or nil for none
    :peer           # %{address: {127, 0, 0, 1}, port: 54321, ssl: nil | %{...}}
  ]

  @doc "Milliseconds until the deadline, or `:infinity`. Nil-safe."
  def time_remaining(%__MODULE__{deadline: nil}), do: :infinity
  def time_remaining(%__MODULE__{deadline: d}), do: max(d - System.monotonic_time(:millisecond), 0)
end

# Errors. One struct, mapped by the codecs onto three very different error channels.
defmodule Connect.Error do
  defexception [:code, :message, :details, :metadata]

  # Connect's code names are canonical here; the gRPC numeric mapping is 1:1 and lives in the codec.
  @type code ::
          :canceled | :unknown | :invalid_argument | :deadline_exceeded | :not_found
          | :already_exists | :permission_denied | :resource_exhausted | :failed_precondition
          | :aborted | :out_of_range | :unimplemented | :internal | :unavailable
          | :data_loss | :unauthenticated

  def new(code, message, opts \\ []) do
    %__MODULE__{
      code: code,
      message: message,
      details: Keyword.get(opts, :details, []),   # Any-packed protobuf messages
      metadata: Keyword.get(opts, :metadata, %{}) # trailing metadata
    }
  end
end

# Mounting. Same in both sketches, and deliberately boring.
defmodule MyAppWeb.Router do
  use Phoenix.Router

  # Everything under /rpc is Connect / gRPC / gRPC-Web. Protocol is picked from content-type.
  forward "/rpc", Connect.Router,
    services: [MyApp.Greeter, MyApp.Billing],
    interceptors: [MyApp.AuthInterceptor, Connect.Interceptors.Telemetry]
end

# ===========================================================================
# SKETCH A — "Uniform returns". Streams are Enumerables, in and out.
# ===========================================================================
#
# Every one of the four RPC modes is the same shape:
#     fn(request, ctx) -> {:ok, reply} | {:error, %Connect.Error{}}
# where `request` is a message OR an Enumerable of messages, and `reply` is likewise.
# There is no third argument, ever. No special cases.

defmodule MyApp.Greeter.SketchA do
  use Connect.Service, service: Greet.V1.GreetService

  @impl true
  def say_hello(%Greet.V1.HelloRequest{name: ""}, _ctx) do
    {:error, Connect.Error.new(:invalid_argument, "name is required")}
  end

  def say_hello(%Greet.V1.HelloRequest{name: name}, ctx) do
    case Connect.Context.time_remaining(ctx) do
      t when t < 50 -> {:error, Connect.Error.new(:deadline_exceeded, "not enough time")}
      _ -> {:ok, %Greet.V1.HelloReply{message: "Hello, #{name}"}}
    end
  end

  # Server streaming: return a lazy Enumerable. The framework pulls it, so backpressure is
  # just... not producing the next element. Nothing to learn.
  @impl true
  def count_down(%Greet.V1.CountRequest{from: n}, _ctx) do
    ticks = Stream.map(n..1//-1, &%Greet.V1.Tick{value: &1})
    {:ok, ticks}
  end

  # Client streaming: receive an Enumerable, fold it.
  @impl true
  def upload(chunks, _ctx) do
    total = Enum.reduce(chunks, 0, fn %Greet.V1.Chunk{data: d}, acc -> acc + byte_size(d) end)
    {:ok, %Greet.V1.UploadSummary{bytes: total}}
  end

  # Bidi: Enumerable in, Enumerable out. Genuinely the same shape as the other three.
  @impl true
  def chat(incoming, _ctx) do
    {:ok, Stream.map(incoming, &%Greet.V1.ChatMessage{text: String.upcase(&1.text)})}
  end

  # Trailing metadata on success, when you need it.
  def say_hello_with_trailers(req, _ctx) do
    {:ok, %Greet.V1.HelloReply{message: "hi #{req.name}"}, metadata: %{"x-cost" => ["3"]}}
  end
end

# WHAT SKETCH A CANNOT DO
#
#   - Observe the client hanging up mid-stream. A lazy Enumerable has no channel to learn
#     "the peer is gone"; it just gets garbage collected when the framework stops pulling.
#     Any cleanup a handler owns (a DB cursor, a file handle, a subscription) has to be
#     wrapped in Stream.resource/3 and hope the after-fun runs.
#   - Report a mid-stream error cleanly. Once the first element is emitted the response is
#     committed; raising inside the Stream is the only signal, and it reads as a crash.
#   - Apply backpressure it can see. It is implicit and invisible: the handler cannot tell a
#     slow consumer from a fast one, so it cannot shed load or downgrade.

# ===========================================================================
# SKETCH B — "Explicit stream handle". Streaming handlers are handed a writer.
# ===========================================================================
#
# Unary stays the same as Sketch A. Streaming methods take a third argument, a
# %Connect.Stream{}, and push into it. `send/2` blocks under HTTP/2 flow control and
# returns {:error, :closed} when the peer is gone.

defmodule MyApp.Greeter.SketchB do
  use Connect.Service, service: Greet.V1.GreetService

  # Unary: identical to Sketch A.
  @impl true
  def say_hello(%Greet.V1.HelloRequest{name: name}, _ctx) do
    {:ok, %Greet.V1.HelloReply{message: "Hello, #{name}"}}
  end

  # Server streaming: push, and check.
  @impl true
  def count_down(%Greet.V1.CountRequest{from: n}, _ctx, stream) do
    Enum.reduce_while(n..1//-1, :ok, fn i, _ ->
      # send/2 blocks while the peer's flow-control window is full. That IS the backpressure,
      # and it is visible: you know you are being throttled because you are sitting here.
      case Connect.Stream.send(stream, %Greet.V1.Tick{value: i}) do
        :ok -> {:cont, :ok}
        {:error, :closed} -> {:halt, :closed}   # client hung up. Stop work, release resources.
      end
    end)
    |> case do
      :ok -> {:ok, metadata: %{"x-ticks" => [to_string(n)]}}
      :closed -> :ok   # nothing to send; the response is already gone
    end
  end

  # Client streaming: pull, explicitly.
  @impl true
  def upload(_req, _ctx, stream) do
    total =
      stream
      |> Connect.Stream.recv()          # an Enumerable, but one you opted into
      |> Enum.reduce(0, fn c, acc -> acc + byte_size(c.data) end)

    {:ok, %Greet.V1.UploadSummary{bytes: total}}
  end

  # Bidi: both directions on the same handle.
  @impl true
  def chat(_req, _ctx, stream) do
    stream
    |> Connect.Stream.recv()
    |> Enum.reduce_while(:ok, fn msg, _ ->
      reply = %Greet.V1.ChatMessage{text: String.upcase(msg.text)}

      case Connect.Stream.send(stream, reply) do
        :ok -> {:cont, :ok}
        {:error, :closed} -> {:halt, :ok}
      end
    end)

    :ok
  end

  # Mid-stream failure is expressible, because you are still in control when it happens.
  def count_down_that_can_fail(%{from: n}, _ctx, stream) do
    Enum.each(n..1//-1, fn i ->
      if i == 3 do
        # Explicit: terminate the stream with a real error the client can read.
        Connect.Stream.close_with_error(
          stream,
          Connect.Error.new(:internal, "counter exploded")
        )
      else
        Connect.Stream.send(stream, %Greet.V1.Tick{value: i})
      end
    end)
  end
end

# WHAT SKETCH B COSTS
#
#   - Arity is not uniform. Unary is /2, streaming is /3. The generated behaviour papers over
#     it (each @callback has the right arity) but a reader sees two shapes, not one.
#   - It is imperative. `reduce_while` over a side-effecting send is not the prettiest Elixir,
#     and it is noticeably longer than Sketch A for the happy path.
#   - It is easy to forget to check the send result, and the failure is silent-ish: you keep
#     computing for a client that left.

# ===========================================================================
# THE FORK, STATED PLAINLY
# ===========================================================================
#
# Sketch A is prettier, shorter, and uniform across all four modes.
# Sketch B is honest about the three things that actually go wrong in production streaming:
#   the client hangs up, the consumer is slow, the handler fails after committing.
#
# A is better Elixir to read. B is better Elixir to operate.

# ===========================================================================
# SKETCH C — "Stream lives in the context". Proposed by scrogson, and it wins.
# ===========================================================================
#
# Keep A's uniform /2 arity. Get B's honesty. The stream handle rides inside %Connect.Context{}
# and the API takes the context.
#
# Precedent: this is exactly Plug. `conn` carries the adapter; you call Plug.Conn.chunk(conn, x).
# Nothing here is novel to an Elixir developer.

defmodule MyApp.Greeter.SketchC do
  use Connect.Service, service: Greet.V1.GreetService

  # Unary — unchanged from both other sketches.
  @impl true
  def say_hello(%Greet.V1.HelloRequest{name: ""}, _ctx) do
    {:error, Connect.Error.new(:invalid_argument, "name is required")}
  end

  def say_hello(%Greet.V1.HelloRequest{name: name}, _ctx) do
    {:ok, %Greet.V1.HelloReply{message: "Hello, #{name}"}}
  end

  # Server streaming — /2, same as everything else. Output pushes through ctx.
  @impl true
  def count_down(%Greet.V1.CountRequest{from: n}, ctx) do
    Enum.reduce_while(n..1//-1, :ok, fn i, _ ->
      case Connect.send(ctx, %Greet.V1.Tick{value: i}) do
        :ok -> {:cont, :ok}
        {:error, :closed} -> {:halt, :closed}   # peer left; stop working, release resources
      end
    end)

    {:ok, metadata: %{"x-ticks" => [to_string(n)]}}
  end

  # Client streaming — the INPUT is the first argument, as an Enumerable. Output is the return.
  @impl true
  def upload(chunks, _ctx) do
    total = Enum.reduce(chunks, 0, fn c, acc -> acc + byte_size(c.data) end)
    {:ok, %Greet.V1.UploadSummary{bytes: total}}
  end

  # Bidi — Enumerable in as the argument, push out through ctx. Still /2.
  @impl true
  def chat(incoming, ctx) do
    Enum.reduce_while(incoming, :ok, fn msg, _ ->
      reply = %Greet.V1.ChatMessage{text: String.upcase(msg.text)}

      case Connect.send(ctx, reply) do
        :ok -> {:cont, :ok}
        {:error, :closed} -> {:halt, :ok}
      end
    end)

    :ok
  end

  # Mid-stream failure stays expressible.
  def count_down_that_can_fail(%{from: n}, ctx) do
    Enum.each(n..1//-1, fn i ->
      if i == 3 do
        Connect.close_with_error(ctx, Connect.Error.new(:internal, "counter exploded"))
      else
        Connect.send(ctx, %Greet.V1.Tick{value: i})
      end
    end)
  end
end

# THE RULE THAT MAKES SKETCH C COHERENT
#
#   INPUT  always arrives as the first argument.
#            unary / server-streaming -> a message
#            client-streaming / bidi  -> an Enumerable of messages
#
#   OUTPUT depends on cardinality.
#            one response  -> return {:ok, reply}
#            many responses -> push with Connect.send(ctx, msg)
#
# That is not arbitrary. It mirrors the proto: `stream` on the request side becomes an
# Enumerable argument, `stream` on the response side becomes a push API. A reader who knows
# the .proto can predict the handler shape without looking it up.

# THE ONE REAL COST
#
# In Sketch B, calling send/2 from a unary handler was structurally impossible — you were
# never handed a stream. In Sketch C the ctx is always there, so `Connect.send(ctx, msg)` in a
# unary handler is a runtime error rather than an unwritable line.
#
# Mitigation, and it is a good one: the generated behaviour types the context differently per
# method, so Dialyzer catches it statically.
#
#     @callback say_hello(HelloRequest.t(), Connect.Context.unary()) :: ...
#     @callback count_down(CountRequest.t(), Connect.Context.streaming()) :: ...
#
# At runtime, Connect.send/2 against a unary context raises ArgumentError with a message that
# names the method — it is a programmer error, not a condition to handle.
#
# Secondary cost: %Connect.Context{} stops being inert data. It now holds a live transport
# reference, so Inspect output carries a pid/ref and shipping a ctx to another process is
# meaningless-to-dangerous. Same caveat as Plug.Conn, and the ecosystem already lives with it.
