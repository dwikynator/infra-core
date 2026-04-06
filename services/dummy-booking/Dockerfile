# Build stage
FROM --platform=linux/amd64 golang:1.22-alpine AS builder

WORKDIR /app
COPY go.mod ./
COPY main.go ./

RUN CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -o /dummy-booking main.go

# Run stage
FROM --platform=linux/amd64 alpine:latest

WORKDIR /
COPY --from=builder /dummy-booking /dummy-booking

EXPOSE 8081

RUN adduser -D -u 1000 appuser
USER 1000

ENTRYPOINT ["/dummy-booking"]
