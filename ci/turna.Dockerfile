FROM alpine:3.23.3

RUN apk add --no-cache bash curl

RUN curl -fSL https://github.com/rakunlabs/turna/releases/download/v0.8.26/turna_Linux_x86_64.tar.gz | tar -xz --overwrite -C / turna

ENTRYPOINT ["/turna"]
