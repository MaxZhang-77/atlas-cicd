ARG GO_VERSION=1.22

FROM golang:${GO_VERSION}-alpine AS build
ARG VERSION=dev
WORKDIR /src
COPY go.mod ./
RUN go mod download
COPY . .
RUN CGO_ENABLED=0 go build \
      -trimpath \
      -ldflags="-s -w -X main.version=${VERSION}" \
      -o /out/atlas-cicd .

FROM gcr.io/distroless/static-debian12:nonroot
WORKDIR /
COPY --from=build /out/atlas-cicd /atlas-cicd
USER nonroot:nonroot
EXPOSE 8080
ENTRYPOINT ["/atlas-cicd"]
