# connectrpc

Connect, gRPC, and gRPC-Web for Elixir.

One Elixir service module, served over all three protocols. Protobuf encode/decode
is a [Rustler](https://github.com/rusterlium/rustler) NIF over
[buffa](https://github.com/anthropics/buffa), so protobuf editions, canonical JSON,
and wire conformance come along for free.

```
  Elixir service module
         |
  Elixir dispatch + 3 codecs   (connect / grpc / grpc-web)
         |
  Plug  (+ an adapter seam for HTTP trailers)
         |
  === NIF boundary ==========
         |
  buffa  (encode / decode / JSON / editions)
```

## Status

**Design phase. No code yet.**

The design is being charted in the open. Start at the
[wayfinder map](https://github.com/scrogson/connectrpc/issues?q=is%3Aissue+label%3Awayfinder%3Amap).

Done when [`connectconformance`](https://github.com/connectrpc/conformance) runs 3,600
default-config cases green with an empty known-failing file.

### A known constraint

Plug has no API for sending HTTP trailers, and native gRPC carries its status code in trailers.
Cowboy can emit them through an adapter-specific escape hatch; **Bandit cannot emit them at
all**. Connect and gRPC-Web are unaffected — both carry trailing metadata inside the response
body — so only native gRPC is affected. How this is abstracted, and which adapters end up
supported for which protocols, is still being decided.

## Why

The three protocols are far more alike than they look. They share a URL path
(`/pkg.Service/Method`) and identical protobuf payload bytes. They differ in only
two places: how a message is framed, and where the error goes.

|                | gRPC                | gRPC-Web                 | Connect                       |
| -------------- | ------------------- | ------------------------ | ----------------------------- |
| Transport      | HTTP/2 only         | HTTP/1.1 or HTTP/2       | HTTP/1.1, HTTP/2, HTTP/3      |
| Unary body     | 5-byte prefix + msg | 5-byte prefix + msg      | bare message (`curl` works)   |
| Errors carried | HTTP trailers       | trailer frame in body    | HTTP status + JSON body       |
| GET requests   | no                  | no                       | yes, for read-only methods    |

So backward compatibility is not a bolt-on. Write the dispatch core once, add three
small codecs, and select between them on `content-type`.

## License

Apache-2.0
