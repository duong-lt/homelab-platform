# homelab-platform

GitOps configuration of a three-node Kubernetes cluster running on three mini PCs at home.
The goal: Git is the single source of truth, and [Argo CD](https://argo-cd.readthedocs.io/) applies what is in this repo and reverts manual changes on the cluster.

## Architecture

Solid boxes are running today, dashed boxes and arrows are not in place yet.

```mermaid
flowchart TB
  git["Git repository"] --> argo
  bw["Bitwarden Secrets Manager"] --> eso
  subgraph k8s["Kubernetes cluster"]
    argo["Argo CD"]
    eso["External Secrets"]
    apps["Applications<br/>(podinfo as a demo)"]
    data["Persistent storage"]:::planned
    obs["Hubble · Prometheus · Grafana"]:::planned
    edge["Gateway API<br/>HTTPS"]
    net["Cilium (eBPF) · kube-vip for the API address"]
    subgraph nodes["Every node: control plane + etcd + workloads"]
      n1["Node 1"]
      n2["Node 2"]
      n3["Node 3"]
    end
    argo --> apps
    eso -.-> apps
    apps -.-> data
    edge --> apps
    obs ~~~ net
    apps ~~~ net
    edge ~~~ net
    net --- nodes
  end
  data -.-> backup[("Backup outside the cluster")]:::planned
  n1 --- p1["Proxmox VE 1<br/>mini PC"]
  n2 --- p2["Proxmox VE 2<br/>mini PC"]
  n3 --- p3["Proxmox VE 3<br/>mini PC"]
  classDef planned stroke-dasharray: 5 5
```

| Layer | Choice | Status |
| --- | --- | --- |
| Hosts | 3 mini PCs, Proxmox VE cluster, one VM each | running |
| Kubernetes | kubeadm, 3 control-plane nodes that also run workloads, stacked etcd | running |
| API address | kube-vip | running |
| Networking | Cilium, replacing kube-proxy | running |
| Delivery | Argo CD, app-of-apps | running |
| Demo app | podinfo, two replicas on different nodes | running |
| Ingress | Gateway API (Cilium), one shared Gateway, a route per app | running, HTTP inside the home network |
| TLS | cert-manager, Let's Encrypt (DNS-01) | running: one wildcard certificate on the shared Gateway, plus an internal CA |
| Secrets | External Secrets Operator, Bitwarden Secrets Manager | running; no app uses a secret yet |
| Observability | Hubble, Prometheus, Grafana | planned |
| Backup | Copies outside the cluster, proven by a restore test | planned |

## Layout

| Path | Content |
| --- | --- |
| `bootstrap/` | The one manifest applied by hand on a new cluster |
| `clusters/homelab/infra/` | Platform side of this cluster: Argo CD `Application` per component, namespaces, limits for apps |
| `clusters/homelab/apps/` | One Argo CD `Application` per app and environment |
| `infra/` | Platform components: Argo CD, the shared Gateway, cert-manager, the secret store, public certificates |
| `apps/<name>/base/` | Deployment configuration of an app, the part every environment shares; source code lives in separate repos |
| `apps/<name>/overlays/<env>/` | What differs per environment: namespace, image tag, hostname, replica count |
| `ci/`, `.github/workflows/` | `ci/validate.sh` builds and checks every manifest; the workflow runs it on each pull request |

## Checked: Git is the source of truth

Checked on 2026-12-27 with podinfo:

- Scaled by hand to 5 replicas: Argo CD was back at the 2 replicas set in Git when checked 20 s later.
- Replica count changed from 2 to 3 in Git: the cluster followed without any command run against it.

## Measured: losing one node

| Test (operator-initiated shutdown) | API unavailable | App requests failing intermittently |
| --- | --- | --- |
| VM holding the API address | 14.5 s | about 68 s |
| Whole physical host, not holding the API address | 0 s | about 49 s |

Writes succeeded once the lost node was marked NotReady, and the cluster recovered without manual repair in both tests. Measured with a three-replica nginx test app, every 0.5 s with a 1 s timeout, through the surviving nodes.

Not covered: sudden power loss and data integrity. In the VM test the API server on the node being shut down did not stop within 90 s and was killed.

## Secret management

This repo is public, so it never holds a secret value, not even an encrypted one.

- Values live in Bitwarden Secrets Manager. Git only holds references: which secret an app needs, not what it contains.
- External Secrets Operator reads the values and creates the Kubernetes `Secret` objects in the cluster.
- One access token is given to a new cluster by hand. Everything else is fetched with it.

Status: running. Checked on 2026-12-27 by fetching a test secret into the cluster; the cluster's token can only read. No app uses a secret yet.

## Backup and recovery

| What | How it comes back |
| --- | --- |
| Platform and app configuration | Rebuilt from this repo |
| Secret values | Fetched again from Bitwarden Secrets Manager |
| Application data | Restored from a backup kept outside the cluster |

A backup counts only after a timed restore onto a fresh cluster. Until that test has passed, no app here holds real data.

Status: planned. Tool and storage location are not chosen yet.

## Known limits

- One router, one power line, one SSD per host.
- Control-plane nodes are shared with workloads.
- Storage will be local to each node: an app with data does not move to another node by itself.
- No backup yet, see above.
