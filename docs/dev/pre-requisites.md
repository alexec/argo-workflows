# Pre-requisites

You need to install the following:

* Git
* Make
* [Go](<https://golang.org/dl/>
* Clang Format
* [`protoc`](http://google.github.io/proto-lens/installing-protoc.html)
* [`jq`](https://stedolan.github.io/jq/download/)
* [`node` >= 16](https://nodejs.org/download/release/latest-v16.x/) for running the UI
* [Yarn](https://classic.yarnpkg.com/en/docs/install/#mac-stable)
* [Docker](https://docs.docker.com/get-docker/)
* A local Kubernetes cluster ([`k3d`](https://k3d.io/)
  , [`kind`](https://kind.sigs.k8s.io/docs/user/quick-start/#installation),
  or [`minikube`](https://minikube.sigs.k8s.io/docs/start/))

On MacOS, you can install them using [Brew](https://brew.sh):

```bash
brew install git make golang clang-format protobuf jq node yarn docker k3d  
```

## Troubleshooting

### Docker

For **Apple Silicon**, you can configure Docker Desktop to use BuildKit to make it much faster:

```json
{
  "features": {
    "buildkit": true
  }
}
```

For **Windows WSL2**,
configure [`.wslconfig`](https://docs.microsoft.com/en-us/windows/wsl/wsl-config#configuration-setting-for-wslconfig) to
limit memory usage by the WSL2 to prevent VSCode OOM.

For **Linux**, use [Docker Desktop](https://docs.docker.com/desktop/linux/install/) instead
of [Docker Engine](https://docs.docker.com/engine/install/) to prevent incorrect network configuration by k3d

### Kubernetes

We recommend using [K3D](https://k3d.io/) to set up the local Kubernetes cluster since this will allow you to test RBAC
set-up and is fast. You can set-up K3D to be part of your default kube config as follows:

Alternatively, you can use [Minikube](https://github.com/kubernetes/minikube) to set up the local Kubernetes cluster.
Once a local Kubernetes cluster has started via `minikube start`, your kube config will use Minikube's context
automatically.

⚠️ Do not use Docker for Desktop with its embedded Kubernetes, it does not support Kubernetes RBAC (
i.e. `kubectl auth can-i` always
returns `allowed`).
