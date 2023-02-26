# "--platform" argument is required for building on Apple Silicon
FROM --platform=linux/amd64 mcr.microsoft.com/vscode/devcontainers/universal

RUN curl -Lo protoc.zip https://github.com/protocolbuffers/protobuf/releases/download/v3.14.0/protoc-3.14.0-linux-x86_64.zip \
    && unzip -o protoc.zip -d /usr/local bin/protoc \
    && unzip -o protoc.zip -d /usr/local 'include/*' \
    && rm -f protoc.zip \
    && chmod 755 /usr/local/bin/protoc \
    && chmod -R 755 /usr/local/include/ 
