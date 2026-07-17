# ttft-observer: TTFT-measuring reverse-proxy sidecar (~15 MiB image).
FROM golang:1.22-alpine AS build
WORKDIR /src
COPY go.mod ./
COPY main.go ./
RUN CGO_ENABLED=0 GOOS=linux go build -trimpath -ldflags="-s -w" -o /out/ttft-observer .

FROM gcr.io/distroless/static-debian12:nonroot
COPY --from=build /out/ttft-observer /ttft-observer
EXPOSE 8080
USER nonroot:nonroot
ENTRYPOINT ["/ttft-observer"]
