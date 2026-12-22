# MoonBack

MoonBack is an async web backend framework for MoonBit.

It provides a small routing layer, composable application modules, middleware,
typed request helpers, response helpers, graceful shutdown hooks, and
module-scoped dependency injection.

## Features

- Async HTTP server integration through `moonbitlang/core/async`
- Module-based app composition with `Module` and `ModuleContext`
- Route registration for `GET`, `POST`, and arbitrary HTTP methods
- Middleware chaining
- Shutdown notification and opt-in cancellation for long-lived handlers
- Typed query parameter and cookie helpers
- Response helpers for text, type-safe HTML, JSON, empty responses, and WebSocket upgrade
- App lifecycle cleanup with `ctx.on_close`
- Module-only dependency injection using `TypedKey`
- Typed custom application configuration values
- Optional app mounting for composing independent apps

## Installation

MoonBack 0.10.0 uses the `moonbitlang/core/async` packages bundled with MoonBit
1.0.0-rc1. The included examples use the local MoonBack module through
`moon.work`. To use this checkout in an app, include the app and the local
`moonback/` module as members in the same `moon.work`, and declare MoonBack in
the app's `moon.mod`.

```moonbit
import {
  "moonbitlang/moonback@0.10.0",
}

preferred_target = "native"
```

The workspace resolves the dependency to the local checkout. The published
0.8.11 release still uses the standalone async module.

Core async packages are experimental. When you import one directly, list it
in `allow-experimental-packages` in the same `moon.pkg`.

```moonbit
options(
  "allow-experimental-packages": ["moonbitlang/core/async"],
)
```

## Migrating from `hackwaly/moonback`

Starting with version 0.8.2, MoonBack is published as
`moonbitlang/moonback`. Replace the old dependency in `moon.mod`:

```moonbit
import {
  "moonbitlang/moonback@0.8.2",
}
```

Application source code can continue to use the `@moonback` package alias.
If you import an experimental middleware directly, update its full package
path from `hackwaly/moonback/middlewares/...` to
`moonbitlang/moonback/middlewares/...` as well.

## Quick start

```moonbit
async fn main {
  let app = @moonback.App(ctx => {
    ctx.get("/", (_req, res) => {
      res.send_text("Hello, MoonBack!")
    })
  })
  defer app.close()

  let server = @moonback.listen(port=3000)
  println("Server listening on \{server.local_addr()}")
  app.serve(server)
}
```

Run it with:

```bash
moon run .
```

Then open:

```text
http://127.0.0.1:3000/
```

## Modules

A `Module` is a reusable unit of application initialization. Modules register
routes, middleware, mounted apps, close hooks, and dependencies.

```moonbit
let posts_module : @moonback.Module = @moonback.Module(ctx => {
  ctx.get("/posts", list_posts)
  ctx.get("/posts/:id", show_post)
})

let admin_module : @moonback.Module = @moonback.Module(ctx => {
  ctx.add_middleware(require_admin)
  ctx.get("/admin/users", list_users)
})

async fn main {
  let app = @moonback.App(ctx => {
    ctx.use_(posts_module)
    ctx.use_(admin_module)
  })
  defer app.close()

  let server = @moonback.listen(port=3000)
  app.serve(server)
}
```

`ctx.use_` initializes the child module immediately in the same app context.

## Routing

MoonBack supports static paths, named parameters, and catch-all routes.

```moonbit
ctx.get("/", (_req, res) => {
  res.send_text("home")
})

ctx.get("/posts/:id", (req, res) => {
  let id = req.params["id"]
  res.send_text("post \{id}")
})

ctx.add_route(@http.Put, "/posts/:id", update_post)
```

When using `add_route` from your own package, import
`moonbitlang/core/async/http` and refer to methods as `@http.Get`, `@http.Put`,
and so on.

Supported helpers:

```moonbit
ctx.get(path, handler)
ctx.post(path, handler)
ctx.add_route(method, path, handler)
```

## Requests

Handlers receive a `Request` and a `Responder`.

```moonbit
ctx.get("/search", (req, res) => {
  let q = match req.query().get("q") {
    Some(q) => q
    None => ""
  }
  let cookies = req.cookie()
  let has_session = match cookies.get("session") {
    Some(_) => true
    None => false
  }
  let ip = match req.ip() {
    Some(ip) => ip.to_string()
    None => ""
  }

  res.send_json({
    "query": q,
    "has_session": has_session,
    "ip": ip,
  })
})
```

Useful request APIs:

- `req.meth`
- `req.path`
- `req.search`
- `req.headers`
- `req.params`
- `req.body.text()`
- `req.body.binary()`
- `req.body.json()`
- `req.app()`
- `req.query()`
- `req.cookie()`
- `req.ip()`
- `req.ips()`

MoonBack cancels the in-flight handler when it observes that the client
connection has been closed. This lets long-running handlers stop promptly and
release server-side resources instead of continuing work for a client that can
no longer receive the response.

Disconnects are observed through request or response I/O, such as an I/O error
while reading the request body or writing the response. If a handler does not
read the request body and does not write a response, there may be no I/O
operation that can discover the disconnect. Long-running or expensive handlers
should consume `req.body` when they need MoonBack to notice clients that close
the connection before the declared body has been fully sent.

## Responses

Use `Responder` helpers for common response types:

```moonbit
res.send_text("ok")
res.send_html(@moonback.Html::raw("<h1>Hello</h1>"))
res.send_json({ "ok": true })
res.send_void(status=204)
```

`send_html` accepts `Html` instead of a plain `String`, so escaped content and
trusted raw markup are explicit:

```moonbit
let page = @moonback.Html(builder => {
  let title = "Hello, <MoonBack>"
  builder <+ "<h1>\{title}</h1>"
})

res.send_html(page)
```

Use `Html::escape` for dynamic text and `Html(raw=...)` only for markup you
already trust.

For streaming responses, use `respond`:

```moonbit
ctx.get("/stream", (_req, res) => {
  let w = res.respond(status=200, headers={ "Content-Type": "text/plain" })
  w.write(b"first line\n")
  w.flush()
  w.write(b"second line\n")
})
```

Response writers use `@io.BinaryWriter`: write bytes directly, or wrap the
writer in `@io.Utf8Writer` from `moonbitlang/core/async/io` to write strings.

## WebSocket

Use `Responder::upgrade` to upgrade an HTTP request to a WebSocket connection.
After the upgrade succeeds, do not send an HTTP response from the handler; use
the returned `@websocket.Conn` for bidirectional communication.

Add the WebSocket package to your `moon.pkg` when you need to handle messages:

```moonbit
import {
  "moonbitlang/core/async/websocket",
  "moonbitlang/moonback",
}

options(
  "allow-experimental-packages": ["moonbitlang/core/async/websocket"],
)
```

Register a WebSocket route like any other route:

```moonbit
async fn serve_websocket(
  req : @moonback.Request,
  res : @moonback.Responder,
) -> Unit {
  let ws = res.upgrade(req)
  defer ws.close()

  try {
    for ;; {
      let msg = ws.recv()
      match msg.kind {
        Text => {
          let text = msg.text.read_all()
          ws.send_text("echo: \{text}")
        }
        Binary => {
          let data = msg.read_all()
          ws.send_binary(data)
        }
      }
    }
  } catch {
    @websocket.ConnectionClosed(_, _) => ()
    err => raise err
  }
}

let app = @moonback.App(ctx => {
  ctx.get("/ws", serve_websocket)
})
```

The returned WebSocket connection is valid only during request handling. Do not
store it after the handler finishes.

Wrap the handler with [`cancel_on_shutdown().apply(...)`](#middleware) when it
should stop as soon as graceful shutdown begins.

## Middleware

A middleware wraps the next handler.

```moonbit
let log_requests = @moonback.Middleware(next => {
  (req, res) => {
    println("\{req.meth} \{req.path}")
    next(req, res)
  }
})

let app = @moonback.App(ctx => {
  ctx.add_middleware(log_requests)
  ctx.get("/", (_req, res) => res.send_text("ok"))
})
```

Middleware is applied in registration order.

Use `Middleware::apply` to wrap an individual handler. For example,
`cancel_on_shutdown` cancels the wrapped handler when the request's serving app
begins shutting down, without waiting for `Config.stop_timeout`. This is useful
for long-lived streaming responses and WebSockets. Interrupted HTTP connections
are closed without finalizing the response:

```moonbit
ctx.get(
  "/events",
  @moonback.cancel_on_shutdown().apply((_req, res) => {
    let w = res.respond(
      status=200,
      headers={ "Content-Type": "text/event-stream" },
    )
    for ;; {
      w.write(b"data: ping\n\n")
      w.flush()
      @async.sleep(1000)
    }
  }),
)
```

To apply the same policy to every request, register it as app middleware:

```moonbit
ctx.add_middleware(@moonback.cancel_on_shutdown())
```

Put handler cleanup in `defer` or `errdefer`, which still run on cancellation.
See [cancellation and graceful shutdown](#cancellation-and-graceful-shutdown)
for shutdown notification and cleanup behavior.

## Dependency injection

MoonBack dependency injection is intentionally available only during module
initialization through `ModuleContext`. Handlers should capture dependencies
from module initialization instead of resolving them from `App` or `Request`.

Define a typed key:

```moonbit
struct Greeter {
  prefix : String
}

extenum @moonback.TypedBox += {
  GreeterDependency(Greeter)
}

let greeter_key : @moonback.TypedKey[Greeter] = @moonback.TypedKey(
  name="greeter",
  box=greeter => GreeterDependency(greeter),
  unbox=err => {
    match err {
      GreeterDependency(greeter) => Some(greeter)
      _ => None
    }
  },
)
```

Provide and require it from modules:

```moonbit
let greeter_module : @moonback.Module = @moonback.Module(ctx => {
  let greeter = ctx.require(greeter_key)

  ctx.get("/", (_req, res) => {
    res.send_text("\{greeter.prefix}, MoonBack!")
  })
})

let app = @moonback.App(ctx => {
  ctx.provide(greeter_key, { prefix: "Hello" })
  ctx.use_(greeter_module)
})
```

Available APIs:

```moonbit
ctx.provide(key, value)
ctx.resolve(key)
ctx.require(key)
```

`provide` fails on duplicate dependencies. `require` fails when a dependency is
missing. `resolve` returns `None` when a dependency is missing.

See `../examples/dependency_injection` for a complete runnable example.

## Request userdata

`TypedKey` can also be used for request-scoped userdata, which is useful for
middleware that computes values for later handlers.

```moonbit
req.ctx.set_userdata(key, value)
req.ctx.get_userdata(key)
```

Dependency injection and request userdata use the same key type, but different
stores and lifetimes:

- dependencies are app-scoped and module-initialization only
- userdata is request-scoped

## App configuration

```moonbit
let app = @moonback.App(
  root_module(),
  config=@moonback.Config(
    trust_proxy=true,
    max_connections=1024,
    stop_timeout=5.0,
  ),
)
```

Config fields:

- `trust_proxy`: use proxy headers such as `X-Forwarded-For`
- `max_connections`: limit concurrent accepted connections
- `stop_timeout`: grace period for in-flight connections on cancellation, in
  seconds; defaults to `30`. A value of `0` or less skips the grace period.
  Handlers wrapped in `cancel_on_shutdown` are cancelled at shutdown start.

You can also attach typed custom values to app configuration. Custom config
uses the same `TypedKey` pattern as dependency injection and request userdata,
but values are stored on `Config` and are available through `app.config()`.

```moonbit
extenum @moonback.TypedBox += {
  UploadRoot(String)
}

let upload_root_key : @moonback.TypedKey[String] = @moonback.TypedKey(
  name="upload_root",
  box=root => UploadRoot(root),
  unbox=boxed => {
    match boxed {
      UploadRoot(root) => Some(root)
      _ => None
    }
  },
)

let app = @moonback.App(
  root_module(),
  config=@moonback.Config(
    custom=[
      @moonback.Config::custom(upload_root_key, "/srv/uploads"),
    ],
  ),
)

let upload_root = app.config().get_custom(upload_root_key)
```

## Cleanup hooks

Register cleanup callbacks with `ctx.on_close`:

```moonbit
let app = @moonback.App(ctx => {
  let db = connect_db()
  ctx.on_close(() => db.close())
})

defer app.close()
```

Close hooks run in reverse registration order.

`app.close()` runs these hooks; it does not initiate graceful server shutdown
or notify shutdown waiters. Cancel `app.serve(...)` and let it finish before
closing the app, as in the `defer app.close()` examples above.

## Cancellation and graceful shutdown

MoonBack uses `moonbitlang/core/async`. Cancellation bypasses `catch` blocks
and still runs `defer` and `errdefer`. Put resource cleanup in those blocks
instead of catch-all error handlers. Async cleanup that must complete after
cancellation needs `@async.protect_from_cancel`, ideally with a bounded timeout.

Cancelling `app.serve(listener)` stops accepting connections and closes the
listener unless `take_ownership=false`. In-flight requests, including WebSocket
handlers, can finish within `Config.stop_timeout` by default; any remaining
handlers are cancelled when that grace period expires. Handlers wrapped in
`cancel_on_shutdown` are cancelled at shutdown start instead. Serving exits
early when all connections finish, and the original cancellation propagates
to the caller.

When `app.serve(...)` begins shutting down because of cancellation or an error,
it sets the app's shutdown state and wakes all shutdown waiters before waiting
for in-flight connections. The grace period applies to cancellation; an error
also triggers the notification but skips that grace period.

- `app.shutdown_requested()` returns whether shutdown has begun.
- `app.wait_for_shutdown_requested()` waits for shutdown to begin, or returns
  immediately if it has already begun.

These APIs observe shutdown; they do not initiate it or wait for it to finish.
Inside a handler, use `req.app()` to access the serving app. The shutdown state
stays set: calling `serve` again on that app panics, so create a new `App` to
restart the server.

The [graceful shutdown example](../examples/graceful_shutdown) serves a finite
stream at `/` and a WebSocket at `/ws` wrapped in `cancel_on_shutdown`. Run it
from the repository root:

```bash
moon run examples/graceful_shutdown
```

Open `http://127.0.0.1:3000/` and watch the browser console for WebSocket messages.
Press Ctrl+C while the response is streaming: the WebSocket handler is cancelled
at shutdown start, the HTTP stream can finish within the grace period, and
`defer app.close()` runs the cleanup hook.

Use `@async.handle_cancellation` only when you intentionally need to observe or
handle cancellation. A `None` result means cancellation occurred; the task
remains cancelled, so further unprotected async operations are still cancellable.
Do not use `@async.is_cancellation_error`, which is deprecated.

Waiting for a separately cancelled task is different: `task.wait()` raises the
ordinary error `@async.WaitedTaskAlreadyCancelled`. Catch that error when waiting for a task
you deliberately cancelled. Unhandled ordinary errors from request handlers
still receive MoonBack's normal error handling, rather than being treated as
cancellation of the request itself.

## Mounting apps

Mount another app under a path:

```moonbit
let api = @moonback.App(ctx => {
  ctx.get("/health", (_req, res) => res.send_text("ok"))
})

let app = @moonback.App(ctx => {
  ctx.mount("/api", api)
})
```

Mounted apps keep their own routes and middleware. By default, their unhandled
errors propagate through the parent app's middleware and final error boundary,
so application-wide error handling can be registered once on the parent.

Mounted handlers retain the request's serving app in `req.app()`. Consequently,
`cancel_on_shutdown` registered inside a mounted app observes the serving
parent's shutdown, rather than a separate shutdown state on the mounted app.
The mounted app's own shutdown state is not changed by the parent's shutdown.

Use `error_mode=Isolate` when a mounted app should handle its own unhandled
errors instead:

```moonbit
ctx.mount("/api", api, error_mode=@moonback.Isolate)
```

By default, the parent app owns and closes the mounted app. Set
`take_ownership=false` when its lifecycle is managed elsewhere.

## Development

Useful commands:

```bash
moon update
moon check
moon test
moon fmt
moon info
```

`moon info` updates `pkg.generated.mbti`, which records the public API surface.

## License

Licensed under the [Apache License 2.0](LICENSE).

## Embedded static assets

`moonbitlang/moonback/middlewares/unstable_static` can serve files embedded in
a native executable, such as the frontend assets generated by `warren build
--bundle`, without a separate static directory:

```moonbit
ctx.add_middleware(
  @static.from_assets(
    warren_assets(), // Map[String, Bytes], keyed by paths such as /index.js
    rewrite_trailing_slash_index=true,
  ),
)
```

`from_assets` copies the asset map and supports GET/HEAD, MIME types, directory
indexes, and `history_fallback` like `new(root=...)`. Missing resources fall
through to application routes. Asset keys are decoded absolute URL paths;
request paths are percent-decoded once for both memory and filesystem sources.
