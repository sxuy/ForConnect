FROM golang:1.24-alpine AS build
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY cmd ./cmd
COPY internal ./internal
RUN CGO_ENABLED=0 go build -trimpath -o /out/forconnect ./cmd/forconnect

FROM alpine:3
RUN apk add --no-cache ca-certificates && mkdir /data && chown 65532:65532 /data
COPY --from=build /out/forconnect /usr/local/bin/forconnect
USER 65532:65532
ENV FC_DATABASE=/data/forconnect.sqlite FC_LISTEN=:8080
EXPOSE 8080
ENTRYPOINT ["/usr/local/bin/forconnect"]
