# AmplifyS3Client

**Under development. Do not use.**

`AmplifyS3Client` is a standalone S3 transfer client: uploads and file downloads that survive app restarts, presigned
URLs, listing, removal, copy and object properties, with no `Amplify.configure()`. Its whole public surface is
`@_spi(AmplifyExperimental)`.

While it is built out, an API that is not implemented yet throws, or fails its handle with, "… is not implemented
yet", or, where it cannot fail, returns at once as if it found nothing, such as `nil` or `.deferred`.
