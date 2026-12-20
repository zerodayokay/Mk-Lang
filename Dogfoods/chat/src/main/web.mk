// Why: When --web asks for port 0, the server must learn the bound port before
// starting replay clients or printing the banner, without closing and rebinding
// the listener.
//
// What: WebBind, BindWeb, and CloseWeb.
//
// How: Binds ephemeral :0 addresses once via http.Server.Listen so the port is
// known before serving begins, passes explicit addresses through unchanged, and
// closes an optional bound server on scope exit.

import std.http

/// A bound ephemeral HTTP listener (when `--web` ended with `:0`) and the
/// resolved `host:port` string to report or serve.
linear view struct WebBind {
    srv: ?http.Server
    addr: str
}

/// Resolves `--web` address `wanted`: when it ends with `:0`, binds once with
/// `http.Server.Listen` and reads `Server.Port()` instead of binding, closing,
/// and rebinding; explicit addresses stay unbound for `http.ServeWith`.
BindWeb(sys: &System, wanted: ?str): http.Error!WebBind from sys, wanted {
    addr := wanted else return WebBind(srv: none, addr: "")
    if !addr.EndsWith(":0") {
        return WebBind(srv: none, addr)
    }
    srv := try http.Server.Listen(sys, addr)
    port := srv.Port()
    host := addr[..addr.Len() - 2]
    bound := sys.arena.Fmt("{host}:{port}", (host, port)) else {
        srv.Close()
        fail OutOfMemory
    }
    return WebBind(srv: some(srv), addr: bound)
}

/// Closes an optional bound HTTP server when present.
CloseWeb(srv: ?http.Server) {
    s := srv else return
    s.Close()
}
