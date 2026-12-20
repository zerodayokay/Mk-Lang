# Local mTLS fixtures

These are the published test identities from [the standard library TLS
tests](../../../../std/tls/tests_server_ext.mk). The server files use
`SeRootPem`, `SeApiCertPem` and `SeApiKeyPem`. The client files use
`SeClientCaPem`, `SeClientCertPem` and `SeClientKeyPem`.

Both private keys are public test data. Use them only in the simulated
network. No system trust store is consulted or changed.
