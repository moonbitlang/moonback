///|
suberror IdleKeepAliveHandledTimeout

///|
suberror IdleKeepAliveCancelTimeout

///|
suberror BodyDisconnectCancelTimeout

///|
suberror BodyResponseTimeout

///|
suberror CloseBeforeResponseTimeout

///|
suberror CloseCancellationTimeout

///|
suberror UnusableReuseTimeout

///|
suberror HandlerFailure

///|
extend TrackedServerConnection with @io.BinaryWriter::{write}

///|
struct NoopWriteFlusher {
  controller : @io.BinaryWriterController
}

///|
impl @io.BinaryWriter for NoopWriteFlusher

///|
impl @io.BinaryWriterImpl for NoopWriteFlusher with fn name(_self) {
  "NoopWriteFlusher"
}

///|
impl @io.BinaryWriterImpl for NoopWriteFlusher with fn flush_partial_data(_self) {
  ()
}

///|
impl @io.BinaryWriterImpl for NoopWriteFlusher with fn get_controller(self) {
  self.controller
}

///|
impl @io.BinaryWriterImpl for NoopWriteFlusher with fn raw_write_impl(
  _self,
  _buf,
  offset~,
  len~,
) {
  let _ = offset
  len
}

///|
impl Flusher for NoopWriteFlusher with fn flush(_self) -> Unit {
  ()
}

///|
impl WriteFlusher for NoopWriteFlusher

///|
async fn run_with_fake_responder(app : App) -> Array[Int32] {
  let statuses = []
  let writer = NoopWriteFlusher::{ controller: @io.BinaryWriterController(), }
  @async.with_task_group(group => {
    let req : Request = {
      ctx: Context::new(app, Mock),
      meth: Get,
      path: "/",
      search: None,
      headers: Headers::default(),
      params: {},
      body: { group, state: Unbuffered, },
    }
    app.handle_request(
      req,
      Responder((status, _headers) => {
        statuses.push(status)
        writer
      }),
    )
  })
  statuses
}

///|
async fn with_tracked_server_connection(
  f : async (TrackedServerConnection, @socket.Tcp) -> Unit,
) -> Unit {
  let server = listen(port=0)
  defer server.close()
  @async.with_task_group(group => {
    let accept_task = group.spawn(() => server.accept())
    let client = @socket.Tcp::connect_to_host(
      "127.0.0.1",
      port=server.local_addr().port,
    )
    defer client.close()
    let conn = accept_task.wait()
    defer conn.close()
    f(TrackedServerConnection::new(conn), client)
  })
}

///|
async test "tracked connection notifies close handlers on client disconnect" {
  with_tracked_server_connection((conn, _client) => {
    let mut closed = false
    let _unsubscribe = conn.on_close(() => closed = true)
    conn.notify_client_disconnected()
    assert_true(conn.is_client_disconnected())
    assert_true(conn.is_unusable())
    assert_true(closed)
  })
}

///|
async test "handle request sends 500 when handler fails before response" {
  let app = App(
    Module(ctx => ctx.get("/", (_req, _res) => raise HandlerFailure)),
  )
  defer app.close()
  @test.assert_eq(run_with_fake_responder(app), [500])
}

///|
async test "handle request does not send 500 after response started" {
  let app = App(
    Module(ctx => {
      ctx.get("/", (_req, res) => {
        res.send_void(status=204)
        raise HandlerFailure
      })
    }),
  )
  defer app.close()
  @test.assert_eq(run_with_fake_responder(app), [204])
}

///|
async test "handler reader error is not treated as tracked disconnect" {
  let app = App(
    Module(ctx => ctx.get("/", (_req, _res) => raise @io.UnexpectedEof)),
  )
  defer app.close()
  with_tracked_server_connection((conn, client) => {
    client.write(b"GET / HTTP/1.1\r\nHost: localhost\r\n\r\n")
    let raw_req = conn.read_request()
    conn.notify_client_disconnected()
    @async.with_task_group(group => {
      let req : Request = {
        ctx: Context::new(
          app,
          Normal(raw_req, conn, @socket.Addr::parse("127.0.0.1:0")),
        ),
        meth: Get,
        path: "/",
        search: None,
        headers: Headers::default(),
        params: {},
        body: { group, state: Unbuffered, },
      }
      let writer = NoopWriteFlusher::{
        controller: @io.BinaryWriterController(),
      }
      try
        app.handle_request(req, Responder((_status, _headers) => writer))
      catch {
        @io.UnexpectedEof => ()
        err => raise err
      } noraise {
        _ => fail("expected UnexpectedEof")
      }
    })
  })
}

///|
fn assert_incorrect_body_length(err : Error) -> Unit raise {
  match err {
    @io.WriterError::TransportError(cause, ..) =>
      assert_incorrect_body_length(cause)
    _ => assert_true(err.to_string().has_suffix(".IncorrectBodyLength"))
  }
}

///|
async test "tracked connection does not treat long response body as client disconnect" {
  with_tracked_server_connection((conn, _client) => {
    let mut closed = false
    let _unsubscribe = conn.on_close(() => closed = true)
    conn.send_response(200, "OK", extra_headers={ "Content-Length": "1" })
    try conn.write(b"too long") catch {
      err => assert_incorrect_body_length(err)
    } noraise {
      _ => fail("expected IncorrectBodyLength")
    }
    assert_true(conn.is_unusable())
    assert_true(!conn.is_client_disconnected())
    assert_true(!closed)
  })
}

///|
async test "tracked connection does not treat short response body as client disconnect" {
  with_tracked_server_connection((conn, _client) => {
    let mut closed = false
    let _unsubscribe = conn.on_close(() => closed = true)
    conn.send_response(200, "OK", extra_headers={ "Content-Length": "2" })
    conn.write(b"x")
    try conn.end_response() catch {
      err => assert_incorrect_body_length(err)
    } noraise {
      _ => fail("expected IncorrectBodyLength")
    }
    assert_true(conn.is_unusable())
    assert_true(!conn.is_client_disconnected())
    assert_true(!closed)
  })
}

///|
async test "serve stops reusing connection after handler makes connection unusable" {
  let mut second_handled = false
  let app = App(
    Module(ctx => {
      ctx.get("/bad", (_req, res) => {
        let writer = res.respond(status=200, headers={ "Content-Length": "1" })
        try writer.write(b"too long") catch {
          err => assert_incorrect_body_length(err)
        } noraise {
          _ => fail("expected IncorrectBodyLength")
        }
      })
      ctx.get("/second", (_req, res) => {
        second_handled = true
        res.send_text("second")
      })
    }),
  )
  defer app.close()
  @async.with_task_group(group => {
    let server = listen(port=0)
    let serve_task = group.spawn(() => app.serve(server))
    let conn = @socket.Tcp::connect_to_host(
      "127.0.0.1",
      port=server.local_addr().port,
    )
    defer conn.close()
    conn.write(
      @utf8.encode(
        "GET /bad HTTP/1.1\r\nHost: 127.0.0.1:\{server.local_addr().port}\r\nConnection: keep-alive\r\n\r\n",
      ),
    )
    conn.write(
      @utf8.encode(
        "GET /second HTTP/1.1\r\nHost: 127.0.0.1:\{server.local_addr().port}\r\nConnection: close\r\n\r\n",
      ),
    )
    @async.with_timeout(
      1000,
      () => ignore(conn.read_all()),
      error=UnusableReuseTimeout,
    ) catch {
      err if is_transport_disconnect(err) => ()
      err => raise err
    }
    assert_true(!second_handled)
    serve_task.cancel()
    serve_task.wait() catch {
      @async.WaitedTaskAlreadyCancelled => ()
      err => raise err
    }
  })
}

///|
async test "serve_on_connection propagates response state errors" {
  let app = App(
    Module(ctx => {
      ctx.get("/bad", (_req, res) => {
        let writer = res.respond(status=200, headers={ "Content-Length": "1" })
        writer.write(b"too long")
      })
    }),
  )
  defer app.close()
  @async.with_task_group(group => {
    let server = listen(port=0)
    defer server.close()
    let accept_task = group.spawn(() => server.accept())
    let client = @socket.Tcp::connect_to_host(
      "127.0.0.1",
      port=server.local_addr().port,
    )
    defer client.close()
    let conn = accept_task.wait()
    defer conn.close()
    let peer_addr = conn.remote_addr()
    let no_protect = @async.Cond()
    let task = group.spawn(allow_failure=true, () => {
      app.serve_on_connection(conn, peer_addr, no_protect~)
    })
    client.write(
      @utf8.encode(
        "GET /bad HTTP/1.1\r\nHost: 127.0.0.1:\{server.local_addr().port}\r\nConnection: close\r\n\r\n",
      ),
    )
    try task.wait() catch {
      err => assert_incorrect_body_length(err)
    } noraise {
      _ => fail("expected IncorrectBodyLength")
    }
  })
}

///|
async test "serve cancels idle keep-alive connections" {
  let mut handled = false
  let app = App(
    Module(ctx => {
      ctx.get("/", (_req, res) => {
        handled = true
        res.send_text("ok")
      })
    }),
    config=Config(stop_timeout=0.05),
  )
  defer app.close()
  @async.with_task_group(group => {
    let server = listen(port=0)
    let serve_task = group.spawn(() => app.serve(server))
    let conn = @socket.Tcp::connect_to_host(
      "127.0.0.1",
      port=server.local_addr().port,
    )
    defer conn.close()
    conn.write(
      @utf8.encode(
        "GET / HTTP/1.1\r\nHost: 127.0.0.1:\{server.local_addr().port}\r\nConnection: keep-alive\r\n\r\n",
      ),
    )
    @async.with_timeout(
      500,
      () => {
        while !handled {
          @async.sleep(10)
        }
      },
      error=IdleKeepAliveHandledTimeout,
    )
    serve_task.cancel()
    @async.with_timeout(
      500,
      () => serve_task.wait(),
      error=IdleKeepAliveCancelTimeout,
    ) catch {
      @async.WaitedTaskAlreadyCancelled => ()
      err => raise err
    }
  })
}

///|
async test "serve cancels handler when content-length body is truncated" {
  let mut cancelled = false
  let app = App(
    Module(ctx => {
      ctx.post("/upload", (req, _res) => {
        defer {
          cancelled = @async.is_being_cancelled()
        }
        ignore(req.body.text() catch { _ => "" })
        @async.sleep(5000)
      })
    }),
  )
  defer app.close()
  @async.with_task_group(group => {
    let server = listen(port=0)
    let serve_task = group.spawn(() => app.serve(server))
    let conn = @socket.Tcp::connect_to_host(
      "127.0.0.1",
      port=server.local_addr().port,
    )
    conn.write(
      @utf8.encode(
        "POST /upload HTTP/1.1\r\nHost: 127.0.0.1:\{server.local_addr().port}\r\nContent-Length: 12\r\n\r\nhello",
      ),
    )
    conn.close()
    @async.with_timeout(
      1000,
      () => {
        while !cancelled {
          @async.sleep(10)
        }
      },
      error=BodyDisconnectCancelTimeout,
    )
    serve_task.cancel()
    serve_task.wait() catch {
      @async.WaitedTaskAlreadyCancelled => ()
      err => raise err
    }
  })
}

///|
async test "serve skips end_response after connection closes before response starts" {
  let mut handled = false
  let app = App(
    Module(ctx => {
      ctx.post("/upload", (req, _res) => {
        defer {
          handled = true
        }
        ignore(req.body.text() catch { _ => "" })
      })
    }),
  )
  defer app.close()
  @async.with_task_group(group => {
    let server = listen(port=0)
    let serve_task = group.spawn(() => app.serve(server))
    let conn = @socket.Tcp::connect_to_host(
      "127.0.0.1",
      port=server.local_addr().port,
    )
    conn.write(
      @utf8.encode(
        "POST /upload HTTP/1.1\r\nHost: 127.0.0.1:\{server.local_addr().port}\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello",
      ),
    )
    conn.close()
    @async.with_timeout(
      1000,
      () => {
        while !handled {
          @async.sleep(10)
        }
      },
      error=CloseBeforeResponseTimeout,
    )
    serve_task.cancel()
    serve_task.wait() catch {
      @async.WaitedTaskAlreadyCancelled => ()
      err => raise err
    }
  })
}

///|
async test "serve cancels handler when chunked request body disconnects" {
  let mut cancelled = false
  let app = App(
    Module(ctx => {
      ctx.post("/upload", (req, _res) => {
        defer {
          cancelled = @async.is_being_cancelled()
        }
        ignore(req.body.text() catch { _ => "" })
        @async.sleep(5000)
      })
    }),
  )
  defer app.close()
  @async.with_task_group(group => {
    let server = listen(port=0)
    let serve_task = group.spawn(() => app.serve(server))
    let conn = @socket.Tcp::connect_to_host(
      "127.0.0.1",
      port=server.local_addr().port,
    )
    conn.write(
      @utf8.encode(
        "POST /upload HTTP/1.1\r\nHost: 127.0.0.1:\{server.local_addr().port}\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello",
      ),
    )
    conn.close()
    @async.with_timeout(
      1000,
      () => {
        while !cancelled {
          @async.sleep(10)
        }
      },
      error=CloseCancellationTimeout,
    )
    serve_task.cancel()
    serve_task.wait() catch {
      @async.WaitedTaskAlreadyCancelled => ()
      err => raise err
    }
  })
}

///|
async test "serve does not treat complete body eof as disconnect" {
  let app = App(
    Module(ctx => {
      ctx.post("/upload", (req, res) => {
        let body = req.body.text()
        res.send_text(body)
      })
    }),
  )
  defer app.close()
  @async.with_task_group(group => {
    let server = listen(port=0)
    let serve_task = group.spawn(() => app.serve(server))
    let conn = @socket.Tcp::connect_to_host(
      "127.0.0.1",
      port=server.local_addr().port,
    )
    defer conn.close()
    conn.write(
      @utf8.encode(
        "POST /upload HTTP/1.1\r\nHost: 127.0.0.1:\{server.local_addr().port}\r\nContent-Length: 5\r\nConnection: close\r\n\r\nhello",
      ),
    )
    let header = @async.with_timeout(
      1000,
      () => conn.read_until(b"\r\n\r\n"),
      error=BodyResponseTimeout,
    )
    guard header is Some(header) else { fail("expected response header") }
    assert_true(@utf8.decode(header).contains("200 OK"))
    guard @async.with_timeout(
        1000,
        () => conn.read_until(b"hello"),
        error=BodyResponseTimeout,
      )
      is Some(_) else {
      fail("expected response body")
    }
    serve_task.cancel()
    serve_task.wait() catch {
      @async.WaitedTaskAlreadyCancelled => ()
      err => raise err
    }
  })
}

///|
async test "serve does not treat empty request body as disconnect" {
  let app = App(
    Module(ctx => {
      ctx.get("/empty", (req, res) => {
        let body = req.body.text()
        res.send_text("empty=\{body.length()}")
      })
    }),
  )
  defer app.close()
  @async.with_task_group(group => {
    let server = listen(port=0)
    let serve_task = group.spawn(() => app.serve(server))
    let conn = @socket.Tcp::connect_to_host(
      "127.0.0.1",
      port=server.local_addr().port,
    )
    defer conn.close()
    conn.write(
      @utf8.encode(
        "GET /empty HTTP/1.1\r\nHost: 127.0.0.1:\{server.local_addr().port}\r\nConnection: close\r\n\r\n",
      ),
    )
    let header = @async.with_timeout(
      1000,
      () => conn.read_until(b"\r\n\r\n"),
      error=BodyResponseTimeout,
    )
    guard header is Some(header) else { fail("expected response header") }
    assert_true(@utf8.decode(header).contains("200 OK"))
    guard @async.with_timeout(
        1000,
        () => conn.read_until(b"empty=0"),
        error=BodyResponseTimeout,
      )
      is Some(_) else {
      fail("expected response body")
    }
    serve_task.cancel()
    serve_task.wait() catch {
      @async.WaitedTaskAlreadyCancelled => ()
      err => raise err
    }
  })
}

///|
async test "tracked connection discards buffered body before the next request" {
  let server = listen(port=0)
  defer server.close()
  let client = @socket.Tcp::connect_to_host(
    "127.0.0.1",
    port=server.local_addr().port,
  )
  defer client.close()
  let conn = server.accept()
  defer conn.close()
  let tracked = TrackedServerConnection::new(conn)
  client.write(
    b"POST /first HTTP/1.1\r\nHost: localhost\r\nContent-Length: 5\r\n\r\nhelloPOST /second HTTP/1.1\r\nHost: localhost\r\nContent-Length: 5\r\n\r\nworld",
  )
  let first = tracked.read_request()
  @test.assert_eq(first.path, "/first")
  let reader : &@io.BinaryReader = tracked
  @test.assert_eq(reader.peek_at_least(5).to_owned(), b"hello")
  @test.assert_eq(reader.read_exactly(1), b"h")
  let second = tracked.read_request()
  @test.assert_eq(second.path, "/second")
  @test.assert_eq(reader.read_all(), b"world")
  assert_false(tracked.is_client_disconnected())
  assert_false(tracked.is_unusable())
}
