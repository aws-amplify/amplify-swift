# AmplifyS3Client

**Under development. Do not use.**

`AmplifyS3Client` is a standalone S3 transfer client: uploads and file downloads that survive app restarts, presigned
URLs, listing, removal, copy and object properties, with no `Amplify.configure()`. Its whole public surface is
`@_spi(AmplifyExperimental)`.

While it is built out, the initializers, the configuration loader and the request/response APIs throw "… is not
implemented yet", the transfer APIs return an already-failed handle, `close()` returns at once, and the
background-session helpers report no session. The value types and `isBackgroundSessionIdentifier` work.
