// Why: check the public library as an ordinary hosted user.
// What: the stdlibchecks test package.
// How: the tests import only std and keep their own regression inputs.

const Package = pkg.Package(name: "stdlibchecks", mk: "0.14")
