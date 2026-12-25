export struct Conf {
    export name: str
    port: int
}

export New(): Conf {
    return Conf(name: "a", port: 1)
}

export const Limit = 3
const Low = 1

export Show(w: mut Writer, c: &Conf): WriteError!void {
    try Print(w, "{c.name} {c.port} {Low}\n")
}
