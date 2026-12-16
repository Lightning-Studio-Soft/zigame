# tools/server/Dockerfile: a zigame dedicated server in a small image (docs/NETWORKING.md ->
# "A dedicated server" and "The container").
#
# The binary is built before the image, on the build machine, by tools/server/build.sh:
# zigame-server (`zig build server`), which is `serve` with no window, GPU or editor code linked
# in, ReleaseFast, for x86_64-linux-gnu.2.36 so it runs on Debian 12's glibc (it needs only libc
# and libm, so the image has no drivers). Each build context build.sh stages holds that binary
# (without its debug info, or with it for the -debug image) and the project to serve, and nothing
# else of the machine.
#
#   tools/server/build.sh <project>       # zigame-server:local, and zigame-server:local-debug
#   docker run --rm -p 4242:4242/udp -p 127.0.0.1:4243:4243/tcp zigame-server:local
#
# 4242/udp is for the native build; 4243/tcp is the WebSocket listener the browser build joins
# (plain ws://: publish it to the TLS proxy, tools/server/Caddyfile, rather than to the world,
# since a page served over https may open only wss://).
#
# Nothing is pulled while building with --pull=never, and nothing is pushed: where the image goes
# is the person's choice.
FROM docker.io/library/debian:bookworm-slim

RUN useradd --system --create-home --home-dir /srv/zigame --shell /usr/sbin/nologin zigame
COPY zigame-server /usr/local/bin/zigame-server
COPY --chown=zigame:zigame project /srv/zigame/game

USER zigame
WORKDIR /srv/zigame
ENV HOME=/srv/zigame ZIGAME_AUDIO=none

# Players: UDP for the native build, and a WebSocket listener for the browser build (behind
# tools/server/Caddyfile, which ends TLS for wss://). One match takes both.
EXPOSE 4242/udp
EXPOSE 4243/tcp

ENTRYPOINT ["/usr/local/bin/zigame-server", "serve", "/srv/zigame/game", "--port", "4242", "--ws-port", "4243"]
CMD ["--max-players", "16"]
