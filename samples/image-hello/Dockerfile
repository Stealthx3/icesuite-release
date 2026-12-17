# IceSuite's sample container image for image.yml's CI proof (image-test.yml). Never published to a channel.
FROM docker.io/library/busybox:1.37@sha256:5b0da975d434fb4475a57a353c505122dffbe8b066b7414a3a4391e20bc41028 AS app
COPY --chmod=0755 icesuite-hello /usr/local/bin/icesuite-hello
# A credential reaches the build only as a BuildKit secret, mounted for this one step and never stored in a layer.
RUN --mount=type=secret,id=sample_token test -s /run/secrets/sample_token && echo "build secret available"
USER 65534
ENTRYPOINT ["/usr/local/bin/icesuite-hello"]
