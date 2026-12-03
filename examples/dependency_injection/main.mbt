///|
struct Greeter {
  prefix : String
}

///|
extenum @moonback.TypedBox += {
  GreeterDependency(Greeter)
}

///|
let greeter_key : @moonback.TypedKey[Greeter] = TypedKey(
  name="greeter",
  box=greeter => GreeterDependency(greeter),
  unbox=err => {
    match err {
      GreeterDependency(greeter) => Some(greeter)
      _ => None
    }
  },
)

///|
fn greeter_module() -> @moonback.Module {
  Module(ctx => {
    let greeter = ctx.require(greeter_key)
    ctx.get("/", (_req, res) => {
      res.send_text("\{greeter.prefix}, MoonBack dependency injection!")
    })
  })
}

///|
fn root_module() -> @moonback.Module {
  Module(ctx => {
    ctx.provide(greeter_key, { prefix: "Hello", })
    ctx.use_(greeter_module())
  })
}

///|
async fn main {
  let app = @moonback.App(root_module())
  defer app.close()
  let server = @moonback.listen(port=3000)
  println("Server listening on \{server.local_addr()}")
  println("GET http://127.0.0.1:3000/")
  app.serve(server)
}
