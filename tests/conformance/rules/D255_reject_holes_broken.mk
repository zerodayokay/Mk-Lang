// verdict: reject E0706 E0208
// rule: D-255
// note: a hole that does not read is its own one error; the names in it are not unused as well
Broken(w: mut Writer): WriteError!void {
    count := 5
    total := 9
    try Print(mut *w, "{count} of {total * 2}\n") // <- E0706
    left := 1
    try Print(mut *w, "{ left }\n") // <- E0706
    width := 4
    try Print(mut *w, "{count:>{width}}\n") // <- E0706
    other := 2 // <- E0208
    try Print(w, "{count + 1}\n") // <- E0706
}
