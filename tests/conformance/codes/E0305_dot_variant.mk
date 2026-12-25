// verdict: reject E0305
// note: a payload is written, and only where there is one, as for Shape.Circle
enum Shape {
    Circle(r: int)
    Dot
}

A(): Shape {
    return .Circle // <- E0305
}

B(): Shape {
    return .Dot() // <- E0305
}

C(): Shape {
    return .Circle(2) // <- E0305
}
